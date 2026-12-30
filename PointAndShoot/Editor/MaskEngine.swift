import CoreImage
import CoreVideo
import Foundation
import Vision

/// Smart mask computation, edge-aware brush rasterization, caching, and Core Image local
/// lighting/color rendering.
///
/// Design:
/// - Per-shot semantic assets (Apple ProRAW mattes, Vision Subject/People segmentation,
///   and the photo's 512 px sRGB guide) are computed once off the main thread and cached.
/// - Each `EditMask` rasterizes to a cached `CIImage` keyed by its `ShapeKey` (not its
///   lighting sliders), so dragging Exposure/Highlights/Shadows/Warmth never re-rasterizes.
/// - Under film looks, Light + Warmth/Tint run on linear scene light *before* `FilmPipeline`,
///   so darkening skies/windows recovers real RAW detail and lifting faces gets natural film
///   color and shadow taper without running the 3D LUT twice.
enum MaskEngine {
    static let longSide = 512
    static let visionLongSide: Double = 1024
    /// Dedicated serial queue for Vision + Depth mask asset building so Swift Concurrency's
    /// cooperative thread pool (`EditSession.load` / "Developing…") is never starved.
    static let assetQueue = DispatchQueue(label: "io.github.gravelcycles.pointandshoot.maskAssets", qos: .userInitiated)
    /// Dedicated non-caching CIContext for background mask asset extraction (guide RGB/luma,
    /// Vision 1024 px CGImage, matte resampling) so it never contends with `EditPipeline.context`.
    private static let assetContext = CIContext(mtlDevice: EditPipeline.device, options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .cacheIntermediates: false,
        .name: "editor.maskAssets",
    ])
    /// Caps the bilateral guide resolution for `CIEdgePreserveUpsampleFilter` so zoomed-in 12–48 MP
    /// frames stay fast (~12 ms) and low-RAM (~16 MB) instead of allocating multi-hundred-MB pyramids.
    static let maxEdgePreserveGuideSide: CGFloat = 896
    /// Color-similarity sigma (in 0…1 sRGB Euclidean distance) for Edge-Aware Brush auto-mask.
    static let edgeAwareColorSigma: Float = 0.16
    /// Guided filter radius (per mille of long side) for snapping edge-aware brush strokes.
    static let brushGuideRadiusPerMille = 8.0
    static let brushGuideEps: Float = 1.5e-3

    /// Per-shot semantic & edge-guide channels at `width × height` in the upright uncropped
    /// develop (`base`) frame, row-major from the top row (0…1).
    final class Assets: @unchecked Sendable {
        /// One segmented person or foreground object instance (for instance-assisted Tap/Box).
        struct InstanceMatte: Sendable {
            let mask: [Float]
            let area: Float
            let isPerson: Bool
        }

        let id = UUID()
        let width: Int
        let height: Int
        /// Display-referred sRGB luminance (0…1), for Guided Filter edge snapping.
        let guideLuma: [Float]
        /// Interleaved sRGB (r, g, b) per pixel (count = 3 * width * height), for Edge-Aware Brush.
        let guideRGB: [Float]
        /// Apple ProRAW sky matte (guided-filtered), when present.
        let appleSky: [Float]?
        /// Colour + position fallback sky mask in `base` frame (always available).
        let skyFallback: [Float]
        /// Guided-filtered person matte (`VNGeneratePersonInstanceMaskRequest` / ProRAW portrait+hair).
        let people: [Float]?
        /// Vision foreground instance mask (`VNGenerateForegroundInstanceMaskRequest`), guided-filtered.
        let subject: [Float]?
        /// Individual person instances (up to 4, iOS 17 `VNGeneratePersonInstanceMaskRequest`).
        let personInstances: [InstanceMatte]
        /// Individual foreground object instances (`VNGenerateForegroundInstanceMaskRequest`).
        let subjectInstances: [InstanceMatte]
        /// Normalized depth map (`0 = far / sky`, `1 = near / foreground`), from embedded
        /// iPhone hardware disparity/depth or on-device CoreML Depth Anything V2 Small.
        let depth: [Float]?
        /// Human-readable source of `depth` for diagnostics/UI.
        let depthSource: String?
        /// True when the original photo file contains an embedded iPhone depth/disparity map.
        let hasEmbeddedDepth: Bool
        /// Lazy per-shot CoreML SAM 2.1 Tiny session (encodes only on first SAM Tap/Box).
        let sam2: SAM2Session?
        /// True when semantic Vision/Apple extraction has completed (vs lightweight guide-only).
        let hasSemantic: Bool

        /// Lazily-built perceptual OKLab, Sobel edge barrier (fused with depth cliff when available),
        /// local texture variance, and coarse 256 px grid for instant (< 10 ms) Smart Select.
        struct SmartFeatures {
            let lab: [Float]       // 3 * width * height (L, a, b)
            let edge: [Float]      // width * height
            let texture: [Float]   // width * height (local luminance std dev)
            let cw: Int
            let ch: Int
            let cLab: [Float]      // 3 * cw * ch
            let cEdge: [Float]     // cw * ch
            let cTexture: [Float]  // cw * ch
        }

        private let featureLock = NSLock()
        private var cachedFeatures: SmartFeatures?
        private var cachedSharpDepth: [Float]?
        private var computedSharpDepth = false

        var smartFeatures: SmartFeatures {
            featureLock.lock()
            if let f = cachedFeatures { featureLock.unlock(); return f }
            featureLock.unlock()
            let built = MaskEngine.buildSmartFeatures(rgb: guideRGB, luma: guideLuma, depth: depth,
                                                      width: width, height: height)
            featureLock.lock()
            if let existing = cachedFeatures { featureLock.unlock(); return existing }
            cachedFeatures = built
            featureLock.unlock()
            return built
        }

        /// RGB-guided edge-snapped depth map computed lazily once per shot so Foreground Range
        /// sweeps and Feather/Invert/Curve edits never re-filter depth on the main thread.
        var sharpDepth: [Float]? {
            featureLock.lock()
            if computedSharpDepth {
                let cached = cachedSharpDepth
                featureLock.unlock()
                return cached
            }
            featureLock.unlock()
            let built: [Float]?
            if let d = depth, d.count == width * height {
                built = MaskEngine.snapEdges(d, assets: self, radiusScale: 0.010, eps: 2e-4)
            } else {
                built = nil
            }
            featureLock.lock()
            if !computedSharpDepth {
                cachedSharpDepth = built
                computedSharpDepth = true
            }
            let result = cachedSharpDepth
            featureLock.unlock()
            return result
        }

        init(width: Int, height: Int, guideLuma: [Float], guideRGB: [Float],
             appleSky: [Float]?, skyFallback: [Float], people: [Float]?, subject: [Float]?,
             personInstances: [InstanceMatte] = [], subjectInstances: [InstanceMatte] = [],
             depth: [Float]? = nil, depthSource: String? = nil, hasEmbeddedDepth: Bool = false,
             sam2: SAM2Session? = nil, hasSemantic: Bool) {
            self.width = width
            self.height = height
            self.guideLuma = guideLuma
            self.guideRGB = guideRGB
            self.appleSky = appleSky
            self.skyFallback = skyFallback
            self.people = people
            self.subject = subject
            self.personInstances = personInstances
            self.subjectInstances = subjectInstances
            self.depth = depth
            self.depthSource = depthSource
            self.hasEmbeddedDepth = hasEmbeddedDepth
            self.sam2 = sam2
            self.hasSemantic = hasSemantic
        }

        var aspect: Double { Double(width) / Double(max(height, 1)) }
    }

    /// Records which segmentation technique actually ran for each mask ID's latest Tap/Box/Lasso,
    /// so the UI can display an exact live indicator (especially helpful in Auto mode).
    private static let engineLogLock = NSLock()
    private nonisolated(unsafe) static var lastSelectionEngine: [UUID: String] = [:]

    private static func recordSelectionEngine(_ label: String, for maskID: UUID) {
        engineLogLock.lock()
        lastSelectionEngine[maskID] = label
        engineLogLock.unlock()
    }

    static func recordedSelectionEngine(for maskID: UUID) -> String? {
        engineLogLock.lock()
        defer { engineLogLock.unlock() }
        return lastSelectionEngine[maskID]
    }

    /// Returns a concise, honest label of the exact engine/technique currently driving `mask`
    /// (plus whether an on-device CoreML model is active).
    static func activeEngineSummary(for mask: EditMask?, assets: Assets?,
                                    options: MaskEngineOptions,
                                    isPreparingSAM: Bool = false) -> (label: String, isML: Bool) {
        let samInstalled = MLModelStorage.isInstalled(.sam2Tiny)
        let depthInstalled = MLModelStorage.isInstalled(.depthAnythingV2)
        let hasDepth = assets?.depth != nil
        let gpuTag = options.gpuEdgeUpsample ? " · GPU Edge" : ""

        guard let mask else {
            let samOn = options.wantsSAM && samInstalled
            let depthOn = options.depthMLEnabled && depthInstalled
            switch options.selectBackend {
            case .auto:
                if samOn && depthOn { return ("Auto: SAM 2 + Depth AI", true) }
                if samOn { return ("Auto: SAM 2 + Vision", true) }
                if depthOn { return ("Auto: Vision + Depth AI", true) }
                return (options.visionInstances ? "Auto: Vision + Edge" : "Auto: Classic Edge", false)
            case .sam2:
                return (samOn ? "SAM 2.1 (ML)" : "SAM 2 (not ready → Edge)", samOn)
            case .vision:
                return ("Apple Vision + Edge", false)
            case .classic:
                return (depthOn || hasDepth ? "Classic + Depth Barrier" : "Classic OKLab Edge", depthOn)
            }
        }

        switch mask.kind {
        case .select:
            if let recorded = recordedSelectionEngine(for: mask.id) {
                let isML = recorded.contains("SAM 2") || recorded.contains("Depth")
                return ("\(recorded)\(gpuTag)", isML)
            }
            if options.wantsSAM && samInstalled {
                return (isPreparingSAM ? "SAM 2.1 (preparing…)" : "SAM 2.1 (ML)\(gpuTag)", true)
            }
            if options.wantsVisionSnap {
                return (hasDepth ? "Vision / Classic + Depth\(gpuTag)" : "Vision / Classic Edge\(gpuTag)", hasDepth)
            }
            return (hasDepth ? "Classic + Depth Barrier\(gpuTag)" : "Classic OKLab Edge\(gpuTag)", hasDepth)
        case .depth:
            if let src = assets?.depthSource {
                return ("\(src)\(gpuTag)", src.contains("Depth Anything") || src.contains("iPhone"))
            }
            return ("No Depth Map", false)
        case .sky:
            let base = assets?.appleSky != nil ? "Apple ProRAW Sky" : "Color Sky Mask"
            return ("\(base)\(gpuTag)", false)
        case .people:
            let base = !(assets?.personInstances.isEmpty ?? true) ? "Vision People (iOS 17)" : "Apple / Vision People"
            return ("\(base)\(gpuTag)", false)
        case .subject:
            let base = !(assets?.subjectInstances.isEmpty ?? true) ? "Vision Foreground" : "Vision Subject"
            return ("\(base)\(gpuTag)", false)
        case .foreground:
            if mask.foregroundRange != nil, assets?.depth != nil {
                let r = Int(mask.foregroundRangeValue.rounded())
                let src = assets?.depthSource ?? "Depth Foreground"
                return ("\(src) · Range \(r)\(gpuTag)", src.contains("Depth Anything"))
            }
            if let recorded = recordedSelectionEngine(for: mask.id) {
                let isML = recorded.contains("SAM 2") || recorded.contains("Depth")
                return ("\(recorded)\(gpuTag)", isML)
            }
            let base = assets?.depth != nil
                ? (options.wantsSAM && samInstalled ? "Depth AI + SAM 2" : "Depth AI Foreground")
                : "Vision / Sky Foreground"
            return ("\(base)\(gpuTag)", assets?.depthSource?.contains("Depth Anything") == true)
        case .background:
            return ("Inverse Vision Subject\(gpuTag)", false)
        case .brush:
            return ("Edge-Aware Brush\(gpuTag)", false)
        case .radial:
            return ("Radial Gradient", false)
        case .linear:
            return ("Linear Gradient", false)
        }
    }

    // MARK: - Rasterization (pure math, unit-tested)

    /// Rasterizes one `EditMask` into a 0…1 row-major float grid at `assets`'s resolution.
    /// Pass `liveStroke` or `liveRegion` while a finger is actively dragging for instant preview.
    static func rasterize(_ mask: EditMask, assets: Assets,
                          liveStroke: MaskStroke? = nil,
                          liveRegion: MaskRegionTap? = nil,
                          refineEdges: Bool = true,
                          options: MaskEngineOptions = .load()) -> [Float] {
        let w = assets.width, h = assets.height
        let n = w * h
        guard n > 0 else { return [] }

        var values = baseChannel(for: mask, assets: assets, options: options)

        // Apply Smart Select regions (SAM 2.1 Tiny → Apple Vision Instance → OKLab Geodesic / Match Similar).
        let isLiveDrag = liveRegion != nil
        var regions = mask.regionList
        if let liveRegion, !liveRegion.points.isEmpty {
            regions.append(liveRegion)
        }
        if !regions.isEmpty {
            applyRegions(regions, to: &values, assets: assets, refineEdges: refineEdges,
                         options: options, isLiveDrag: isLiveDrag, maskID: mask.id)
        }

        // Apply snapped Box / Lasso shapes (SAM 2.1 Tiny → Apple Vision Instance → Dual-Geodesic).
        let shapes = mask.shapeList
        if !shapes.isEmpty {
            applyShapes(shapes, to: &values, assets: assets, refineEdges: refineEdges,
                        options: options, maskID: mask.id)
        }

        // Apply committed brush refinement strokes + any in-flight live stroke.
        var strokes = mask.strokeList
        if let liveStroke, !liveStroke.points.isEmpty {
            strokes.append(liveStroke)
        }
        if !strokes.isEmpty {
            applyStrokes(strokes, to: &values, assets: assets, refineEdges: refineEdges)
        }

        // Mask-level feather (AI, Select, Depth & brush masks; radial/linear bake feather into their math
        // unless regions/shapes/strokes were added on top).
        let hasExtra = !strokes.isEmpty || !regions.isEmpty || !shapes.isEmpty
        let applyFeather: Bool = {
            switch mask.kind {
            case .radial, .linear: return hasExtra && mask.feather > 0.5
            case .select, .sky, .subject, .people, .foreground, .background, .depth, .brush: return mask.feather > 0.5
            }
        }()
        if applyFeather {
            // 0…100 → 0…18‰ of long side (~0…9 px at 512).
            let sigma = Float(max(w, h)) * Float(mask.feather / 100) * 0.018
            if sigma >= 0.4 {
                values = AppleToneMap.blur(values, width: w, height: h, sigma: sigma)
            }
        }

        if mask.inverted {
            for i in 0..<n { values[i] = 1 - min(max(values[i], 0), 1) }
        } else {
            for i in 0..<n { values[i] = min(max(values[i], 0), 1) }
        }
        return values
    }

    private static func baseChannel(for mask: EditMask, assets: Assets,
                                    options: MaskEngineOptions = .load()) -> [Float] {
        let w = assets.width, h = assets.height
        let n = w * h
        switch mask.kind {
        case .select, .brush:
            return [Float](repeating: 0, count: n)
        case .sky:
            if let s = assets.appleSky, s.count == n { return s }
            return assets.skyFallback.count == n ? assets.skyFallback : [Float](repeating: 0, count: n)
        case .subject:
            if let s = assets.subject, s.count == n { return s }
            if let p = assets.people, p.count == n { return p }
            return [Float](repeating: 0, count: n)
        case .background:
            if let s = assets.subject, s.count == n { return s.map { 1 - min(max($0, 0), 1) } }
            if let p = assets.people, p.count == n { return p.map { 1 - min(max($0, 0), 1) } }
            return [Float](repeating: 1, count: n)
        case .people:
            if let p = assets.people, p.count == n { return p }
            return [Float](repeating: 0, count: n)
        case .foreground:
            return foregroundChannel(assets: assets, range: mask.foregroundRangeValue, options: options, maskID: mask.id)
        case .depth:
            guard let d = assets.depth, d.count == n else {
                return [Float](repeating: 0, count: n)
            }
            let cfg = mask.depth ?? DepthMask()
            var out = [Float](repeating: 0, count: n)
            for i in 0..<n { out[i] = cfg.weight(at: d[i]) }
            return out
        case .linear:
            let g = mask.linear ?? LinearMask()
            let aspect = assets.aspect
            var out = [Float](repeating: 0, count: n)
            for j in 0..<h {
                let y = (Double(j) + 0.5) / Double(h)
                let row = j * w
                for i in 0..<w {
                    let x = (Double(i) + 0.5) / Double(w)
                    out[row + i] = g.weight(at: x, y: y, aspect: aspect)
                }
            }
            return out
        case .radial:
            let g = mask.radial ?? RadialMask()
            var out = [Float](repeating: 0, count: n)
            for j in 0..<h {
                let y = (Double(j) + 0.5) / Double(h)
                let row = j * w
                for i in 0..<w {
                    let x = (Double(i) + 0.5) / Double(w)
                    out[row + i] = g.weight(at: x, y: y)
                }
            }
            return out
        }
    }

    /// Fast 3-channel RGB Guided Filter (He et al. 2013; He & Sun 2015) using exact 3×3 color
    /// covariance. Unlike luma-only guided filtering, this snaps mask boundaries cleanly across
    /// equal-luminance color transitions (e.g. blue pool water vs beige stone). When
    /// `max(w, h) >= 256 && radius >= 3`, computes the 17 boxMeans and 3×3 covariance solve on a
    /// 2× subsampled grid (~4× faster) and applies the upsampled smooth coefficients to full-res RGB.
    static func rgbGuidedFilter(guideRGB: [Float], input: [Float],
                                width w: Int, height h: Int,
                                radius: Int, eps: Float = 2e-4) -> [Float] {
        let n = w * h
        guard n > 0, guideRGB.count == n * 3, input.count == n else { return input }
        var r = [Float](repeating: 0, count: n)
        var g = [Float](repeating: 0, count: n)
        var b = [Float](repeating: 0, count: n)
        for i in 0..<n {
            r[i] = guideRGB[3 * i]
            g[i] = guideRGB[3 * i + 1]
            b[i] = guideRGB[3 * i + 2]
        }

        func solveCoefficients(r: [Float], g: [Float], b: [Float], p: [Float],
                               w: Int, h: Int, radius: Int) -> ([Float], [Float], [Float], [Float]) {
            let count = w * h
            func mul(_ x: [Float], _ y: [Float]) -> [Float] {
                var o = [Float](repeating: 0, count: count)
                for i in 0..<count { o[i] = x[i] * y[i] }
                return o
            }
            let mr = PeopleMask.boxMean(r, width: w, height: h, radius: radius)
            let mg = PeopleMask.boxMean(g, width: w, height: h, radius: radius)
            let mb = PeopleMask.boxMean(b, width: w, height: h, radius: radius)
            let mp = PeopleMask.boxMean(p, width: w, height: h, radius: radius)

            let mrr = PeopleMask.boxMean(mul(r, r), width: w, height: h, radius: radius)
            let mrg = PeopleMask.boxMean(mul(r, g), width: w, height: h, radius: radius)
            let mrb = PeopleMask.boxMean(mul(r, b), width: w, height: h, radius: radius)
            let mgg = PeopleMask.boxMean(mul(g, g), width: w, height: h, radius: radius)
            let mgb = PeopleMask.boxMean(mul(g, b), width: w, height: h, radius: radius)
            let mbb = PeopleMask.boxMean(mul(b, b), width: w, height: h, radius: radius)

            let mrp = PeopleMask.boxMean(mul(r, p), width: w, height: h, radius: radius)
            let mgp = PeopleMask.boxMean(mul(g, p), width: w, height: h, radius: radius)
            let mbp = PeopleMask.boxMean(mul(b, p), width: w, height: h, radius: radius)

            var ar = [Float](repeating: 0, count: count)
            var ag = [Float](repeating: 0, count: count)
            var ab = [Float](repeating: 0, count: count)
            var bv = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let vrr = mrr[i] - mr[i] * mr[i] + eps
                let vrg = mrg[i] - mr[i] * mg[i]
                let vrb = mrb[i] - mr[i] * mb[i]
                let vgg = mgg[i] - mg[i] * mg[i] + eps
                let vgb = mgb[i] - mg[i] * mb[i]
                let vbb = mbb[i] - mb[i] * mb[i] + eps

                let crp = mrp[i] - mr[i] * mp[i]
                let cgp = mgp[i] - mg[i] * mp[i]
                let cbp = mbp[i] - mb[i] * mp[i]

                let c00 = vgg * vbb - vgb * vgb
                let c01 = -(vrg * vbb - vgb * vrb)
                let c02 = vrg * vgb - vgg * vrb
                let c11 = vrr * vbb - vrb * vrb
                let c12 = -(vrr * vgb - vrg * vrb)
                let c22 = vrr * vgg - vrg * vrg
                let det = vrr * c00 + vrg * c01 + vrb * c02
                let invDet: Float = 1.0 / max(det, 1e-12)

                let a0 = (c00 * crp + c01 * cgp + c02 * cbp) * invDet
                let a1 = (c01 * crp + c11 * cgp + c12 * cbp) * invDet
                let a2 = (c02 * crp + c12 * cgp + c22 * cbp) * invDet
                ar[i] = a0; ag[i] = a1; ab[i] = a2
                bv[i] = mp[i] - a0 * mr[i] - a1 * mg[i] - a2 * mb[i]
            }
            let mar = PeopleMask.boxMean(ar, width: w, height: h, radius: radius)
            let mag = PeopleMask.boxMean(ag, width: w, height: h, radius: radius)
            let mab = PeopleMask.boxMean(ab, width: w, height: h, radius: radius)
            let mbv = PeopleMask.boxMean(bv, width: w, height: h, radius: radius)
            return (mar, mag, mab, mbv)
        }

        let mar: [Float], mag: [Float], mab: [Float], mbv: [Float]
        if max(w, h) >= 256 && radius >= 3 {
            let sw = max(2, w / 2), sh = max(2, h / 2)
            let sr = max(1, radius / 2)
            func downsample2x(_ src: [Float]) -> [Float] {
                var dst = [Float](repeating: 0, count: sw * sh)
                for j in 0..<sh {
                    let y0 = j * 2
                    let y1 = min(y0 + 1, h - 1)
                    let r0 = y0 * w, r1 = y1 * w, dstRow = j * sw
                    for i in 0..<sw {
                        let x0 = i * 2
                        let x1 = min(x0 + 1, w - 1)
                        dst[dstRow + i] = 0.25 * (src[r0 + x0] + src[r0 + x1] + src[r1 + x0] + src[r1 + x1])
                    }
                }
                return dst
            }
            let (sMar, sMag, sMab, sMbv) = solveCoefficients(
                r: downsample2x(r), g: downsample2x(g), b: downsample2x(b), p: downsample2x(input),
                w: sw, h: sh, radius: sr)
            mar = bilinearUpsample(sMar, srcW: sw, srcH: sh, dstW: w, dstH: h)
            mag = bilinearUpsample(sMag, srcW: sw, srcH: sh, dstW: w, dstH: h)
            mab = bilinearUpsample(sMab, srcW: sw, srcH: sh, dstW: w, dstH: h)
            mbv = bilinearUpsample(sMbv, srcW: sw, srcH: sh, dstW: w, dstH: h)
        } else {
            (mar, mag, mab, mbv) = solveCoefficients(r: r, g: g, b: b, p: input, w: w, h: h, radius: radius)
        }

        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            out[i] = min(max(mar[i] * r[i] + mag[i] * g[i] + mab[i] * b[i] + mbv[i], 0), 1)
        }
        return out
    }

    /// Refines `raw` tightly onto color + luma photo edges (RGB Guided Filter when guideRGB is
    /// available, falling back to luma Guided Filter).
    private static func snapEdges(_ raw: [Float], assets: Assets, radiusScale: Double = 0.009, eps: Float = 2e-4) -> [Float] {
        let w = assets.width, h = assets.height
        let n = w * h
        let r = max(2, Int((Double(max(w, h)) * radiusScale).rounded()))
        if assets.guideRGB.count == n * 3 {
            return rgbGuidedFilter(guideRGB: assets.guideRGB, input: raw, width: w, height: h, radius: r, eps: eps)
        }
        if assets.guideLuma.count == n {
            return PeopleMask.guidedFilter(guide: assets.guideLuma, input: raw, width: w, height: h, radius: r, eps: max(eps, 1e-3))
        }
        return raw
    }

    /// Adaptive bimodal Otsu depth foreground separation: finds a distinct near foreground plane
    /// (e.g. a close stone balustrade/railing in front of a pool & building) even when sky is present.
    static func otsuForegroundDepth(_ depth: [Float], width w: Int, height h: Int) -> (threshold: Float, separability: Float, nearFraction: Float, gap: Float)? {
        let n = w * h
        guard n > 0, depth.count == n else { return nil }
        var bins = [Double](repeating: 0, count: 256)
        var meanAll = 0.0
        for v in depth {
            let clamped = min(max(Double(v), 0), 1)
            bins[min(255, Int(clamped * 255.0))] += 1
            meanAll += clamped
        }
        let total = Double(n)
        meanAll /= total
        var totalVar = 0.0
        for i in 0..<256 {
            let d = Double(i) / 255.0 - meanAll
            totalVar += (bins[i] / total) * d * d
        }
        guard totalVar > 1e-4 else { return nil }

        var sumAll = 0.0
        for i in 0..<256 { sumAll += Double(i) * bins[i] }
        var sumB = 0.0
        var wB = bins[0]
        var bestVar = 0.0, bestMeanB = 0.0, bestMeanF = 0.0
        for t in 1..<255 {
            if wB > 0 {
                let wF = total - wB
                if wF <= 0 { break }
                let mB = sumB / wB
                let mF = (sumAll - sumB) / wF
                let between = (wB / total) * (wF / total) * ((mB - mF) / 255.0) * ((mB - mF) / 255.0)
                if between > bestVar {
                    bestVar = between
                    bestMeanB = mB / 255.0
                    bestMeanF = mF / 255.0
                }
            }
            wB += bins[t]
            sumB += Double(t) * bins[t]
        }
        // Place the cut right at the midpoint between the far and near cluster means so wide empty
        // depth valleys (e.g. 0.10 background vs 0.90 foreground) split cleanly in the middle.
        let threshold = Float((bestMeanB + bestMeanF) * 0.5)
        let separability = Float(bestVar / totalVar)
        var nearCount = 0
        for v in depth where v >= threshold { nearCount += 1 }
        let nearFraction = Float(nearCount) / Float(n)
        let gap = Float(bestMeanF - bestMeanB)
        return (threshold, separability, nearFraction, gap)
    }

    /// Foreground mask (cached in `opCache` so Feather/Invert/Curve/Brush edits are instant):
    /// 1. When a depth map exists:
    ///    - If it has a clear near foreground plane (Otsu separability ≥ 0.42, gap ≥ 0.25,
    ///      area 3%–72%), isolates that plane from cached `assets.sharpDepth` with continuous
    ///      `range` adjustment (`5…100`, `50` = Auto Otsu midpoint). When at Auto (`50`) and
    ///      SAM 2 is warmed & ready, upgrades edges via SAM 2.
    ///    - Even if depth is not strongly bimodal, moving `range` away from `50` still slices
    ///      `assets.sharpDepth` cleanly so the Range slider always visibly responds.
    /// 2. Otherwise falls back to Vision People / compact Subject (`≤ 75%` area).
    /// 3. Only falls back to `1 − sky` (or default depth band) when neither exists.
    static func foregroundChannel(assets: Assets,
                                  range: Double = 50,
                                  options: MaskEngineOptions = .load(),
                                  maskID: UUID? = nil) -> [Float] {
        let w = assets.width, h = assets.height
        let n = w * h
        guard n > 0 else { return [] }

        let clampedRange = min(max(range, 5), 100)
        let rangeBucket = Int(clampedRange.rounded())
        let isAuto = abs(clampedRange - 50) < 0.5
        let wantsSAM = options.wantsSAM && MLModelStorage.isInstalled(.sam2Tiny)
        let samReady = assets.sam2?.isReady == true
        let fgKey = "fg|\(assets.id.uuidString)|\(rangeBucket)|\(wantsSAM ? 1 : 0)|\(samReady ? 1 : 0)" as NSString
        if let hit = opCache.object(forKey: fgKey), hit.values.count == n {
            if let maskID { recordSelectionEngine(hit.engine, for: maskID) }
            return hit.values
        }

        func finish(_ values: [Float], engine: String) -> [Float] {
            if values.count == n {
                opCache.setObject(OpFieldBox(values: values, engine: engine), forKey: fgKey)
            }
            if let maskID { recordSelectionEngine(engine, for: maskID) }
            return values
        }

        func smoothstepDepth(_ sharpDepth: [Float], threshold: Float) -> [Float] {
            let lo = threshold - 0.025
            let hi = threshold + 0.025
            let invSpan: Float = 1.0 / max(hi - lo, 1e-4)
            var out = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let t = min(max((sharpDepth[i] - lo) * invSpan, 0), 1)
                out[i] = t * t * (3 - 2 * t)
            }
            return out
        }

        // 1. Depth-first near foreground plane (works cleanly on landscapes/architecture with sky!).
        if let d = assets.depth, d.count == n, let sharpDepth = assets.sharpDepth, sharpDepth.count == n {
            let split = otsuForegroundDepth(d, width: w, height: h)
            let isBimodal = split.map {
                $0.separability >= 0.42 && $0.gap >= 0.25 && $0.nearFraction >= 0.03 && $0.nearFraction <= 0.72
            } ?? false

            if isBimodal, let split {
                let bias = Float((clampedRange - 50) / 50)
                let effectiveT = min(max(split.threshold - bias * 0.42, 0.03), 0.97)
                let depthFG = smoothstepDepth(sharpDepth, threshold: effectiveT)

                // At Auto (range 50), if SAM 2 is enabled & ready (or running off-main for export),
                // prompt SAM 2 from deep-interior near & far depth seeds for pixel-perfect edges!
                if isAuto, wantsSAM, let sam2 = assets.sam2, (samReady || !Thread.isMainThread) {
                    let prompts = depthForegroundSAMPrompts(depth: sharpDepth, threshold: split.threshold, width: w, height: h)
                    if !prompts.isEmpty,
                       let samPred = sam2.predict(prompts: prompts, expand: 0, width: w, height: h,
                                                  allowBlockingEncode: !Thread.isMainThread) {
                        let samRefined = snapEdges(samPred, assets: assets, radiusScale: 0.007, eps: 1.5e-4)
                        // Only accept SAM 2 refinement if it agrees strongly with the depth plane (IoU ≥ 0.68).
                        var inter = 0, union = 0
                        for i in stride(from: 0, to: n, by: 4) {
                            let a = depthFG[i] >= 0.5, b = samRefined[i] >= 0.5
                            if a && b { inter += 1 }
                            if a || b { union += 1 }
                        }
                        let iou = union > 0 ? Float(inter) / Float(union) : 0
                        if iou >= 0.68 {
                            return finish(samRefined, engine: "Depth AI + SAM 2")
                        }
                    }
                }
                let src = assets.depthSource ?? "Depth Foreground"
                let engine = isAuto ? src : "\(src) · Range \(rangeBucket)"
                return finish(depthFG, engine: engine)
            } else if !isAuto {
                // Non-bimodal depth map: explicit Range adjustment still sweeps cleanly through sharpDepth.
                let effectiveT = min(max(Float(1.0 - clampedRange / 100.0), 0.03), 0.97)
                let depthFG = smoothstepDepth(sharpDepth, threshold: effectiveT)
                let src = assets.depthSource ?? "Depth Foreground"
                return finish(depthFG, engine: "\(src) · Range \(rangeBucket)")
            }
        }

        // 2. Vision People / compact Foreground Subject when depth has no distinct near cliff.
        let safeSubject: [Float]? = {
            guard let s = assets.subject, s.count == n else { return nil }
            let mean = s.reduce(0, +) / Float(n)
            return (mean >= 0.01 && mean <= 0.75) ? s : nil
        }()
        let people = assets.people?.count == n ? assets.people : nil
        let hasPeople = people.map { $0.reduce(0, +) / Float(n) >= 0.005 } ?? false

        if hasPeople || safeSubject != nil {
            var out = [Float](repeating: 0, count: n)
            if let people, hasPeople {
                for i in 0..<n { out[i] = people[i] }
            }
            if let safeSubject {
                for i in 0..<n { if safeSubject[i] > out[i] { out[i] = safeSubject[i] } }
            }
            return finish(out, engine: "Vision Foreground")
        }

        // 3. Last fallback: non-sky when no depth plane or subject was found.
        let sky = (assets.appleSky?.count == n ? assets.appleSky : nil)
            ?? (assets.skyFallback.count == n ? assets.skyFallback : nil)
        let skyMean: Float = sky.map { s in s.reduce(0, +) / Float(n) } ?? 0
        var out = [Float](repeating: 0, count: n)
        if let sky, skyMean > 0.02 {
            for i in 0..<n { out[i] = 1 - min(max(sky[i], 0), 1) }
            return finish(out, engine: "Not Sky (Foreground)")
        } else if let d = assets.depth, d.count == n {
            let fgDepth = DepthMask(far: 45, near: 100, falloff: 14)
            for i in 0..<n { out[i] = fgDepth.weight(at: d[i]) }
            return finish(out, engine: assets.depthSource ?? "Depth Foreground")
        }
        return out
    }

    /// Samples up to 4 well-spaced interior foreground seeds and 3 far background seeds from
    /// a bimodal depth map so SAM 2 can snap the foreground plane to pixel-perfect edges.
    private static func depthForegroundSAMPrompts(depth: [Float], threshold: Float,
                                                  width w: Int, height h: Int) -> [(point: MaskPoint, label: Int32)] {
        let cols = 4, rows = 4
        var posPts: [(x: Double, y: Double, score: Float)] = []
        var negPts: [(x: Double, y: Double, score: Float)] = []
        let posCut = min(0.95, threshold + 0.14)
        let negCut = max(0.05, threshold - 0.14)
        for r in 0..<rows {
            let y0 = r * h / rows, y1 = (r + 1) * h / rows
            for c in 0..<cols {
                let x0 = c * w / cols, x1 = (c + 1) * w / cols
                var bestPos: (x: Int, y: Int, v: Float)?
                var bestNeg: (x: Int, y: Int, v: Float)?
                var posCount = 0, negCount = 0, cellCount = 0
                for j in stride(from: y0 + 2, to: max(y0 + 3, y1 - 2), by: 4) {
                    let row = j * w
                    for i in stride(from: x0 + 2, to: max(x0 + 3, x1 - 2), by: 4) {
                        let v = depth[row + i]
                        cellCount += 1
                        if v >= posCut {
                            posCount += 1
                            if v > (bestPos?.v ?? -1) { bestPos = (i, j, v) }
                        } else if v <= negCut {
                            negCount += 1
                            if v < (bestNeg?.v ?? 2) { bestNeg = (i, j, v) }
                        }
                    }
                }
                guard cellCount > 0 else { continue }
                if let bp = bestPos, Float(posCount) / Float(cellCount) >= 0.20 {
                    posPts.append((Double(bp.x) / Double(w), Double(bp.y) / Double(h), bp.v))
                }
                if let bn = bestNeg, Float(negCount) / Float(cellCount) >= 0.35 {
                    negPts.append((Double(bn.x) / Double(w), Double(bn.y) / Double(h), 1 - bn.v))
                }
            }
        }
        guard !posPts.isEmpty else { return [] }
        posPts.sort { $0.score > $1.score }
        negPts.sort { $0.score > $1.score }
        var out: [(point: MaskPoint, label: Int32)] = []
        for p in posPts.prefix(4) { out.append((MaskPoint(x: p.x, y: p.y), 1)) }
        for n in negPts.prefix(3) { out.append((MaskPoint(x: n.x, y: n.y), 0)) }
        return out
    }

    // MARK: - Smart Select (OKLab Edge-Guided Geodesic Fill & Match Similar)

    /// Builds perceptual OKLab, Sobel structural edge map (fused with depth discontinuity when
    /// available), local texture std-dev map, and a 256 px coarse grid for instant Smart Select.
    static func buildSmartFeatures(rgb: [Float], luma: [Float], depth: [Float]? = nil,
                                   width w: Int, height h: Int) -> Assets.SmartFeatures {
        let n = w * h
        var lab = [Float](repeating: 0, count: n * 3)
        // Mildly smooth RGB (3×3 box) so sensor grain doesn't create false edge walls, while
        // keeping architectural edges crisp.
        var sr = [Float](repeating: 0, count: n)
        var sg = [Float](repeating: 0, count: n)
        var sb = [Float](repeating: 0, count: n)
        for i in 0..<n {
            sr[i] = rgb[3 * i]
            sg[i] = rgb[3 * i + 1]
            sb[i] = rgb[3 * i + 2]
        }
        let mr = PeopleMask.boxMean(sr, width: w, height: h, radius: 1)
        let mg = PeopleMask.boxMean(sg, width: w, height: h, radius: 1)
        let mb = PeopleMask.boxMean(sb, width: w, height: h, radius: 1)

        for i in 0..<n {
            // Fast approximate sRGB -> linear (gamma 2.2) -> OKLab (Bjorn Ottosson).
            let r = mr[i] * mr[i], g = mg[i] * mg[i], b = mb[i] * mb[i]
            let l = cbrtf(max(0, 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b))
            let m = cbrtf(max(0, 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b))
            let s = cbrtf(max(0, 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b))
            lab[3 * i]     = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
            lab[3 * i + 1] = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
            lab[3 * i + 2] = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        }

        // Sobel edge magnitude in OKLab (chroma weighted 2× so hue shifts form crisp edges too).
        var edge = [Float](repeating: 0, count: n)
        if w >= 3 && h >= 3 {
            for j in 1..<(h - 1) {
                let r0 = (j - 1) * w, r1 = j * w, r2 = (j + 1) * w
                for i in 1..<(w - 1) {
                    func sobel(_ c: Int) -> Float {
                        let a00 = lab[(r0 + i - 1) * 3 + c], a01 = lab[(r0 + i) * 3 + c], a02 = lab[(r0 + i + 1) * 3 + c]
                        let a10 = lab[(r1 + i - 1) * 3 + c],                               a12 = lab[(r1 + i + 1) * 3 + c]
                        let a20 = lab[(r2 + i - 1) * 3 + c], a21 = lab[(r2 + i) * 3 + c], a22 = lab[(r2 + i + 1) * 3 + c]
                        let gx = (a02 + 2 * a12 + a22) - (a00 + 2 * a10 + a20)
                        let gy = (a20 + 2 * a21 + a22) - (a00 + 2 * a01 + a02)
                        return (gx * gx + gy * gy) * 0.0625   // divide by 4^2
                    }
                    let eSq = sobel(0) + 4.0 * sobel(1) + 4.0 * sobel(2)
                    edge[r1 + i] = eSq.squareRoot()
                }
            }
        }

        // Fuse depth discontinuity gradient into the edge barrier when a depth map is present:
        // a bright cream wall against a bright cream sky has nearly zero RGB edge, but a massive
        // depth cliff right along the roofline/cornice.
        if let depth, depth.count == n, w >= 3, h >= 3 {
            for j in 1..<(h - 1) {
                let r0 = (j - 1) * w, r1 = j * w, r2 = (j + 1) * w
                for i in 1..<(w - 1) {
                    let gx = (depth[r0 + i + 1] + 2 * depth[r1 + i + 1] + depth[r2 + i + 1])
                           - (depth[r0 + i - 1] + 2 * depth[r1 + i - 1] + depth[r2 + i - 1])
                    let gy = (depth[r2 + i - 1] + 2 * depth[r2 + i] + depth[r2 + i + 1])
                           - (depth[r0 + i - 1] + 2 * depth[r0 + i] + depth[r0 + i + 1])
                    let dEdge = (gx * gx + gy * gy).squareRoot() * 0.25 * 1.65
                    if dEdge > edge[r1 + i] { edge[r1 + i] = dEdge }
                }
            }
        }
        // Extend interior Sobel edge values to the 1 px outer frame border so horizontal
        // boundaries (cornices, horizons) never leave a 1 px leak tunnel at x = 0 or x = w - 1.
        if w >= 3 && h >= 3 {
            for j in 1..<(h - 1) {
                edge[j * w] = edge[j * w + 1]
                edge[j * w + (w - 1)] = edge[j * w + (w - 2)]
            }
            for i in 0..<w {
                edge[i] = edge[w + i]
                edge[(h - 1) * w + i] = edge[(h - 2) * w + i]
            }
        }

        // Local luminance standard deviation (texture energy): cleanly separates mottled stone
        // pillars from smooth ceilings/roads of similar average brightness.
        let texR = max(2, Int((Double(max(w, h)) * 0.008).rounded()))
        let meanL = PeopleMask.boxMean(luma, width: w, height: h, radius: texR)
        let lSq = luma.map { $0 * $0 }
        let meanLSq = PeopleMask.boxMean(lSq, width: w, height: h, radius: texR)
        var texture = [Float](repeating: 0, count: n)
        for i in 0..<n {
            texture[i] = max(0, meanLSq[i] - meanL[i] * meanL[i]).squareRoot()
        }

        // Coarse grid (≤ 256 px on long side) for ~4 ms bucketed Dijkstra.
        let coarseLong = 256
        let long = max(w, h)
        let cw: Int, ch: Int
        let cLab: [Float], cEdge: [Float], cTexture: [Float]
        if long <= coarseLong {
            cw = w; ch = h; cLab = lab; cEdge = edge; cTexture = texture
        } else {
            let scale = Double(coarseLong) / Double(long)
            cw = max(2, Int((Double(w) * scale).rounded()))
            ch = max(2, Int((Double(h) * scale).rounded()))
            var cl = [Float](repeating: 0, count: cw * ch * 3)
            var ce = [Float](repeating: 0, count: cw * ch)
            var ct = [Float](repeating: 0, count: cw * ch)
            let sx = Float(w) / Float(cw), sy = Float(h) / Float(ch)
            for j in 0..<ch {
                let y0 = min(h - 1, Int(Float(j) * sy))
                let y1 = min(h - 1, max(y0, Int(Float(j + 1) * sy) - 1))
                for i in 0..<cw {
                    let x0 = min(w - 1, Int(Float(i) * sx))
                    let x1 = min(w - 1, max(x0, Int(Float(i + 1) * sx) - 1))
                    var sumL: Float = 0, sumA: Float = 0, sumB: Float = 0, sumT: Float = 0, maxE: Float = 0
                    var count: Float = 0
                    for yy in y0...y1 {
                        let row = yy * w
                        for xx in x0...x1 {
                            let idx = row + xx
                            sumL += lab[3 * idx]; sumA += lab[3 * idx + 1]; sumB += lab[3 * idx + 2]
                            sumT += texture[idx]
                            // Preserve max edge inside each 2×2 cell so thin boundaries (white road lines!) never vanish.
                            if edge[idx] > maxE { maxE = edge[idx] }
                            count += 1
                        }
                    }
                    let inv = 1 / max(count, 1)
                    let dst = j * cw + i
                    cl[3 * dst] = sumL * inv; cl[3 * dst + 1] = sumA * inv; cl[3 * dst + 2] = sumB * inv
                    ce[dst] = maxE
                    ct[dst] = sumT * inv
                }
            }
            cLab = cl; cEdge = ce; cTexture = ct
        }
        return Assets.SmartFeatures(lab: lab, edge: edge, texture: texture,
                                    cw: cw, ch: ch, cLab: cLab, cEdge: cEdge, cTexture: cTexture)
    }

    /// Applies one or more Smart Select regions (Joint Multi-Point SAM 2.1 Tiny → per-op cached
    /// SAM 2 / Apple Vision Instance / OKLab Edge-Guided Geodesic / Match Similar).
    static func applyRegions(_ regions: [MaskRegionTap], to mask: inout [Float],
                             assets: Assets, refineEdges: Bool,
                             options: MaskEngineOptions = .load(),
                             isLiveDrag: Bool = false,
                             maskID: UUID? = nil) {
        let w = assets.width, h = assets.height
        let n = w * h
        lazy var features = assets.smartFeatures

        // Fast path: when SAM 2.1 is active & ready and all committed regions are standard Tap/Swipe
        // prompts (including `+` and `−` refinements), run ONE joint multi-point SAM 2 decode so
        // adjacent parts (e.g. towel + stone railing) and negative exclusions refine together cleanly!
        let canTryJointSAM = !isLiveDrag
            && regions.count >= 2
            && regions.allSatisfy { !$0.matchSimilar && !$0.points.isEmpty }
            && regions.contains { !$0.subtract }
            && options.wantsSAM
            && assets.sam2 != nil
            && MLModelStorage.isInstalled(.sam2Tiny)
        if canTryJointSAM,
           let jointField = jointSAMRegionsField(regions, assets: assets, refineEdges: refineEdges, options: options) {
            if let maskID { recordSelectionEngine("SAM 2.1 (ML)", for: maskID) }
            for i in 0..<n { if jointField[i] > mask[i] { mask[i] = jointField[i] } }
            return
        }

        let samReady = (assets.sam2?.isReady == true) ? 1 : 0
        let optSig = "\(options.selectBackend.rawValue)|\(options.samEnabled ? 1 : 0)|\(options.visionInstances ? 1 : 0)|\(samReady)|\(refineEdges ? 1 : 0)"

        for (idx, region) in regions.enumerated() where !region.points.isEmpty {
            let skipSAMForLiveSwipe = isLiveDrag && idx == regions.count - 1
            let opKey: NSString? = skipSAMForLiveSwipe ? nil
                : "r|\(assets.id.uuidString)|\(optSig)|\(region.hashValue)" as NSString
            if let opKey, let hit = opCache.object(forKey: opKey), hit.values.count == n {
                if let maskID, !isLiveDrag { recordSelectionEngine(hit.engine, for: maskID) }
                let field = hit.values
                if region.subtract {
                    for i in 0..<n { mask[i] *= (1 - field[i]) }
                } else {
                    for i in 0..<n { if field[i] > mask[i] { mask[i] = field[i] } }
                }
                continue
            }

            let field: [Float]
            let usedEngine: String
            let t0 = Date()
            if region.matchSimilar {
                field = similarSurfaceField(region, features: features, assets: assets, refineEdges: refineEdges)
                usedEngine = "OKLab + Texture"
                if !isLiveDrag {
                    MLMetrics.record(op: "classic_similar", model: "ClassicTexture", ms: Int(Date().timeIntervalSince(t0) * 1000))
                }
            } else if !skipSAMForLiveSwipe,
                      let mlField = samRegionField(region, assets: assets, refineEdges: refineEdges, options: options) {
                field = mlField
                usedEngine = "SAM 2.1 (ML)"
            } else if let visionField = visionInstanceRegionField(region, assets: assets, options: options) {
                field = visionField
                usedEngine = "Apple Vision Instance"
                if !isLiveDrag {
                    MLMetrics.record(op: "vision_tap_snap", model: "VisionInstance", ms: Int(Date().timeIntervalSince(t0) * 1000))
                }
            } else {
                field = connectedSurfaceField(region, features: features, assets: assets, refineEdges: refineEdges)
                usedEngine = assets.depth != nil ? "Classic + Depth" : "Classic Edge"
                if !isLiveDrag {
                    MLMetrics.record(op: "classic_tap", model: "ClassicGeodesic", ms: Int(Date().timeIntervalSince(t0) * 1000),
                                     extra: "depth_barrier=\(assets.depth != nil ? 1 : 0)")
                }
            }
            if let opKey, field.count == n {
                opCache.setObject(OpFieldBox(values: field, engine: usedEngine), forKey: opKey)
            }
            if let maskID, !isLiveDrag { recordSelectionEngine(usedEngine, for: maskID) }
            guard field.count == n else { continue }
            if region.subtract {
                for i in 0..<n { mask[i] *= (1 - field[i]) }
            } else {
                for i in 0..<n { if field[i] > mask[i] { mask[i] = field[i] } }
            }
        }
    }

    /// Runs a single joint multi-point SAM 2.1 decode combining `+` (`label = 1`) and `−` (`label = 0`)
    /// taps together. Verifies every positive tap remains selected (`>= 0.35`); if the user tapped
    /// two disconnected distant objects and joint SAM 2 dropped one, returns nil so `applyRegions`
    /// seamlessly falls back to per-region cached SAM 2 union.
    private static func jointSAMRegionsField(_ regions: [MaskRegionTap], assets: Assets,
                                             refineEdges: Bool, options: MaskEngineOptions) -> [Float]? {
        guard let sam2 = assets.sam2 else { return nil }
        var prompts: [(point: MaskPoint, label: Int32)] = []
        var positiveCheckPoints: [MaskPoint] = []
        let perRegionCap = max(1, 14 / max(regions.count, 1))
        for region in regions {
            let lbl: Int32 = region.subtract ? 0 : 1
            let pts = region.points
            let step = max(1, pts.count / perRegionCap)
            var added = 0
            for i in stride(from: 0, to: pts.count, by: step) {
                prompts.append((pts[i], lbl))
                if !region.subtract { positiveCheckPoints.append(pts[i]) }
                added += 1
                if added >= perRegionCap || prompts.count >= 16 { break }
            }
            if prompts.count >= 16 { break }
        }
        guard !prompts.isEmpty, !positiveCheckPoints.isEmpty else { return nil }
        let expand = ((regions.last?.tolerance ?? 50) - 50) / 50
        let samKey = "samJ|\(assets.id.uuidString)|\(refineEdges ? 1 : 0)|\(regions.hashValue)" as NSString
        if let hit = opCache.object(forKey: samKey), hit.values.count == assets.width * assets.height {
            return hit.values
        }
        guard var pred = sam2.predict(prompts: prompts, expand: expand,
                                      width: assets.width, height: assets.height,
                                      allowBlockingEncode: !Thread.isMainThread)
        else { return nil }
        let w = assets.width, h = assets.height
        for pt in positiveCheckPoints {
            let ix = min(max(Int((pt.x * Double(w)).rounded(.down)), 0), w - 1)
            let iy = min(max(Int((pt.y * Double(h)).rounded(.down)), 0), h - 1)
            if pred[iy * w + ix] < 0.35 { return nil }
        }
        if refineEdges {
            pred = snapEdges(pred, assets: assets, radiusScale: 0.007, eps: 1.5e-4)
        }
        opCache.setObject(OpFieldBox(values: pred, engine: "SAM 2.1 (ML)"), forKey: samKey)
        return pred
    }

    /// Runs on-device CoreML SAM 2.1 Tiny for a Tap or Swipe region when enabled & installed.
    /// Never blocks the main thread on initial 1024×1024 image encoding (`allowBlockingEncode: false`
    /// on main; `EditSession` pre-warms the encoder off the main thread and refreshes automatically).
    private static func samRegionField(_ region: MaskRegionTap, assets: Assets,
                                       refineEdges: Bool, options: MaskEngineOptions) -> [Float]? {
        guard options.wantsSAM, let sam2 = assets.sam2, MLModelStorage.isInstalled(.sam2Tiny) else { return nil }
        let pts = region.points
        let step = max(1, pts.count / 8)
        var prompts: [(point: MaskPoint, label: Int32)] = []
        for i in stride(from: 0, to: pts.count, by: step) {
            prompts.append((pts[i], 1))
            if prompts.count >= 8 { break }
        }
        let expand = (region.tolerance - 50) / 50
        guard var pred = sam2.predict(prompts: prompts, expand: expand,
                                      width: assets.width, height: assets.height,
                                      allowBlockingEncode: !Thread.isMainThread)
        else { return nil }
        if refineEdges {
            pred = snapEdges(pred, assets: assets, radiusScale: 0.007, eps: 1.5e-4)
        }
        return pred
    }

    /// Lifts a crisp individual Apple Vision person or compact foreground object instance when a tap
    /// lands directly on it. Rejects giant merged Vision blobs (≥ 35% of frame) for non-people so
    /// tapping one surface (e.g. a towel or wall) never hijacks half the scene.
    private static func visionInstanceRegionField(_ region: MaskRegionTap, assets: Assets,
                                                  options: MaskEngineOptions) -> [Float]? {
        guard options.wantsVisionSnap, region.points.count <= 3 else { return nil }
        let all = assets.personInstances + assets.subjectInstances
        guard !all.isEmpty else { return nil }
        let w = assets.width, h = assets.height
        let pt = region.points[region.points.count / 2]
        let ix = min(max(Int((pt.x * Double(w)).rounded(.down)), 0), w - 1)
        let iy = min(max(Int((pt.y * Double(h)).rounded(.down)), 0), h - 1)
        let idx = iy * w + ix

        let matching = all.filter { inst in
            guard inst.mask.count == w * h && inst.mask[idx] >= 0.50 else { return false }
            let maxArea: Float = inst.isPerson ? 0.78 : 0.35
            return inst.area < maxArea
        }
        guard let best = matching.min(by: { $0.area < $1.area }) else { return nil }
        return best.mask
    }

    /// Edge-guided geodesic region growing (256-bucket Dial's Dijkstra on the coarse 256 px grid,
    /// bilinearly upsampled and snapped onto the full 512 px luminance edges with a Guided Filter).
    /// Tapping a wall, road, or ceiling floods that entire connected surface and stops dead at
    /// sharp architectural edges; swiping across pillars auto-selects every touched pillar.
    private static func connectedSurfaceField(_ region: MaskRegionTap, features f: Assets.SmartFeatures,
                                              assets: Assets, refineEdges: Bool) -> [Float] {
        let cw = f.cw, ch = f.ch
        let cn = cw * ch
        let cLab = f.cLab, cEdge = f.cEdge, cTex = f.cTexture

        // 1. Collect all seed pixels along the tap or swipe polyline.
        var seedIndices: [Int] = []
        var seedSet = [Bool](repeating: false, count: cn)
        func addSeed(_ x: Double, _ y: Double) {
            let i = min(max(Int((x * Double(cw)).rounded(.down)), 0), cw - 1)
            let j = min(max(Int((y * Double(ch)).rounded(.down)), 0), ch - 1)
            let idx = j * cw + i
            if !seedSet[idx] { seedSet[idx] = true; seedIndices.append(idx) }
        }
        let pts = region.points
        if pts.count == 1 {
            addSeed(pts[0].x, pts[0].y)
        } else {
            for k in 0..<(pts.count - 1) {
                let ax = pts[k].x, ay = pts[k].y, bx = pts[k + 1].x, by = pts[k + 1].y
                let steps = max(1, Int(ceil(hypot((bx - ax) * Double(cw), (by - ay) * Double(ch)) / 2.0)))
                for s in 0...steps {
                    let t = Double(s) / Double(steps)
                    addSeed(ax + (bx - ax) * t, ay + (by - ay) * t)
                }
            }
        }
        guard !seedIndices.isEmpty else { return [Float](repeating: 0, count: assets.width * assets.height) }

        // 2. Build local colour prototypes + adaptive local texture/colour spread from the seeds.
        // Subsample up to 16 prototypes so a long swipe across pillars stays fast.
        let strideStep = max(1, seedIndices.count / 16)
        var protos: [(l: Float, a: Float, b: Float)] = []
        var avgTex: Float = 0
        var avgSpread: Float = 0
        var protoCount: Float = 0
        for sIdx in stride(from: 0, to: seedIndices.count, by: strideStep) {
            let idx = seedIndices[sIdx]
            let sx = idx % cw, sy = idx / cw
            var sl: Float = 0, sa: Float = 0, sb: Float = 0, st: Float = 0, cnt: Float = 0
            for jj in max(0, sy - 2)...min(ch - 1, sy + 2) {
                for ii in max(0, sx - 2)...min(cw - 1, sx + 2) {
                    let k = jj * cw + ii
                    sl += cLab[3 * k]; sa += cLab[3 * k + 1]; sb += cLab[3 * k + 2]
                    st += cTex[k]
                    cnt += 1
                }
            }
            let ml = sl / cnt, ma = sa / cnt, mb = sb / cnt
            var spreadSum: Float = 0
            for jj in max(0, sy - 2)...min(ch - 1, sy + 2) {
                for ii in max(0, sx - 2)...min(cw - 1, sx + 2) {
                    let k = jj * cw + ii
                    let dl = cLab[3 * k] - ml, da = (cLab[3 * k + 1] - ma) * 2, db = (cLab[3 * k + 2] - mb) * 2
                    spreadSum += (dl * dl + da * da + db * db).squareRoot()
                }
            }
            protos.append((ml, ma, mb))
            avgTex += st / cnt
            avgSpread += spreadSum / cnt
            protoCount += 1
        }
        let seedTex = avgTex / max(protoCount, 1)
        let seedSpread = avgSpread / max(protoCount, 1)
        // Smooth walls/roads have low seedTex (~0.01) so real edges stay rock-hard;
        // mottled stone pillars have high seedTex (~0.07) so internal mortar lines pass while
        // the huge architectural boundary to bright plaster/sky still stops the flood.
        let edgeFloor: Float = min(0.065, seedTex * 0.72)
        let colorMargin: Float = 0.025 + seedSpread * 1.15

        // 3. Bucketed Dial's Dijkstra (O(N) with 256 buckets and early exit past budget).
        let tol = Float(min(max(region.tolerance / 100, 0.05), 1.0))
        let budget: Float = 0.09 + 0.85 * tol * tol
        let maxDist = budget * 1.18
        let numBuckets = 256
        let distScale = Float(numBuckets - 1) / maxDist

        var dist = [Float](repeating: Float.greatestFiniteMagnitude, count: cn)
        var visited = [Bool](repeating: false, count: cn)
        var buckets = [[Int]](repeating: [], count: numBuckets)
        for idx in seedIndices {
            dist[idx] = 0
            buckets[0].append(idx)
        }

        let dxs = [-1, 1, 0, 0]
        let dys = [0, 0, -1, 1]

        for b in 0..<numBuckets {
            var q = 0
            while q < buckets[b].count {
                let u = buckets[b][q]
                q += 1
                if visited[u] { continue }
                visited[u] = true
                let du = dist[u]
                if du > maxDist { continue }
                let ux = u % cw, uy = u / cw
                let uL = cLab[3 * u], uA = cLab[3 * u + 1], uB = cLab[3 * u + 2]
                let uE = cEdge[u]

                for dir in 0..<4 {
                    let vx = ux + dxs[dir], vy = uy + dys[dir]
                    if vx < 0 || vx >= cw || vy < 0 || vy >= ch { continue }
                    let v = vy * cw + vx
                    if visited[v] || dist[v] <= du { continue }

                    let vL = cLab[3 * v], vA = cLab[3 * v + 1], vB = cLab[3 * v + 2]
                    let dl = vL - uL, da = (vA - uA) * 2.0, db = (vB - uB) * 2.0
                    let stepColor = (dl * dl + da * da + db * db).squareRoot()

                    let rawEdge = max(uE, cEdge[v])
                    let wallEdge = max(0, rawEdge - edgeFloor)

                    // Closest distance from pixel v to any seed prototype colour.
                    var minProto: Float = Float.greatestFiniteMagnitude
                    for p in protos {
                        let pl = vL - p.l, pa = (vA - p.a) * 2.0, pb = (vB - p.b) * 2.0
                        let d = (pl * pl + pa * pa + pb * pb).squareRoot()
                        if d < minProto { minProto = d }
                    }
                    let drift = max(0, minProto - colorMargin)

                    // Combined geodesic step cost: strong quadratic wall on real edges (stops at thin
                    // cornices and road stripes), smooth tolerance across gentle lighting gradients.
                    let stepCost = 7.5 * wallEdge * wallEdge + 0.60 * stepColor + 0.80 * drift * drift + 0.00035
                    let nd = du + stepCost
                    if nd < dist[v] && nd <= maxDist {
                        dist[v] = nd
                        let nb = min(numBuckets - 1, max(b, Int(nd * distScale)))
                        buckets[nb].append(v)
                    }
                }
            }
            buckets[b].removeAll(keepingCapacity: false)
        }

        // 4. Convert geodesic distances into a smooth 0…1 mask on the coarse grid.
        let lo = budget * 0.78
        let hi = maxDist
        let invSpan = 1 / max(hi - lo, 1e-5)
        var coarseMask = [Float](repeating: 0, count: cn)
        for i in 0..<cn {
            let d = dist[i]
            if d <= lo {
                coarseMask[i] = 1
            } else if d < hi {
                let t = (d - lo) * invSpan
                coarseMask[i] = 1 - t * t * (3 - 2 * t)
            }
        }

        // 5. Upsample to full 512 px and snap cleanly onto exact color+luma edges via RGB Guided Filter.
        let w = assets.width, h = assets.height
        var full = (cw == w && ch == h) ? coarseMask : bilinearUpsample(coarseMask, srcW: cw, srcH: ch, dstW: w, dstH: h)
        if refineEdges {
            full = snapEdges(full, assets: assets, radiusScale: 0.008, eps: 2e-4)
        }
        return full
    }

    /// Texture- and colour-aware global surface matcher (`matchSimilar == true`):
    /// tapping one stone pillar or one sunlit wall face selects ALL matching surfaces across the
    /// photo while rejecting smooth surfaces of different texture/colour, snapped cleanly with
    /// Guided Filter.
    private static func similarSurfaceField(_ region: MaskRegionTap, features f: Assets.SmartFeatures,
                                            assets: Assets, refineEdges: Bool) -> [Float] {
        let w = assets.width, h = assets.height
        let n = w * h
        let lab = f.lab, tex = f.texture

        // Sample representative patch prototypes (mean OKLab + mean texture + local colour spread).
        struct PatchProto { let l, a, b, t, spread: Float }
        var protos: [PatchProto] = []
        let pts = region.points
        let step = max(1, pts.count / 12)
        for idx in stride(from: 0, to: pts.count, by: step) {
            let cx = min(max(Int((pts[idx].x * Double(w)).rounded(.down)), 0), w - 1)
            let cy = min(max(Int((pts[idx].y * Double(h)).rounded(.down)), 0), h - 1)
            let rad = max(3, Int((Double(max(w, h)) * 0.012).rounded()))
            var sl: Float = 0, sa: Float = 0, sb: Float = 0, st: Float = 0, cnt: Float = 0
            for j in max(0, cy - rad)...min(h - 1, cy + rad) {
                let row = j * w
                for i in max(0, cx - rad)...min(w - 1, cx + rad) {
                    let k = row + i
                    sl += lab[3 * k]; sa += lab[3 * k + 1]; sb += lab[3 * k + 2]; st += tex[k]
                    cnt += 1
                }
            }
            let ml = sl / cnt, ma = sa / cnt, mb = sb / cnt, mt = st / cnt
            var spreadSum: Float = 0
            for j in max(0, cy - rad)...min(h - 1, cy + rad) {
                let row = j * w
                for i in max(0, cx - rad)...min(w - 1, cx + rad) {
                    let k = row + i
                    let dl = lab[3 * k] - ml, da = (lab[3 * k + 1] - ma) * 2, db = (lab[3 * k + 2] - mb) * 2
                    spreadSum += (dl * dl + da * da + db * db).squareRoot()
                }
            }
            protos.append(PatchProto(l: ml, a: ma, b: mb, t: mt, spread: spreadSum / cnt))
        }
        guard !protos.isEmpty else { return [Float](repeating: 0, count: n) }

        let tol = Float(min(max(region.tolerance / 100, 0.05), 1.0))
        // Locally smoothed Lab so mottled stone blocks + mortar evaluate as one coherent surface.
        let smoothR = max(2, Int((Double(max(w, h)) * 0.006).rounded()))
        var chL = [Float](repeating: 0, count: n), chA = chL, chB = chL
        for i in 0..<n { chL[i] = lab[3 * i]; chA[i] = lab[3 * i + 1]; chB[i] = lab[3 * i + 2] }
        let sL = PeopleMask.boxMean(chL, width: w, height: h, radius: smoothR)
        let sA = PeopleMask.boxMean(chA, width: w, height: h, radius: smoothR)
        let sB = PeopleMask.boxMean(chB, width: w, height: h, radius: smoothR)
        let sT = PeopleMask.boxMean(tex, width: w, height: h, radius: smoothR)

        var raw = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var best: Float = 0
            for p in protos {
                let dl = sL[i] - p.l
                let da = (sA[i] - p.a) * 2.2
                let db = (sB[i] - p.b) * 2.2
                // Weight texture difference stronger when matching a textured surface (stone pillars)
                // vs a smooth surface (plaster wall / road).
                let texWeight: Float = p.t > 0.025 ? 2.4 : 1.5
                let dt = (sT[i] - p.t) * texWeight
                let d = (dl * dl + da * da + db * db + dt * dt).squareRoot()
                let threshold = (0.045 + p.spread * 0.85) * (0.4 + 1.5 * tol)
                let lo = threshold * 0.65
                let hi = threshold * 1.25
                let wgt: Float
                if d <= lo { wgt = 1 }
                else if d >= hi { wgt = 0 }
                else {
                    let t = (d - lo) / max(hi - lo, 1e-5)
                    wgt = 1 - t * t * (3 - 2 * t)
                }
                if wgt > best { best = wgt }
            }
            raw[i] = best
        }

        if refineEdges && assets.guideLuma.count == n {
            let r = max(2, Int((Double(max(w, h)) * 0.009).rounded()))
            return PeopleMask.guidedFilter(guide: assets.guideLuma, input: raw, width: w, height: h, radius: r, eps: 1e-3)
        }
        return raw
    }

    // MARK: - Smart Shape Snap (GrabCut-style Dual-Geodesic Box & Lasso)

    /// Applies rough Box or freehand Lasso shapes, using SAM 2.1 Tiny → Apple Vision Instance →
    /// Dual-Geodesic tighten/grow onto real architectural/object edges.
    static func applyShapes(_ shapes: [MaskShapeSnap], to mask: inout [Float],
                            assets: Assets, refineEdges: Bool,
                            options: MaskEngineOptions = .load(),
                            maskID: UUID? = nil) {
        let w = assets.width, h = assets.height
        let n = w * h
        lazy var features = assets.smartFeatures

        let samReady = (assets.sam2?.isReady == true) ? 1 : 0
        let optSig = "\(options.selectBackend.rawValue)|\(options.samEnabled ? 1 : 0)|\(options.visionInstances ? 1 : 0)|\(samReady)|\(refineEdges ? 1 : 0)"
        for shape in shapes where shape.points.count >= 2 {
            let opKey = "s|\(assets.id.uuidString)|\(optSig)|\(shape.hashValue)" as NSString
            if let hit = opCache.object(forKey: opKey), hit.values.count == n {
                if let maskID { recordSelectionEngine(hit.engine, for: maskID) }
                let field = hit.values
                if shape.subtract {
                    for i in 0..<n { mask[i] *= (1 - field[i]) }
                } else {
                    for i in 0..<n { if field[i] > mask[i] { mask[i] = field[i] } }
                }
                continue
            }
            let field: [Float]
            let usedEngine: String
            let t0 = Date()
            if shape.smartSnap, let mlField = samShapeField(shape, assets: assets, refineEdges: refineEdges, options: options) {
                field = mlField
                usedEngine = "SAM 2.1 (ML)"
            } else if shape.smartSnap, let visionField = visionInstanceShapeField(shape, assets: assets, options: options) {
                field = visionField
                usedEngine = "Apple Vision Instance"
                MLMetrics.record(op: "vision_box_snap", model: "VisionInstance", ms: Int(Date().timeIntervalSince(t0) * 1000))
            } else {
                field = snappedShapeField(shape, features: features, assets: assets, refineEdges: refineEdges)
                usedEngine = !shape.smartSnap ? "Raw Shape" : (assets.depth != nil ? "Dual-Geodesic + Depth" : "Dual-Geodesic Edge")
                if shape.smartSnap {
                    MLMetrics.record(op: "classic_box", model: "ClassicDualGeodesic", ms: Int(Date().timeIntervalSince(t0) * 1000),
                                     extra: "depth_barrier=\(assets.depth != nil ? 1 : 0)")
                }
            }
            if field.count == n {
                opCache.setObject(OpFieldBox(values: field, engine: usedEngine), forKey: opKey)
            }
            if let maskID { recordSelectionEngine(usedEngine, for: maskID) }
            guard field.count == n else { continue }
            if shape.subtract {
                for i in 0..<n { mask[i] *= (1 - field[i]) }
            } else {
                for i in 0..<n { if field[i] > mask[i] { mask[i] = field[i] } }
            }
        }
    }

    /// Runs on-device CoreML SAM 2.1 Tiny for a Box or Lasso smart shape prompt.
    private static func samShapeField(_ shape: MaskShapeSnap, assets: Assets,
                                      refineEdges: Bool, options: MaskEngineOptions) -> [Float]? {
        guard options.wantsSAM, let sam2 = assets.sam2, MLModelStorage.isInstalled(.sam2Tiny) else { return nil }
        let xs = shape.points.map(\.x), ys = shape.points.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max(),
              maxX - minX > 0.005, maxY - minY > 0.005 else { return nil }
        var prompts: [(point: MaskPoint, label: Int32)] = [
            (MaskPoint(x: minX, y: minY), 2),
            (MaskPoint(x: maxX, y: maxY), 3),
        ]
        if shape.form == .lasso && shape.points.count >= 3 {
            let cx = xs.reduce(0, +) / Double(xs.count)
            let cy = ys.reduce(0, +) / Double(ys.count)
            prompts.append((MaskPoint(x: cx, y: cy), 1))
        }
        guard var pred = sam2.predict(prompts: prompts, expand: shape.expand / 100,
                                      width: assets.width, height: assets.height,
                                      allowBlockingEncode: !Thread.isMainThread)
        else { return nil }
        if refineEdges {
            pred = snapEdges(pred, assets: assets, radiusScale: 0.007, eps: 1.5e-4)
        }
        return pred
    }

    /// Snaps a drawn Box to an overlapping Apple Vision person/object instance when IoU is strong.
    private static func visionInstanceShapeField(_ shape: MaskShapeSnap, assets: Assets,
                                                 options: MaskEngineOptions) -> [Float]? {
        guard options.wantsVisionSnap, shape.form == .box, shape.points.count >= 2 else { return nil }
        let all = assets.personInstances + assets.subjectInstances
        guard !all.isEmpty else { return nil }
        let w = assets.width, h = assets.height
        let a = shape.points[0], b = shape.points[1]
        let x0 = max(0, min(w - 1, Int((min(a.x, b.x) * Double(w)).rounded(.down))))
        let x1 = max(0, min(w - 1, Int((max(a.x, b.x) * Double(w)).rounded(.up))))
        let y0 = max(0, min(h - 1, Int((min(a.y, b.y) * Double(h)).rounded(.down))))
        let y1 = max(0, min(h - 1, Int((max(a.y, b.y) * Double(h)).rounded(.up))))
        guard x0 < x1, y0 < y1 else { return nil }
        let cx = (x0 + x1) / 2, cy = (y0 + y1) / 2
        let centerIdx = cy * w + cx

        var bestMatch: (mask: [Float], iou: Float)?
        for inst in all where inst.mask.count == w * h && inst.area < 0.85 {
            guard inst.mask[centerIdx] >= 0.40 else { continue }
            var inter = 0, union = 0
            // Subsample by 4 for instant IoU check (< 0.1 ms).
            for j in stride(from: 0, to: h, by: 4) {
                let inY = (j >= y0 && j <= y1)
                let row = j * w
                for i in stride(from: 0, to: w, by: 4) {
                    let inBox = inY && (i >= x0 && i <= x1)
                    let inInst = inst.mask[row + i] >= 0.50
                    if inBox && inInst { inter += 1 }
                    if inBox || inInst { union += 1 }
                }
            }
            let iou = union > 0 ? Float(inter) / Float(union) : 0
            if iou >= 0.35, iou > (bestMatch?.iou ?? 0) {
                bestMatch = (inst.mask, iou)
            }
        }
        return bestMatch?.mask
    }

    /// Rasterizes a Box or closed Lasso polygon onto the coarse `cw × ch` grid (true = inside).
    private static func rasterizeShapeInside(_ shape: MaskShapeSnap, cw: Int, ch: Int) -> [Bool] {
        var inside = [Bool](repeating: false, count: cw * ch)
        switch shape.form {
        case .box:
            guard shape.points.count >= 2 else { return inside }
            let a = shape.points[0], b = shape.points[1]
            let x0 = max(0, min(cw - 1, Int((min(a.x, b.x) * Double(cw)).rounded(.down))))
            let x1 = max(0, min(cw - 1, Int((max(a.x, b.x) * Double(cw)).rounded(.up))))
            let y0 = max(0, min(ch - 1, Int((min(a.y, b.y) * Double(ch)).rounded(.down))))
            let y1 = max(0, min(ch - 1, Int((max(a.y, b.y) * Double(ch)).rounded(.up))))
            guard x0 <= x1, y0 <= y1 else { return inside }
            for j in y0...y1 {
                let row = j * cw
                for i in x0...x1 { inside[row + i] = true }
            }
        case .lasso:
            guard shape.points.count >= 3 else { return inside }
            let poly = shape.points.map { (x: $0.x * Double(cw), y: $0.y * Double(ch)) }
            let count = poly.count
            var minY = ch - 1, maxY = 0
            for p in poly {
                minY = min(minY, max(0, Int(floor(p.y))))
                maxY = max(maxY, min(ch - 1, Int(ceil(p.y))))
            }
            guard minY <= maxY else { return inside }
            var xs: [Double] = []
            for j in minY...maxY {
                let py = Double(j) + 0.5
                xs.removeAll(keepingCapacity: true)
                var prev = poly[count - 1]
                for curr in poly {
                    if (curr.y > py) != (prev.y > py) {
                        let t = (py - prev.y) / (curr.y - prev.y)
                        xs.append(prev.x + t * (curr.x - prev.x))
                    }
                    prev = curr
                }
                guard xs.count >= 2 else { continue }
                xs.sort()
                let row = j * cw
                var k = 0
                while k + 1 < xs.count {
                    let x0 = max(0, Int(ceil(xs[k] - 0.5)))
                    let x1 = min(cw - 1, Int(floor(xs[k + 1] - 0.5)))
                    if x0 <= x1 {
                        for i in x0...x1 { inside[row + i] = true }
                    }
                    k += 2
                }
            }
        }
        return inside
    }

    /// Dual-Geodesic foreground vs. background competition from a rough drawn shape:
    /// - If the user drew too loosely (e.g. a box around a curved arch or stone pillar), outer
    ///   corners match the outside background across real edges and tighten cleanly inward.
    /// - If the user drew too tightly (e.g. a small square inside a wall or road), matching
    ///   pixels outside the box are NOT treated as background so the foreground grows outward
    ///   to the true architectural boundary.
    private static func snappedShapeField(_ shape: MaskShapeSnap, features f: Assets.SmartFeatures,
                                          assets: Assets, refineEdges: Bool) -> [Float] {
        let cw = f.cw, ch = f.ch
        let cn = cw * ch
        let cLab = f.cLab, cEdge = f.cEdge, cTex = f.cTexture
        let inside = rasterizeShapeInside(shape, cw: cw, ch: ch)

        var insideIndices: [Int] = []
        var minX = cw, maxX = -1, minY = ch, maxY = -1
        for i in 0..<cn where inside[i] {
            insideIndices.append(i)
            let x = i % cw, y = i / cw
            if x < minX { minX = x }; if x > maxX { maxX = x }
            if y < minY { minY = y }; if y > maxY { maxY = y }
        }
        let w = assets.width, h = assets.height
        guard !insideIndices.isEmpty else { return [Float](repeating: 0, count: w * h) }

        // If smartSnap is disabled, return the exact geometric shape (softened slightly at 512 px).
        if !shape.smartSnap {
            let raw = inside.map { $0 ? Float(1) : Float(0) }
            return (cw == w && ch == h) ? raw : bilinearUpsample(raw, srcW: cw, srcH: ch, dstW: w, dstH: h)
        }

        // 1. Compute interior depth (exact L1 distance from outside of drawn shape) so sloppy rim
        // pixels don't pollute the foreground core colour model.
        var depth = [Int](repeating: 0, count: cn)
        var bfs: [Int] = []
        bfs.reserveCapacity(insideIndices.count)
        let dxs = [-1, 1, 0, 0]
        let dys = [0, 0, -1, 1]
        for idx in insideIndices {
            let x = idx % cw, y = idx / cw
            var onEdge = (x == 0 || x == cw - 1 || y == 0 || y == ch - 1)
            if !onEdge {
                for d in 0..<4 {
                    if !inside[(y + dys[d]) * cw + (x + dxs[d])] { onEdge = true; break }
                }
            }
            if onEdge { depth[idx] = 1; bfs.append(idx) }
        }
        var head = 0
        var maxDepth = 1
        while head < bfs.count {
            let u = bfs[head]; head += 1
            let nextD = depth[u] + 1
            let ux = u % cw, uy = u / cw
            for d in 0..<4 {
                let vx = ux + dxs[d], vy = uy + dys[d]
                guard vx >= 0, vx < cw, vy >= 0, vy < ch else { continue }
                let v = vy * cw + vx
                if inside[v] && depth[v] == 0 {
                    depth[v] = nextD
                    if nextD > maxDepth { maxDepth = nextD }
                    bfs.append(v)
                }
            }
        }

        // Core pixels: deep interior of the drawn shape (≥ 40% of max interior depth) so sloppy
        // rim spills (e.g. ceiling corners inside a box drawn around an arch) don't pollute F_seed.
        let coreMinDepth = max(1, Int(Double(maxDepth) * 0.40))
        var coreIndices = insideIndices.filter { depth[$0] >= coreMinDepth }
        if coreIndices.isEmpty { coreIndices = insideIndices }

        // 2. Robust median OKLab + texture of the deep interior (immune to up to ~45% outlier spill,
        // unlike a plain mean!).
        let ls = coreIndices.map { cLab[3 * $0] }.sorted()
        let as_ = coreIndices.map { cLab[3 * $0 + 1] }.sorted()
        let bs = coreIndices.map { cLab[3 * $0 + 2] }.sorted()
        let ts = coreIndices.map { cTex[$0] }.sorted()
        let mid = coreIndices.count / 2
        let medL = ls[mid], medA = as_[mid], medB = bs[mid], seedTex = ts[mid]

        // Keep only the dominant core cluster closest to the median colour so a sloppy box that
        // overlapped both a bright arch and dark ceiling seeds ONLY the target object.
        var coreDists = coreIndices.map { idx -> (Int, Float) in
            let dl = cLab[3 * idx] - medL
            let da = (cLab[3 * idx + 1] - medA) * 2.0
            let db = (cLab[3 * idx + 2] - medB) * 2.0
            return (idx, (dl * dl + da * da + db * db).squareRoot())
        }
        coreDists.sort { $0.1 < $1.1 }
        let seedSpread = coreDists[coreDists.count / 2].1
        let inlierLimit = max(0.055, min(0.14, seedSpread * 1.45))
        var fgSeeds = coreDists.filter { $0.1 <= inlierLimit }.map(\.0)
        if fgSeeds.isEmpty { fgSeeds = [coreDists[0].0] }

        var protos: [(l: Float, a: Float, b: Float)] = []
        let pStep = max(1, fgSeeds.count / 10)
        for k in stride(from: 0, to: fgSeeds.count, by: pStep) {
            let idx = fgSeeds[k]
            protos.append((cLab[3 * idx], cLab[3 * idx + 1], cLab[3 * idx + 2]))
        }

        @inline(__always)
        func minFgColorDist(_ idx: Int) -> Float {
            let l = cLab[3 * idx], a = cLab[3 * idx + 1], b = cLab[3 * idx + 2]
            var best: Float = Float.greatestFiniteMagnitude
            for p in protos {
                let dl = l - p.l, da = (a - p.a) * 2.0, db = (b - p.b) * 2.0
                let d = (dl * dl + da * da + db * db).squareRoot()
                if d < best { best = d }
            }
            return best
        }

        // 3. Build True Background seeds outside the drawn shape:
        // Include BOTH colour difference and local texture difference (so a smooth ceiling
        // adjacent to a mottled stone pillar is immediately recognized as background, while
        // matching smooth wall/road pixels right outside a too-small box remain open for growing!).
        let texWeight: Float = seedTex > 0.025 ? 2.2 : 1.0
        // Keep bgColorThreshold comfortably above natural sun-to-shade gradients (~0.06–0.09)
        // on a single painted wall or road, while well below true surface boundaries (~0.20–0.60).
        let bgColorThreshold: Float = max(0.13, min(0.24, 0.10 + seedSpread * 1.5))
        let expand = Float(min(max(shape.expand / 100, -1), 1))

        var bgSeeds: [Int] = []
        bgSeeds.reserveCapacity(cn / 2)
        for idx in 0..<cn where !inside[idx] {
            let cDist = minFgColorDist(idx)
            let tDist = abs(cTex[idx] - seedTex) * texWeight
            if (cDist * cDist + tDist * tDist).squareRoot() >= bgColorThreshold {
                bgSeeds.append(idx)
            }
        }
        // Fallback if the whole image is nearly uniform: use outer border far from the shape.
        if bgSeeds.isEmpty {
            let padX = max(8, (maxX - minX) / 2), padY = max(8, (maxY - minY) / 2)
            for j in 0..<ch {
                for i in 0..<cw {
                    if i < minX - padX || i > maxX + padX || j < minY - padY || j > maxY + padY {
                        bgSeeds.append(j * cw + i)
                    }
                }
            }
        }
        guard !bgSeeds.isEmpty else {
            let raw = inside.map { $0 ? Float(1) : Float(0) }
            return (cw == w && ch == h) ? raw : bilinearUpsample(raw, srcW: cw, srcH: ch, dstW: w, dstH: h)
        }

        // 4. Dual O(N) 256-bucket Geodesic Competition: D_fg (from foreground core) vs D_bg (from true background).
        let edgeFloor: Float = min(0.06, seedTex * 0.68)
        let colorMargin: Float = 0.022 + min(seedSpread, 0.08) * 1.1
        let maxGeodesic: Float = 1.6

        func runGeodesic(seeds: [Int], useFgDrift: Bool) -> [Float] {
            let numBuckets = 256
            let scale = Float(numBuckets - 1) / maxGeodesic
            var dist = [Float](repeating: maxGeodesic, count: cn)
            var visited = [Bool](repeating: false, count: cn)
            var buckets = [[Int]](repeating: [], count: numBuckets)
            for s in seeds {
                dist[s] = 0
                buckets[0].append(s)
            }
            for b in 0..<numBuckets {
                var q = 0
                while q < buckets[b].count {
                    let u = buckets[b][q]; q += 1
                    if visited[u] { continue }
                    visited[u] = true
                    let du = dist[u]
                    if du >= maxGeodesic { continue }
                    let ux = u % cw, uy = u / cw
                    let uL = cLab[3 * u], uA = cLab[3 * u + 1], uB = cLab[3 * u + 2]
                    let uE = cEdge[u]
                    for dir in 0..<4 {
                        let vx = ux + dxs[dir], vy = uy + dys[dir]
                        if vx < 0 || vx >= cw || vy < 0 || vy >= ch { continue }
                        let v = vy * cw + vx
                        if visited[v] || dist[v] <= du { continue }
                        let vL = cLab[3 * v], vA = cLab[3 * v + 1], vB = cLab[3 * v + 2]
                        let dl = vL - uL, da = (vA - uA) * 2.0, db = (vB - uB) * 2.0
                        let stepColor = (dl * dl + da * da + db * db).squareRoot()
                        let wallEdge = max(0, max(uE, cEdge[v]) - edgeFloor)
                        var stepCost = 24.0 * wallEdge * wallEdge + 0.28 * stepColor + 0.0001
                        if useFgDrift {
                            let drift = max(0, minFgColorDist(v) - colorMargin)
                            let tDiff = max(0, abs(cTex[v] - seedTex) - 0.025) * texWeight
                            stepCost += 1.2 * drift * drift + 0.6 * tDiff * tDiff
                        }
                        let nd = du + stepCost
                        if nd < dist[v] && nd < maxGeodesic {
                            dist[v] = nd
                            let nb = min(numBuckets - 1, max(b, Int(nd * scale)))
                            buckets[nb].append(v)
                        }
                    }
                }
                buckets[b].removeAll(keepingCapacity: false)
            }
            return dist
        }

        let dFg = runGeodesic(seeds: fgSeeds, useFgDrift: true)
        let dBg = runGeodesic(seeds: bgSeeds, useFgDrift: false)

        // 5. Combine D_fg vs D_bg with the live Tighten (−100) ↔ Auto (0) ↔ Grow (+100) slider.
        let centerRatio: Float = 0.50 - expand * 0.26
        let fgCap: Float = 0.48 + (expand > 0 ? expand * 0.55 : expand * 0.25)
        let outsidePenalty: Float = expand < 0 ? (-expand * 0.20) : 0

        var coarseMask = [Float](repeating: 0, count: cn)
        for i in 0..<cn {
            let fg = dFg[i] + (inside[i] ? 0 : outsidePenalty)
            let bg = dBg[i]
            if fg >= fgCap * 1.25 { continue }
            let denom = fg + bg
            let ratio: Float = denom > 1e-6 ? (bg / denom) : (inside[i] ? 1 : 0)
            // Soft ramp around centerRatio (width ~0.14) × fgCap ramp.
            let lo = centerRatio - 0.07, hi = centerRatio + 0.07
            var m: Float
            if ratio <= lo { m = 0 }
            else if ratio >= hi { m = 1 }
            else {
                let t = (ratio - lo) / (hi - lo)
                m = t * t * (3 - 2 * t)
            }
            if fg > fgCap * 0.85 {
                let t = min(max((fg - fgCap * 0.85) / (fgCap * 0.40), 0), 1)
                m *= (1 - t * t * (3 - 2 * t))
            }
            coarseMask[i] = m
        }

        // 6. Upsample to 512 px and snap tightly onto exact color+luma edges with RGB Guided Filter.
        var full = (cw == w && ch == h) ? coarseMask : bilinearUpsample(coarseMask, srcW: cw, srcH: ch, dstW: w, dstH: h)
        if refineEdges {
            full = snapEdges(full, assets: assets, radiusScale: 0.008, eps: 2e-4)
        }
        return full
    }

    static func bilinearUpsample(_ src: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Float] {
        var out = [Float](repeating: 0, count: dstW * dstH)
        let sx = Float(srcW) / Float(dstW), sy = Float(srcH) / Float(dstH)
        for j in 0..<dstH {
            let fy = (Float(j) + 0.5) * sy - 0.5
            let y0 = min(max(Int(floor(fy)), 0), srcH - 1)
            let y1 = min(y0 + 1, srcH - 1)
            let ty = min(max(fy - Float(y0), 0), 1)
            let row0 = y0 * srcW, row1 = y1 * srcW, dstRow = j * dstW
            for i in 0..<dstW {
                let fx = (Float(i) + 0.5) * sx - 0.5
                let x0 = min(max(Int(floor(fx)), 0), srcW - 1)
                let x1 = min(x0 + 1, srcW - 1)
                let tx = min(max(fx - Float(x0), 0), 1)
                let top = src[row0 + x0] * (1 - tx) + src[row0 + x1] * tx
                let bot = src[row1 + x0] * (1 - tx) + src[row1 + x1] * tx
                out[dstRow + i] = top * (1 - ty) + bot * ty
            }
        }
        return out
    }

    /// Stamps Add/Subtract brush strokes onto `mask`. When `edgeAware` is on, each dab samples
    /// the photo's sRGB colour under its centre and weights pixels by colour similarity so loose
    /// finger strokes hug real object edges, followed by a Guided Filter pass on the stroke field.
    static func applyStrokes(_ strokes: [MaskStroke], to mask: inout [Float],
                             assets: Assets, refineEdges: Bool) {
        let w = assets.width, h = assets.height
        let n = w * h
        let long = Double(max(w, h))
        let hasRGB = assets.guideRGB.count == n * 3
        let hasLuma = assets.guideLuma.count == n
        let invTwoSigmaSq: Float = 1 / (2 * edgeAwareColorSigma * edgeAwareColorSigma)

        for stroke in strokes {
            guard !stroke.points.isEmpty else { continue }
            let radiusPx = max(2.0, stroke.size * 0.5 * long)
            let feather = min(max(stroke.feather, 0.05), 1.0)
            let innerRatio = 1.0 - feather
            let spacingPx = max(1.5, radiusPx * 0.28)
            let edgeAware = stroke.edgeAware && hasRGB

            // Build a single stroke alpha field so self-overlapping dabs stay smooth and
            // edge-aware strokes can be guided-filtered cleanly before compositing.
            var field = [Float](repeating: 0, count: n)
            var minX = w, maxX = -1, minY = h, maxY = -1

            func stamp(atX cx: Double, y cy: Double) {
                let x0 = max(0, Int(floor(cx - radiusPx)))
                let x1 = min(w - 1, Int(ceil(cx + radiusPx)))
                let y0 = max(0, Int(floor(cy - radiusPx)))
                let y1 = min(h - 1, Int(ceil(cy + radiusPx)))
                guard x0 <= x1, y0 <= y1 else { return }
                minX = min(minX, x0); maxX = max(maxX, x1)
                minY = min(minY, y0); maxY = max(maxY, y1)

                var refR: Float = 0, refG: Float = 0, refB: Float = 0
                if edgeAware {
                    let si = min(max(Int(cx.rounded()), 0), w - 1)
                    let sj = min(max(Int(cy.rounded()), 0), h - 1)
                    let o = (sj * w + si) * 3
                    refR = assets.guideRGB[o]
                    refG = assets.guideRGB[o + 1]
                    refB = assets.guideRGB[o + 2]
                }

                for j in y0...y1 {
                    let dy = (Double(j) + 0.5) - cy
                    let dySq = dy * dy
                    let row = j * w
                    for i in x0...x1 {
                        let dx = (Double(i) + 0.5) - cx
                        let d = (dx * dx + dySq).squareRoot() / radiusPx
                        if d >= 1 { continue }
                        let spatial: Float
                        if d <= innerRatio {
                            spatial = 1
                        } else {
                            let t = Float((d - innerRatio) / feather)
                            spatial = 1 - t * t * (3 - 2 * t)
                        }
                        var weight = spatial
                        if edgeAware {
                            let o = (row + i) * 3
                            let dr = assets.guideRGB[o] - refR
                            let dg = assets.guideRGB[o + 1] - refG
                            let db = assets.guideRGB[o + 2] - refB
                            let distSq = dr * dr + dg * dg + db * db
                            weight *= exp(-distSq * invTwoSigmaSq)
                        }
                        let idx = row + i
                        if weight > field[idx] { field[idx] = weight }
                    }
                }
            }

            let pts = stroke.points
            if pts.count == 1 {
                stamp(atX: pts[0].x * Double(w), y: pts[0].y * Double(h))
            } else {
                for k in 0..<(pts.count - 1) {
                    let ax = pts[k].x * Double(w), ay = pts[k].y * Double(h)
                    let bx = pts[k + 1].x * Double(w), by = pts[k + 1].y * Double(h)
                    let dist = hypot(bx - ax, by - ay)
                    let steps = max(1, Int(ceil(dist / spacingPx)))
                    for s in 0...steps {
                        let t = Double(s) / Double(steps)
                        stamp(atX: ax + (bx - ax) * t, y: ay + (by - ay) * t)
                    }
                }
            }

            guard minX <= maxX, minY <= maxY else { continue }

            // Refine edge-aware stroke field tightly against photo luminance edges inside
            // the stroke's padded bounding box (keeps it fast even on 512 px maps).
            if edgeAware && refineEdges && hasLuma {
                let r = max(2, Int((long * brushGuideRadiusPerMille / 1000).rounded()))
                let pad = r * 2
                let bx0 = max(0, minX - pad), bx1 = min(w - 1, maxX + pad)
                let by0 = max(0, minY - pad), by1 = min(h - 1, maxY + pad)
                let bw = bx1 - bx0 + 1, bh = by1 - by0 + 1
                var subGuide = [Float](repeating: 0, count: bw * bh)
                var subField = [Float](repeating: 0, count: bw * bh)
                for j in 0..<bh {
                    let srcRow = (by0 + j) * w + bx0
                    let dstRow = j * bw
                    for i in 0..<bw {
                        subGuide[dstRow + i] = assets.guideLuma[srcRow + i]
                        subField[dstRow + i] = field[srcRow + i]
                    }
                }
                let refined = PeopleMask.guidedFilter(guide: subGuide, input: subField,
                                                      width: bw, height: bh, radius: r, eps: brushGuideEps)
                for j in 0..<bh {
                    let dstRow = (by0 + j) * w + bx0
                    let srcRow = j * bw
                    for i in 0..<bw {
                        let idx = dstRow + i
                        let v = refined[srcRow + i]
                        if stroke.subtract {
                            mask[idx] *= (1 - v)
                        } else {
                            mask[idx] = max(mask[idx], v)
                        }
                    }
                }
            } else {
                for j in minY...maxY {
                    let row = j * w
                    for i in minX...maxX {
                        let idx = row + i
                        let v = field[idx]
                        guard v > 0 else { continue }
                        if stroke.subtract {
                            mask[idx] *= (1 - v)
                        } else {
                            mask[idx] = max(mask[idx], v)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Mask CIImage Cache

    private final class MaskImageBox {
        let image: CIImage
        init(_ image: CIImage) { self.image = image }
    }

    private final class OpFieldBox {
        let values: [Float]
        let engine: String
        init(values: [Float], engine: String) {
            self.values = values
            self.engine = engine
        }
    }

    private static let imageCache: NSCache<NSString, MaskImageBox> = {
        let c = NSCache<NSString, MaskImageBox>()
        c.countLimit = 12
        return c
    }()

    /// Per-operation cache for committed Smart Select regions & Box/Lasso shapes so adding tap #9
    /// or box #7 computes ONLY the new op instead of re-solving all prior ops (~15 ms vs 500 ms).
    private static let opCache: NSCache<NSString, OpFieldBox> = {
        let c = NSCache<NSString, OpFieldBox>()
        c.countLimit = 32
        return c
    }()

    /// Caches baked `.L8` GPU edge-preserved masks (≤ 896 px, ~0.6 MB each) keyed by mask shape +
    /// geometry so dragging Exposure / Curve / Color / Detail sliders never re-runs
    /// `CIEdgePreserveUpsampleFilter` bilateral pyramids on Metal every frame (~18 ms vs 190 ms!).
    private static let framedMaskCache: NSCache<NSString, MaskImageBox> = {
        let c = NSCache<NSString, MaskImageBox>()
        c.countLimit = 16
        return c
    }()

    /// Dedicated serial queue for async edge-preserved mask bakes so Feather/Depth/Range slider
    /// refinements never wait behind multi-second Vision/Depth/SAM 2 inference on `assetQueue`.
    private static let framedBakeQueue = DispatchQueue(label: "io.github.gravelcycles.pointandshoot.framedMaskBake", qos: .userInitiated)
    /// Tracks async edge-preserved mask bakes currently queued on `framedBakeQueue` and the latest
    /// requested key per `(cacheID, mask.id)` so rapid slider drags coalesce to the newest value.
    private static let framedBakeLock = NSLock()
    nonisolated(unsafe) private static var inFlightFramedBakes: Set<String> = []
    nonisolated(unsafe) private static var latestFramedBakeKey: [String: String] = [:]
    /// Posted on the main queue when an async edge-preserved mask finishes baking into `framedMaskCache`.
    static let framedMaskDidBakeNotification = Notification.Name("MaskEngine.framedMaskDidBake")

    /// Serializes `assets(for:in:options:)` so concurrent Editor + Save BakeQueue callers share
    /// the cached `Assets` instead of running Vision + Depth AI + SAM 2 twice in parallel.
    private static let assetBuildLock = NSLock()

    static func clearMaskImages() {
        imageCache.removeAllObjects()
        framedMaskCache.removeAllObjects()
        opCache.removeAllObjects()
        engineLogLock.lock()
        lastSelectionEngine.removeAll()
        engineLogLock.unlock()
    }

    /// Frees rebuildable GPU masks and other-shot assets on iOS memory warnings while preserving
    /// tiny in-session `opCache` / `imageCache` entries so an active editor never stalls in a
    /// repeated Classic Geodesic re-solve loop.
    static func handleMemoryWarning() {
        framedMaskCache.removeAllObjects()
        assetCache.removeAllObjects()
        quickAssetCache.removeAllObjects()
    }

    static func clearAllCaches() {
        imageCache.removeAllObjects()
        framedMaskCache.removeAllObjects()
        opCache.removeAllObjects()
        assetCache.removeAllObjects()
        quickAssetCache.removeAllObjects()
        engineLogLock.lock()
        lastSelectionEngine.removeAll()
        engineLogLock.unlock()
    }

    /// Cached 0…1 greyscale `CIImage` in `base`'s upright frame for `mask`.
    /// Passing a non-nil `liveStroke` or `liveRegion` bypasses the cache for immediate previews.
    static func maskImage(for mask: EditMask, assets: Assets, cacheID: String,
                          liveStroke: MaskStroke? = nil,
                          liveRegion: MaskRegionTap? = nil,
                          options: MaskEngineOptions = .load()) -> CIImage {
        if liveStroke == nil && liveRegion == nil && !cacheID.isEmpty {
            let samReady = (assets.sam2?.isReady == true) ? 1 : 0
            let optKey = "\(options.selectBackend.rawValue)|\(options.samEnabled ? 1 : 0)|\(options.visionInstances ? 1 : 0)|\(MLModelStorage.isInstalled(.sam2Tiny) ? 1 : 0)|\(samReady)"
            let key = "\(cacheID)|\(assets.hasSemantic ? 1 : 0)|\(optKey)|\(mask.shapeKey.hashValue)" as NSString
            if let hit = imageCache.object(forKey: key) { return hit.image }
            let vals = rasterize(mask, assets: assets, liveStroke: nil, liveRegion: nil, refineEdges: true, options: options)
            let ci = greyImage(vals, width: assets.width, height: assets.height)
            imageCache.setObject(MaskImageBox(ci), forKey: key)
            return ci
        }
        let vals = rasterize(mask, assets: assets, liveStroke: liveStroke, liveRegion: liveRegion,
                             refineEdges: liveStroke == nil && liveRegion == nil, options: options)
        return greyImage(vals, width: assets.width, height: assets.height)
    }

    /// Transforms `rawMask` (512 px in `base` frame) to match `guide`'s oriented & cropped frame.
    /// When `edgePreserve` is true and `guide` is higher resolution than `rawMask`, runs Apple's
    /// GPU `CIEdgePreserveUpsampleFilter` (capped at `maxEdgePreserveGuideSide` so zoomed-in 12–48 MP
    /// views stay fast and low-RAM instead of allocating gigabyte-scale bilateral pyramids).
    static func framedMask(_ rawMask: CIImage, guide: CIImage, base: CGRect,
                           recipe: EditRecipe, applyCrop: Bool, edgePreserve: Bool) -> CIImage {
        let e = guide.extent
        if edgePreserve, e.width > 1, e.height > 1, !e.isInfinite {
            var small = EditPipeline.orient(rawMask, recipe: recipe)
            if applyCrop && recipe.crop != CGRect(x: 0, y: 0, width: 1, height: 1) {
                small = EditPipeline.crop(small, to: recipe.crop)
            }
            let se = small.extent
            let longE = max(e.width, e.height)
            let capScale = longE > maxEdgePreserveGuideSide ? (maxEdgePreserveGuideSide / longE) : 1.0
            let targetW = (e.width * capScale).rounded()
            let targetH = (e.height * capScale).rounded()
            if se.width > 4, se.height > 4, se.width < targetW * 0.92, se.height < targetH * 0.92,
               let filter = CIFilter(name: "CIEdgePreserveUpsampleFilter") {
                let guideAtOrigin = guide
                    .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                    .applyingFilter("CIColorClamp", parameters: [
                        "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                        "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
                    ])
                    .applyingFilter("CILinearToSRGBToneCurve")
                let workingGuide: CIImage
                if capScale < 0.999 {
                    workingGuide = guideAtOrigin
                        .transformed(by: CGAffineTransform(scaleX: targetW / e.width, y: targetH / e.height))
                        .cropped(to: CGRect(x: 0, y: 0, width: targetW, height: targetH))
                } else {
                    workingGuide = guideAtOrigin
                }
                let smallAtOrigin = small.transformed(by: CGAffineTransform(translationX: -se.minX, y: -se.minY))
                filter.setValue(workingGuide, forKey: kCIInputImageKey)
                filter.setValue(smallAtOrigin, forKey: "inputSmallImage")
                filter.setValue(2.5, forKey: "inputSpatialSigma")
                filter.setValue(0.06, forKey: "inputLumaSigma")
                if var upsampled = filter.outputImage {
                    upsampled = upsampled.applyingFilter("CIColorClamp", parameters: [
                        "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
                        "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
                    ])
                    if capScale < 0.999 {
                        upsampled = upsampled.clampedToExtent()
                            .transformed(by: CGAffineTransform(scaleX: e.width / targetW, y: e.height / targetH))
                    }
                    return upsampled
                        .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
                        .cropped(to: e)
                }
            }
        }
        return PeopleMask.framed(rawMask, base: base, recipe: recipe, applyCrop: applyCrop).cropped(to: e)
    }

    /// Encodes a 0…1 float mask as a compact 8-bit luminance `CIImage` (`.L8`, 1 byte/pixel —
    /// 16× smaller in RAM & Metal upload bandwidth than 4-channel `.RGBAf`).
    static func greyImage(_ values: [Float], width: Int, height: Int) -> CIImage {
        var bytes = [UInt8](repeating: 0, count: width * height)
        for i in values.indices {
            let v = min(max(values[i], 0), 1)
            bytes[i] = UInt8((v * 255.0 + 0.5).rounded(.down))
        }
        let data = Data(bytes)
        return CIImage(bitmapData: data, bytesPerRow: width,
                       size: CGSize(width: width, height: height), format: .L8, colorSpace: nil)
            .samplingLinear()
    }

    // MARK: - Core Image Rendering (Pre-Film Scene Light & Post-Tone)

    /// Returns a framed mask in `guide.extent`, baking and caching the GPU `CIEdgePreserveUpsampleFilter`
    /// result into a compact `.L8` bitmap (~0.6 MB at ≤ 896 px) once per mask shape + geometry so
    /// every Pre-Film, Post-Tone, Overlay, and slider-drag frame reuses it in 0 ms.
    static func cachedFramedMask(for mask: EditMask, assets: Assets, guide: CIImage, cacheID: String,
                                 base: CGRect, recipe: EditRecipe, applyCrop: Bool,
                                 liveStroke: MaskStroke? = nil, liveRegion: MaskRegionTap? = nil,
                                 edgePreserve: Bool,
                                 options: MaskEngineOptions = .load()) -> CIImage {
        let e = guide.extent
        let rawMask = maskImage(for: mask, assets: assets, cacheID: cacheID,
                                liveStroke: liveStroke, liveRegion: liveRegion, options: options)
        let wantsEdge = edgePreserve && !mask.kind.hasCanvasHandles && liveStroke == nil && liveRegion == nil
        guard wantsEdge, e.width > 1, e.height > 1, !e.isInfinite else {
            return PeopleMask.framed(rawMask, base: base, recipe: recipe, applyCrop: applyCrop).cropped(to: e)
        }
        guard !cacheID.isEmpty else {
            return framedMask(rawMask, guide: guide, base: base, recipe: recipe, applyCrop: applyCrop, edgePreserve: true)
        }

        let longE = max(e.width, e.height)
        let capScale = longE > maxEdgePreserveGuideSide ? (maxEdgePreserveGuideSide / longE) : 1.0
        let targetW = max(2, Int((e.width * capScale).rounded()))
        let targetH = max(2, Int((e.height * capScale).rounded()))

        let samReady = (assets.sam2?.isReady == true) ? 1 : 0
        let cropTag = applyCrop ? "\(Int((recipe.crop.minX * 1000).rounded())),\(Int((recipe.crop.minY * 1000).rounded())),\(Int((recipe.crop.width * 1000).rounded())),\(Int((recipe.crop.height * 1000).rounded()))" : "full"
        let geomTag = "\(recipe.quarterTurns)|\(recipe.flipped ? 1 : 0)|\(Int((recipe.straighten * 10).rounded()))|\(cropTag)|\(targetW)x\(targetH)"
        let optTag = "\(options.selectBackend.rawValue)|\(options.samEnabled ? 1 : 0)|\(options.visionInstances ? 1 : 0)|\(MLModelStorage.isInstalled(.sam2Tiny) ? 1 : 0)|\(samReady)"
        let key = "fm|\(cacheID)|\(assets.hasSemantic ? 1 : 0)|\(optTag)|\(mask.shapeKey.hashValue)|\(geomTag)" as NSString

        func fitCached(_ smallL8: CIImage) -> CIImage {
            let sw = smallL8.extent.width, sh = smallL8.extent.height
            guard sw > 0, sh > 0 else { return smallL8 }
            return smallL8.clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: e.width / sw, y: e.height / sh))
                .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
                .cropped(to: e)
        }

        if let hit = framedMaskCache.object(forKey: key) {
            return fitCached(hit.image)
        }

        // Never stall the main thread with a synchronous RAW demosaic + Metal bilateral upsample
        // + CPU readback while dragging Feather/Depth/Foreground/Range sliders: return the smooth
        // 512 px framed mask immediately and bake the crisp `.L8` edge-preserved mask off-main.
        if Thread.isMainThread {
            let keyStr = key as String
            let slot = "\(cacheID)|\(mask.id.uuidString)"
            framedBakeLock.lock()
            latestFramedBakeKey[slot] = keyStr
            let shouldBake = inFlightFramedBakes.insert(keyStr).inserted
            framedBakeLock.unlock()
            if shouldBake {
                // Capture a Sendable snapshot of the CIImages to bake off-main.
                struct BakeInput: @unchecked Sendable {
                    let rawMask: CIImage
                    let guide: CIImage
                }
                let input = BakeInput(rawMask: rawMask, guide: guide)
                framedBakeQueue.async {
                    defer {
                        framedBakeLock.lock()
                        inFlightFramedBakes.remove(keyStr)
                        framedBakeLock.unlock()
                    }
                    // Skip stale intermediate slider positions if a newer shape key superseded us.
                    framedBakeLock.lock()
                    let isLatest = (latestFramedBakeKey[slot] == keyStr)
                    framedBakeLock.unlock()
                    guard isLatest else { return }

                    let upsampled = framedMask(input.rawMask, guide: input.guide, base: base, recipe: recipe,
                                               applyCrop: applyCrop, edgePreserve: true)
                    let bakeBounds = CGRect(x: 0, y: 0, width: targetW, height: targetH)
                    let scaledToBake = upsampled
                        .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                        .transformed(by: CGAffineTransform(scaleX: CGFloat(targetW) / e.width, y: CGFloat(targetH) / e.height))
                        .cropped(to: bakeBounds)
                    var rgba = [UInt8](repeating: 0, count: targetW * targetH * 4)
                    assetContext.render(scaledToBake, toBitmap: &rgba, rowBytes: targetW * 4,
                                        bounds: bakeBounds, format: .RGBA8, colorSpace: nil)
                    var l8 = [UInt8](repeating: 0, count: targetW * targetH)
                    for i in 0..<(targetW * targetH) { l8[i] = rgba[4 * i] }
                    let baked = CIImage(bitmapData: Data(l8), bytesPerRow: targetW,
                                        size: CGSize(width: targetW, height: targetH), format: .L8, colorSpace: nil)
                        .samplingLinear()
                    framedMaskCache.setObject(MaskImageBox(baked), forKey: keyStr as NSString)
                    framedBakeLock.lock()
                    let stillLatest = (latestFramedBakeKey[slot] == keyStr)
                    framedBakeLock.unlock()
                    guard stillLatest else { return }
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: framedMaskDidBakeNotification, object: nil,
                                                        userInfo: ["cacheID": cacheID])
                    }
                }
            }
            return PeopleMask.framed(rawMask, base: base, recipe: recipe, applyCrop: applyCrop).cropped(to: e)
        }

        let upsampled = framedMask(rawMask, guide: guide, base: base, recipe: recipe,
                                   applyCrop: applyCrop, edgePreserve: true)
        let bakeBounds = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        let scaledToBake = upsampled
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(targetW) / e.width, y: CGFloat(targetH) / e.height))
            .cropped(to: bakeBounds)
        var rgba = [UInt8](repeating: 0, count: targetW * targetH * 4)
        assetContext.render(scaledToBake, toBitmap: &rgba, rowBytes: targetW * 4,
                            bounds: bakeBounds, format: .RGBA8, colorSpace: nil)
        var l8 = [UInt8](repeating: 0, count: targetW * targetH)
        for i in 0..<(targetW * targetH) { l8[i] = rgba[4 * i] }
        let baked = CIImage(bitmapData: Data(l8), bytesPerRow: targetW,
                            size: CGSize(width: targetW, height: targetH), format: .L8, colorSpace: nil)
            .samplingLinear()
        framedMaskCache.setObject(MaskImageBox(baked), forKey: key)
        return fitCached(baked)
    }

    /// Applies local Exposure, Highlights, Shadows and Warmth/Tint in linear scene light
    /// *before* `FilmPipeline.apply`. Positive lifts use `PeopleMask.weight` shadow-taper so
    /// blacks stay deep and never wash out grey.
    static func applyPreFilm(_ image: CIImage, masks: [EditMask], assets: Assets, cacheID: String,
                             base: CGRect, recipe: EditRecipe, applyCrop: Bool,
                             guide: CIImage? = nil,
                             edgePreserve: Bool = MaskEngineOptions.load().gpuEdgeUpsample) -> CIImage {
        var out = image
        let e = image.extent
        let maskGuide = guide ?? image
        for mask in masks where mask.isActive && mask.adjustments.hasPreFilmChanges {
            let a = mask.adjustments
            let framed = cachedFramedMask(for: mask, assets: assets, guide: maskGuide, cacheID: cacheID,
                                          base: base, recipe: recipe, applyCrop: applyCrop,
                                          edgePreserve: edgePreserve)

            // 1. Local Warmth / Tint in linear scene light (proportional RGB white-balance shift).
            if a.warmth != 0 || a.tint != 0 {
                let shifted = applyWarmthTint(out, warmth: a.warmth, tint: a.tint)
                out = shifted.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: framed,
                ]).cropped(to: e)
            }

            // 2. Local Exposure (with black-preserving shadow taper on lifts, full on darkens).
            if a.exposure != 0 {
                let stops = a.exposure / 50
                let exposed = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
                let effectiveMask: CIImage
                if stops > 0 {
                    effectiveMask = PeopleMask.weight(out, holdHighlights: false)
                        .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: framed])
                } else {
                    effectiveMask = framed
                }
                out = exposed.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: effectiveMask,
                ]).cropped(to: e)
            }

            // 3. Local Highlights (luminance-weighted exposure in upper tones).
            if a.highlights != 0 {
                let stops = (a.highlights / 100) * 2.0
                let hiWeight = toneBandWeight(out, low: 0.18, high: 0.90, invert: false)
                    .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: framed])
                let adjusted = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
                out = adjusted.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: hiWeight,
                ]).cropped(to: e)
            }

            // 4. Local Shadows (luminance-weighted exposure in lower midtones/shadows, black-safe).
            if a.shadows != 0 {
                let stops = (a.shadows / 100) * 1.8
                let loBand = toneBandWeight(out, low: 0.06, high: 0.36, invert: true)
                let safe = a.shadows > 0
                    ? loBand.applyingFilter("CIMultiplyCompositing",
                                            parameters: [kCIInputBackgroundImageKey: PeopleMask.weight(out, holdHighlights: false)])
                    : loBand
                let shWeight = safe.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: framed])
                let adjusted = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
                out = adjusted.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: shWeight,
                ]).cropped(to: e)
            }

            // 5. Local Black Point in linear scene light (mirrors RAW shadowBias: + sends deepest
            // tones to rich warm film blacks; − gently flashes/lifts crushed blacks).
            if a.blackPointValue != 0 {
                let bp = applyLinearBlackPoint(out, amount: a.blackPointValue / 100)
                out = bp.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: framed,
                ]).cropped(to: e)
            }
        }
        return out
    }

    /// Applies post-tone mask edits:
    /// - Under a film look: Contrast, Saturation, Structure, Dehaze (Light + WB already ran pre-film).
    /// - On Original (`isFilm == false`): all active mask adjustments (Exposure, Highlights, Shadows,
    ///   Contrast, Warmth, Tint, Saturation, Structure, Dehaze).
    static func applyPostTone(_ image: CIImage, masks: [EditMask], assets: Assets, cacheID: String,
                              base: CGRect, recipe: EditRecipe, applyCrop: Bool,
                              isFilm: Bool, unit: CGFloat,
                              guide: CIImage? = nil,
                              edgePreserve: Bool = MaskEngineOptions.load().gpuEdgeUpsample) -> CIImage {
        var out = image
        let e = image.extent
        let maskGuide = guide ?? image
        for mask in masks where mask.isActive {
            let a = mask.adjustments
            if isFilm && !a.hasPostFilmChanges { continue }
            let framed = cachedFramedMask(for: mask, assets: assets, guide: maskGuide, cacheID: cacheID,
                                          base: base, recipe: recipe, applyCrop: applyCrop,
                                          edgePreserve: edgePreserve)

            let hasToneOrColor = (!isFilm && (a.exposure != 0 || a.warmth != 0 || a.tint != 0
                                              || a.highlights != 0 || a.shadows != 0 || a.blackPointValue != 0))
                || a.hasAnyCurve || a.contrast != 0 || a.saturation != 0 || a.dehaze != 0 || a.structure != 0

            if hasToneOrColor {
            var adjusted = out
            if !isFilm {
                if a.exposure != 0 {
                    adjusted = adjusted.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: a.exposure / 50])
                }
                if a.warmth != 0 || a.tint != 0 {
                    adjusted = applyWarmthTint(adjusted, warmth: a.warmth, tint: a.tint)
                }
                if a.highlights < 0 || a.shadows > 0 {
                    adjusted = adjusted.applyingFilter("CIHighlightShadowAdjust", parameters: [
                        "inputHighlightAmount": 1 + min(0, a.highlights) / 100 * 0.85,
                        "inputShadowAmount": max(0, a.shadows) / 100 * 0.9,
                        "inputRadius": 12 * unit,
                    ])
                }
                if a.highlights > 0 || a.shadows < 0 {
                    let h = max(0, a.highlights) / 100
                    let s = min(0, a.shadows) / 100
                    adjusted = adjusted
                        .applyingFilter("CILinearToSRGBToneCurve")
                        .applyingFilter("CIToneCurve", parameters: [
                            "inputPoint0": CIVector(x: 0, y: 0),
                            "inputPoint1": CIVector(x: 0.25, y: max(0, 0.25 + s * 0.12)),
                            "inputPoint2": CIVector(x: 0.5, y: 0.5),
                            "inputPoint3": CIVector(x: 0.75, y: min(1, 0.75 + h * 0.12)),
                            "inputPoint4": CIVector(x: 1, y: 1),
                        ])
                        .applyingFilter("CISRGBToneCurveToLinear")
                }
                if a.blackPointValue != 0 {
                    adjusted = applyLinearBlackPoint(adjusted, amount: a.blackPointValue / 100)
                }
            }

            // Per-mask Lightroom-style Tone Curve (RGB + R/G/B point curves & parametric sliders).
            if a.hasAnyCurve {
                adjusted = ExtraGrades.applyGrade(adjusted, a.gradeParams)
            }

            if a.contrast != 0 {
                let c = a.contrast / 100
                adjusted = adjusted
                    .applyingFilter("CILinearToSRGBToneCurve")
                    .applyingFilter("CIToneCurve", parameters: [
                        "inputPoint0": CIVector(x: 0, y: 0),
                        "inputPoint1": CIVector(x: 0.25, y: min(1, max(0, 0.25 - c * 0.085))),
                        "inputPoint2": CIVector(x: 0.5, y: 0.5),
                        "inputPoint3": CIVector(x: 0.75, y: min(1, max(0, 0.75 + c * 0.085))),
                        "inputPoint4": CIVector(x: 1, y: 1),
                    ])
                    .applyingFilter("CISRGBToneCurveToLinear")
            }

            if a.saturation != 0 {
                adjusted = adjusted.applyingFilter("CIColorControls", parameters: [
                    kCIInputSaturationKey: max(0, 1 + a.saturation / 100),
                ])
            }

            if a.dehaze != 0 {
                adjusted = ExtraGrades.dehaze(adjusted, amount: a.dehaze / 100, unit: unit)
            }

            if a.structure != 0 {
                adjusted = adjusted.applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: 22 * unit,
                    kCIInputIntensityKey: a.structure / 100 * 0.9,
                ])
            }

            // On Original, preserve deep blacks & avoid clipping highlights during positive lifts.
            let effectiveMask: CIImage
            if !isFilm && a.exposure > 0 && a.blackPointValue == 0 && !a.hasAnyCurve
                && a.contrast == 0 && a.saturation == 0 && a.warmth == 0 && a.tint == 0 {
                effectiveMask = PeopleMask.weight(out, holdHighlights: true)
                    .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: framed])
            } else {
                effectiveMask = framed
            }

            out = adjusted.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: out, kCIInputMaskImageKey: effectiveMask,
            ]).cropped(to: e)
            }

            if a.blurValue > 0 {
                out = LensBlur.apply(out, blurMap: framed, amount: a.blurValue / 100, unit: unit)
            }
        }
        return out
    }

    /// Composites a darkroom rubylith red overlay over `image` showing exactly where `mask` applies.
    static func applyOverlay(_ image: CIImage, mask: EditMask, assets: Assets, cacheID: String,
                             base: CGRect, recipe: EditRecipe, applyCrop: Bool,
                             liveStroke: MaskStroke? = nil, liveRegion: MaskRegionTap? = nil,
                             opacity: Double = 0.48,
                             guide: CIImage? = nil,
                             edgePreserve: Bool = MaskEngineOptions.load().gpuEdgeUpsample) -> CIImage {
        let e = image.extent
        let maskGuide = guide ?? image
        let framed = cachedFramedMask(for: mask, assets: assets, guide: maskGuide, cacheID: cacheID,
                                      base: base, recipe: recipe, applyCrop: applyCrop,
                                      liveStroke: liveStroke, liveRegion: liveRegion,
                                      edgePreserve: edgePreserve)
        let alpha = CGFloat(min(max(opacity, 0), 1))
        let scaledMask = framed.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: alpha, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: alpha, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: alpha, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
        let tint = CIImage(color: CIColor(red: 0.92, green: 0.14, blue: 0.18)).cropped(to: e)
        return tint.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: scaledMask,
        ]).cropped(to: e)
    }

    /// Linear-light black point adjustment for film masks: positive values subtract a small black
    /// offset (clamped ≥ 0) before the film curve so the darkest tones become deep, warm, rich
    /// blacks (mirroring RAW `shadowBias`); negative values gently lift/flash deep blacks.
    private static func applyLinearBlackPoint(_ image: CIImage, amount: Double) -> CIImage {
        if amount > 0 {
            let offset = CGFloat(amount * 0.055)
            let scale = CGFloat(1 / max(1 - Double(offset), 0.5))
            return image
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: scale, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: scale, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: scale, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: -offset * scale, y: -offset * scale, z: -offset * scale, w: 0),
                ])
                .applyingFilter("CIColorClamp", parameters: [
                    "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputMaxComponents": CIVector(x: 1e6, y: 1e6, z: 1e6, w: 1),
                ])
        } else {
            let lift = CGFloat(-amount * 0.022)
            return image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: lift, y: lift, z: lift, w: 0),
            ])
        }
    }

    /// Linear white-balance shift: positive warmth warms (amber, R > B), negative cools (blue);
    /// positive tint shifts toward magenta, negative toward green.
    private static func applyWarmthTint(_ image: CIImage, warmth: Double, tint: Double) -> CIImage {
        let w = CGFloat(warmth / 100)
        let t = CGFloat(tint / 100)
        let rGain = pow(2, 0.35 * w + 0.16 * t)
        let gGain = pow(2, -0.22 * t)
        let bGain = pow(2, -0.35 * w + 0.16 * t)
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: rGain, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: gGain, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: bGain, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        ])
    }

    /// Smoothstep luminance weight (0…1) in linear light, for pre-film local Highlights/Shadows.
    private static func toneBandWeight(_ image: CIImage, low: Double, high: Double, invert: Bool) -> CIImage {
        let y = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        let luma = image
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": y, "inputGVector": y, "inputBVector": y,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputMaxComponents": CIVector(x: 1e4, y: 1e4, z: 1e4, w: 1),
            ])
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 0.45])
        let a = pow(low, 0.45), b = pow(high, 0.45)
        let from = invert ? b : a
        let to = invert ? a : b
        let k = CGFloat(1 / (to - from)), c = CGFloat(-from / (to - from))
        let cubic = CIVector(x: 0, y: 0, z: 3, w: -2)
        return luma
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: c, y: c, z: c, w: 1),
            ])
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
            ])
            .applyingFilter("CIColorPolynomial", parameters: [
                "inputRedCoefficients": cubic, "inputGreenCoefficients": cubic, "inputBlueCoefficients": cubic,
                "inputAlphaCoefficients": CIVector(x: 0, y: 1, z: 0, w: 0),
            ])
            .cropped(to: image.extent)
    }

    // MARK: - Building Per-Shot Assets

    private static let assetCache: NSCache<NSString, Assets> = {
        let c = NSCache<NSString, Assets>()
        c.countLimit = 2
        return c
    }()

    private static let quickAssetCache: NSCache<NSString, Assets> = {
        let c = NSCache<NSString, Assets>()
        c.countLimit = 2
        return c
    }()

    /// Builds (and caches per `cacheID`) lightweight guide + colour-based sky assets directly
    /// from a `CIImage` (~15 ms once; prevents main-thread re-rendering on every slider tick
    /// while full Vision + Depth assets finish loading in the background).
    static func quickAssets(from image: CIImage, cacheID: String = "") -> Assets? {
        let e = image.extent
        guard e.width > 1, e.height > 1, !e.isInfinite else { return nil }
        let key: NSString? = cacheID.isEmpty ? nil : "\(cacheID)|\(Int(e.width))x\(Int(e.height))" as NSString
        if let key, let hit = quickAssetCache.object(forKey: key) { return hit }
        let size = PeopleMask.mapSize(width: Double(e.width), height: Double(e.height))
        guard let (rgb, luma) = renderGuide(of: image, width: size.width, height: size.height) else { return nil }
        let sky = renderSkyFallback(of: image, width: size.width, height: size.height)
        let built = Assets(width: size.width, height: size.height, guideLuma: luma, guideRGB: rgb,
                           appleSky: nil, skyFallback: sky, people: nil, subject: nil, hasSemantic: false)
        if let key { quickAssetCache.setObject(built, forKey: key) }
        return built
    }

    /// Full semantic + depth + ML assets directly from an upright `CIImage` (and optional raw/HEIF
    /// file bytes for embedded Apple mattes/disparity). Used both by `assets(for:in:)` and tests.
    static func assets(from source: CIImage, originalData: Data? = nil,
                       cachedPeople: PeopleMask.Images? = nil,
                       options: MaskEngineOptions = .load(),
                       logName: String = "") -> Assets? {
        let start = Date()
        let e = source.extent
        guard e.width > 1, e.height > 1, !e.isInfinite else { return nil }
        let size = PeopleMask.mapSize(width: Double(e.width), height: Double(e.height))
        let w = size.width, h = size.height
        let n = w * h
        guard let (rgb, luma) = renderGuide(of: source, width: w, height: h) else { return nil }
        let skyFallback = renderSkyFallback(of: source, width: w, height: h)
        let guideR = max(1, Int((Double(max(w, h)) * PeopleMask.guideRadiusPerMille / 1000).rounded()))

        func refine(_ raw: [Float]) -> [Float] {
            rgbGuidedFilter(guideRGB: rgb, input: raw, width: w, height: h, radius: guideR, eps: 2.5e-4)
        }

        // 1. Apple ProRAW / Portrait embedded mattes (sky, portrait, hair, disparity/depth).
        var appleSkyArr: [Float]? = nil
        var applePersonArr: [Float]? = nil
        var embeddedDepthArr: [Float]? = nil
        var depthSource: String? = nil

        if let cachedPeople, let skyImg = cachedPeople.sky {
            appleSkyArr = renderGrey(skyImg, width: w, height: h)
        }
        if let data = originalData {
            if appleSkyArr == nil, let found = PeopleMask.appleMatte(.sky, in: data),
               let rawSky = renderGrey(found.image, width: w, height: h) {
                appleSkyArr = refine(rawSky)
            }
            if let foundPerson = PeopleMask.appleMatte(.person, in: data),
               var rawP = renderGrey(foundPerson.image, width: w, height: h) {
                if let foundHair = PeopleMask.appleMatte(.hair, in: data),
                   let rawH = renderGrey(foundHair.image, width: w, height: h) {
                    for i in 0..<n { if rawH[i] > rawP[i] { rawP[i] = rawH[i] } }
                }
                applePersonArr = refine(rawP)
            }
            if let foundDepth = PeopleMask.embeddedDepth(in: data),
               let rawD = renderRawFloat(foundDepth.image, width: w, height: h) {
                embeddedDepthArr = DepthAnythingRunner.normalizeDepth(rawD, invert: !foundDepth.isDisparity)
                depthSource = foundDepth.source
            }
        }

        // 2. Shared Apple Vision handler: Person Instance Mask (iOS 17), Foreground Instance Mask
        // (union + individual objects), and Attention Saliency fallback.
        var peopleArr: [Float]? = applePersonArr
        var personInstances: [Assets.InstanceMatte] = []
        var subjectArr: [Float]? = nil
        var subjectInstances: [Assets.InstanceMatte] = []

        var visionCG: CGImage? = nil
        if let cg = makeVisionCGImage(from: source) {
            visionCG = cg
            let handler = VNImageRequestHandler(cgImage: cg, orientation: .up)

            // 2a. iOS 17 Person Instance Mask (sharper than PersonSegmentation + individual people).
            if options.visionInstances {
                let tPerson = Date()
                let personReq = VNGeneratePersonInstanceMaskRequest()
                do {
                    try handler.perform([personReq])
                    if let res = personReq.results?.first, !res.allInstances.isEmpty {
                        if let buf = try? res.generateScaledMaskForImage(forInstances: res.allInstances, from: handler),
                           let raw = renderGrey(CIImage(cvPixelBuffer: buf, options: [.colorSpace: NSNull()]), width: w, height: h) {
                            let refined = refine(raw)
                            if let ap = peopleArr {
                                var merged = ap
                                for i in 0..<n { if refined[i] > merged[i] { merged[i] = refined[i] } }
                                peopleArr = merged
                            } else {
                                peopleArr = refined
                            }
                        }
                        for inst in res.allInstances {
                            if let buf = try? res.generateScaledMaskForImage(forInstances: IndexSet(integer: inst), from: handler),
                               let raw = renderGrey(CIImage(cvPixelBuffer: buf, options: [.colorSpace: NSNull()]), width: w, height: h) {
                                let refined = refine(raw)
                                let area = refined.reduce(0, +) / Float(max(n, 1))
                                if area > 0.002 {
                                    personInstances.append(Assets.InstanceMatte(mask: refined, area: area, isPerson: true))
                                }
                            }
                        }
                    }
                    MLMetrics.record(op: "vision_person_inst", model: "VisionPersonInst",
                                     ms: Int(Date().timeIntervalSince(tPerson) * 1000), ok: true,
                                     extra: "instances=\(personInstances.count)")
                } catch {
                    MLMetrics.record(op: "vision_person_inst", model: "VisionPersonInst",
                                     ms: Int(Date().timeIntervalSince(tPerson) * 1000), ok: false)
                    Diag.error(.editor, "person instance segmentation failed", error)
                }
            }

            // Fallback to cached PeopleMask (VNGeneratePersonSegmentationRequest) if person instances returned nothing.
            if peopleArr == nil, let cachedPeople {
                peopleArr = renderGrey(cachedPeople.people, width: w, height: h)
            }

            // 2b. Foreground Instance Mask (union subject + individual foreground objects).
            let tFg = Date()
            let fgReq = VNGenerateForegroundInstanceMaskRequest()
            do {
                try handler.perform([fgReq])
                if let res = fgReq.results?.first, !res.allInstances.isEmpty {
                    if let buf = try? res.generateScaledMaskForImage(forInstances: res.allInstances, from: handler),
                       let raw = renderGrey(CIImage(cvPixelBuffer: buf, options: [.colorSpace: NSNull()]), width: w, height: h) {
                        subjectArr = refine(raw)
                    }
                    if options.visionInstances {
                        for inst in res.allInstances.prefix(8) {
                            if let buf = try? res.generateScaledMaskForImage(forInstances: IndexSet(integer: inst), from: handler),
                               let raw = renderGrey(CIImage(cvPixelBuffer: buf, options: [.colorSpace: NSNull()]), width: w, height: h) {
                                let refined = refine(raw)
                                let area = refined.reduce(0, +) / Float(max(n, 1))
                                if area > 0.002 {
                                    subjectInstances.append(Assets.InstanceMatte(mask: refined, area: area, isPerson: false))
                                }
                            }
                        }
                    }
                }
                MLMetrics.record(op: "vision_fg_inst", model: "VisionForegroundInst",
                                 ms: Int(Date().timeIntervalSince(tFg) * 1000), ok: true,
                                 extra: "instances=\(subjectInstances.count)")
            } catch {
                MLMetrics.record(op: "vision_fg_inst", model: "VisionForegroundInst",
                                 ms: Int(Date().timeIntervalSince(tFg) * 1000), ok: false)
                Diag.error(.editor, "mask subject segmentation failed", error)
            }

            // 2c. Attention-based saliency fallback when Foreground Instance finds nothing.
            if subjectArr == nil && peopleArr == nil {
                let salReq = VNGenerateAttentionBasedSaliencyImageRequest()
                if (try? handler.perform([salReq])) != nil,
                   let buf = salReq.results?.first?.pixelBuffer,
                   let raw = renderGrey(CIImage(cvPixelBuffer: buf, options: [.colorSpace: NSNull()]), width: w, height: h) {
                    subjectArr = refine(raw)
                }
            }
        } else if peopleArr == nil, let cachedPeople {
            peopleArr = renderGrey(cachedPeople.people, width: w, height: h)
        }

        // 3. Depth map resolution:
        //    - `.auto` (default): prefer real embedded iPhone LiDAR/Portrait disparity/depth
        //      when present (instant, calibrated hardware depth, zero ML latency); otherwise
        //      fall back to on-device CoreML Depth Anything V2 Small.
        //    - `.iphone`: use embedded iPhone depth map only.
        //    - `.ml`: force Depth Anything V2 even when an iPhone depth map is embedded.
        var depthArr = embeddedDepthArr
        let wantsMLDepth: Bool = {
            guard options.depthMLEnabled && MLModelStorage.isInstalled(.depthAnythingV2) else { return false }
            switch options.depthPreference {
            case .auto: return embeddedDepthArr == nil
            case .iphone: return false
            case .ml: return true
            }
        }()
        if wantsMLDepth, let mlDepth = DepthAnythingRunner.predict(from: source, width: w, height: h) {
            depthArr = mlDepth
            depthSource = "Depth Anything V2"
        }

        // Pass the flat 1024 px CGImage (not the RAW-backed `source`) into SAM2Session so we
        // never pin a 48 MP CIRAWFilter or DNG memory map in RAM.
        let samSource = visionCG.map { CIImage(cgImage: $0) } ?? source
        let samSession = SAM2Session(sourceImage: samSource)
        let built = Assets(width: w, height: h,
                           guideLuma: luma, guideRGB: rgb,
                           appleSky: appleSkyArr, skyFallback: skyFallback,
                           people: peopleArr, subject: subjectArr,
                           personInstances: personInstances, subjectInstances: subjectInstances,
                           depth: depthArr, depthSource: depthSource,
                           hasEmbeddedDepth: embeddedDepthArr != nil,
                           sam2: samSession, hasSemantic: true)
        if !logName.isEmpty {
            let totalMs = Int(Date().timeIntervalSince(start) * 1000)
            Diag.log(.editor, String(format: "mask assets %@: built in %ld ms (%ld×%ld, sky=%d, people=%d[%d], subject=%d[%d], depth=%@)",
                                     logName, totalMs, w, h,
                                     appleSkyArr != nil ? 1 : 0, peopleArr != nil ? 1 : 0, personInstances.count,
                                     subjectArr != nil ? 1 : 0, subjectInstances.count,
                                     depthSource ?? "none"))
            MLMetrics.record(op: "assets_total", model: "MaskAssets", ms: totalMs, ok: true,
                             extra: "size=\(w)x\(h) depth=\((depthSource ?? "none").replacingOccurrences(of: " ", with: "_"))")
        }
        return built
    }

    #if !APP_EXTENSION
    /// Async wrapper running on `MaskEngine.assetQueue` so Vision + Depth extraction NEVER blocks
    /// Swift Concurrency's cooperative thread pool (keeps `EditSession.load` / "Developing…" instant).
    static func loadAssetsAsync(for shot: Shot, in dir: URL, options: MaskEngineOptions = .load()) async -> Assets? {
        await withCheckedContinuation { cont in
            assetQueue.async {
                cont.resume(returning: assets(for: shot, in: dir, options: options))
            }
        }
    }

    /// Full semantic + depth + ML + edge-guide assets for a shot, cached in memory per shot.
    /// Serialized so concurrent Editor + Save BakeQueue callers share one build. Blocking: call off main.
    static func assets(for shot: Shot, in dir: URL, options: MaskEngineOptions = .load()) -> Assets? {
        let original = ShotRenderer.originalURL(for: shot, in: dir)
        let stamp = AppleToneMap.fileStamp(original)
        let mlKey = "\(options.depthMLEnabled && MLModelStorage.isInstalled(.depthAnythingV2) ? 1 : 0)|\(options.depthPreference.rawValue)|\(options.visionInstances ? 1 : 0)"
        let key = "\(shot.id.uuidString)|\(stamp.size)|\(stamp.date)|\(mlKey)" as NSString
        if let hit = assetCache.object(forKey: key) { return hit }

        assetBuildLock.lock()
        defer { assetBuildLock.unlock() }
        if let hit = assetCache.object(forKey: key) { return hit }

        let name = String(shot.id.uuidString.prefix(8))
        guard let source = PeopleMask.visionSource(shot, in: dir) else { return nil }
        let originalData = ShotRenderer.originalData(shot, in: dir)
        // Only read PeopleMask if already cached on disk (avoids running Vision person segmentation
        // twice — ~2 s saved per photo — since `assets(from:)` already runs iOS 17 Person Instance
        // Mask and reads ProRAW sky/portrait/hair mattes directly).
        let peopleFile = dir.appendingPathComponent(PeopleMask.fileName)
        let cachedPeople = FileManager.default.fileExists(atPath: peopleFile.path)
            ? PeopleMask.masks(for: shot, in: dir)
            : nil
        guard let built = assets(from: source, originalData: originalData, cachedPeople: cachedPeople,
                                 options: options, logName: name) else { return nil }
        assetCache.setObject(built, forKey: key)
        return built
    }
    #endif

    // MARK: - Helpers

    private static func makeVisionCGImage(from image: CIImage) -> CGImage? {
        let e = image.extent
        guard e.width > 1, e.height > 1 else { return nil }
        let s = min(1, CGFloat(visionLongSide) / max(e.width, e.height))
        let small = image
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
        let rect = CGRect(x: 0, y: 0, width: max(1, (e.width * s).rounded()), height: max(1, (e.height * s).rounded()))
        return assetContext.createCGImage(small, from: rect, format: .RGBA8,
                                          colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    private static func renderRawFloat(_ m: CIImage, width: Int, height: Int) -> [Float]? {
        let me = m.extent
        guard me.width > 0, me.height > 0, !me.isInfinite else { return nil }
        let sx = CGFloat(width) / me.width, sy = CGFloat(height) / me.height
        let scaled = m.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -me.minX, y: -me.minY)
                .concatenating(CGAffineTransform(scaleX: sx, y: sy)))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var px = [Float](repeating: 0, count: width * height * 4)
        assetContext.render(scaled.cropped(to: bounds), toBitmap: &px, rowBytes: width * 16,
                            bounds: bounds, format: .RGBAf, colorSpace: nil)
        var out = [Float](repeating: 0, count: width * height)
        for i in out.indices { out[i] = px[4 * i] }
        return out
    }

    private static func renderGuide(of image: CIImage, width: Int, height: Int) -> (rgb: [Float], luma: [Float])? {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return nil }
        let t = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: CGFloat(width) / e.width, y: CGFloat(height) / e.height))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var px = [Float](repeating: 0, count: width * height * 4)
        assetContext.render(image.clampedToExtent().transformed(by: t).cropped(to: bounds),
                            toBitmap: &px, rowBytes: width * 16, bounds: bounds,
                            format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let n = width * height
        var rgb = [Float](repeating: 0, count: n * 3)
        var luma = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let r = min(max(px[4 * i], 0), 1)
            let g = min(max(px[4 * i + 1], 0), 1)
            let b = min(max(px[4 * i + 2], 0), 1)
            rgb[3 * i] = r; rgb[3 * i + 1] = g; rgb[3 * i + 2] = b
            luma[i] = min(max(0.2126 * r + 0.7152 * g + 0.0722 * b, 0), 1)
        }
        return (rgb, luma)
    }

    private static func renderSkyFallback(of image: CIImage, width: Int, height: Int) -> [Float] {
        let e = image.extent
        let unit = max(e.width, e.height) / 1000
        let sky = ExtraGrades.skyMask(image, unit: unit)
        return renderGrey(sky, width: width, height: height) ?? [Float](repeating: 0, count: width * height)
    }

    private static func renderGrey(_ m: CIImage, width: Int, height: Int) -> [Float]? {
        let me = m.extent
        guard me.width > 0, me.height > 0, !me.isInfinite else { return nil }
        let sx = CGFloat(width) / me.width, sy = CGFloat(height) / me.height
        let scaled = m.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -me.minX, y: -me.minY)
                .concatenating(CGAffineTransform(scaleX: sx, y: sy)))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var px = [Float](repeating: 0, count: width * height * 4)
        assetContext.render(scaled.cropped(to: bounds), toBitmap: &px, rowBytes: width * 16,
                            bounds: bounds, format: .RGBAf, colorSpace: nil)
        var out = [Float](repeating: 0, count: width * height)
        for i in out.indices { out[i] = min(max(px[4 * i], 0), 1) }
        return out
    }
}
