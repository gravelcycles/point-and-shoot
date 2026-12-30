import CoreImage
import Foundation
#if !APP_EXTENSION
import SwiftUI
#endif

/// Optical depth-of-field / focus blur engine shared by BOTH:
/// 1. Dedicated `Texture → Focus` (tap-to-focus + Depth Anything V2 / Apple Disparity /
///    Vision Subject / radial lens fallback), and
/// 2. Per-mask `Mask → Detail → Blur` (any Background, Depth, Select, Radial, Linear, or Brush mask).
///
/// Rendering runs in extended linear sRGB using premultiplied normalized `CIMaskedVariableBlur`
/// (2.1 ms at 2400×1800 on Metal):
/// - Zero subject halo bleed (sharp foreground pixels are masked out before blurring and
///   normalized via `unpremultiplyingAlpha` + `settingAlphaOne`).
/// - Linear-light blurring lets specular highlights bloom into creamy bokeh circles.
/// - Radius scales by `unit = max(w, h) / 1000` so previews, 4096 px zooms, and full exports match.
enum LensBlur {
    /// Maximum optical blur radius in per-mille of the long side at `amount = 1.0` (f/1.4).
    static let maxRadiusPerMille: Double = 26.0

    /// Formats the 0…100 Blur slider as an optical aperture (`Off` at 0, `f/16` … `f/1.4`).
    static func apertureLabel(_ amount: Double) -> String {
        let a = min(max(amount, 0), 100)
        guard a >= 0.5 else { return "Off" }
        // Logarithmic f-stop mapping: 1 → f/16, 50 → f/4.7, 100 → f/1.4.
        let f = 16.0 * pow(1.4 / 16.0, a / 100.0)
        if f >= 9.5 { return String(format: "f/%.0f", f.rounded()) }
        return String(format: "f/%.1f", f)
    }

    // MARK: - Optical Circle of Confusion (pure math, unit-tested)

    /// Computes a per-pixel 0…1 Circle-of-Confusion blur map from a normalized depth map
    /// (`0 = far`, `1 = near`).
    /// - `focalDepth`: normalized focal plane depth (`0 = far`, `1 = near`).
    /// - `range`: depth-of-field width (`0…100`, default `30`).
    /// - `subjectProtect`: optional subject matte (`0…1`); when auto-focusing on the subject,
    ///   keeps the subject core sharp even across thin edges like hair or glasses.
    static func circleOfConfusion(depth: [Float], width: Int, height: Int,
                                  focalDepth: Float, range: Double,
                                  subjectProtect: [Float]? = nil) -> [Float] {
        let n = width * height
        guard n > 0, depth.count == n else { return [] }
        let r = Float(min(max(range, 0), 100) / 100.0)
        // Sharp focal zone half-width: tight razor slice at 0, broad zone at 100.
        let halfWidth: Float = 0.035 + r * 0.22
        // Optical ramp from edge of sharp zone to full bokeh.
        let transition: Float = 0.14 + halfWidth * 0.85
        let invTrans: Float = 1.0 / max(transition, 1e-4)
        let f = min(max(focalDepth, 0), 1)
        let protect = (subjectProtect?.count == n) ? subjectProtect : nil

        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let dist = abs(depth[i] - f)
            if dist <= halfWidth {
                out[i] = 0
                continue
            }
            let t = min(max((dist - halfWidth) * invTrans, 0), 1)
            // Smoothstep + gentle optical power curve so distant background reaches rich bokeh.
            let smooth = t * t * (3 - 2 * t)
            var coc = powf(smooth, 0.88)
            if let protect {
                let s = protect[i]
                // Only protect subject pixels reasonably close to the focal plane (so tapping
                // the background to blur the foreground still blurs the subject cleanly!).
                if s > 0.05 && dist < halfWidth + transition * 0.85 {
                    coc *= max(0, 1 - 0.88 * s)
                }
            }
            out[i] = coc
        }
        return out
    }

    /// Weighted median depth (0…100) of the photo's main subject (or people, or center patch),
    /// used as the automatic focal plane when `recipe.focusDepth == nil`.
    static func autoFocalDepth(assets: MaskEngine.Assets) -> Double {
        guard let depth = assets.sharpDepth ?? assets.depth,
              depth.count == assets.width * assets.height else {
            return 65
        }
        let weights = assets.subject ?? assets.people
        return Double(weightedMedianDepth(depth: depth, weights: weights,
                                          width: assets.width, height: assets.height)) * 100.0
    }

    /// Samples the 5×5 median depth (0…100) at a normalized point (`0…1` top-left origin in
    /// the upright uncropped `base` frame). Returns nil when the shot has no depth map.
    static func sampleDepth(at point: MaskPoint, in assets: MaskEngine.Assets) -> Double? {
        guard let depth = assets.sharpDepth ?? assets.depth,
              depth.count == assets.width * assets.height,
              assets.width > 0, assets.height > 0 else { return nil }
        let w = assets.width, h = assets.height
        let cx = min(w - 1, max(0, Int((point.x * Double(w)).rounded(.down))))
        let cy = min(h - 1, max(0, Int((point.y * Double(h)).rounded(.down))))
        var samples: [Float] = []
        samples.reserveCapacity(25)
        for dy in -2...2 {
            let y = min(h - 1, max(0, cy + dy))
            for dx in -2...2 {
                let x = min(w - 1, max(0, cx + dx))
                samples.append(depth[y * w + x])
            }
        }
        samples.sort()
        return Double(samples[samples.count / 2]) * 100.0
    }

    /// Histogram-based weighted median depth in 0…1 (O(N), ~0.2 ms on 512 px grid).
    private static func weightedMedianDepth(depth: [Float], weights: [Float]?,
                                            width: Int, height: Int) -> Float {
        let bins = 128
        var hist = [Float](repeating: 0, count: bins)
        var total: Float = 0
        if let weights, weights.count == width * height {
            for i in depth.indices {
                let w = weights[i]
                guard w > 0.15 else { continue }
                let b = min(bins - 1, max(0, Int(depth[i] * Float(bins - 1))))
                hist[b] += w
                total += w
            }
        }
        if total < 10 {
            // Fallback: center 30% of the frame.
            let x0 = Int(Double(width) * 0.35), x1 = Int(Double(width) * 0.65)
            let y0 = Int(Double(height) * 0.35), y1 = Int(Double(height) * 0.65)
            for y in y0..<max(y0 + 1, y1) {
                for x in x0..<max(x0 + 1, x1) {
                    let d = depth[y * width + x]
                    let b = min(bins - 1, max(0, Int(d * Float(bins - 1))))
                    hist[b] += 1
                    total += 1
                }
            }
        }
        guard total > 0 else { return 0.65 }
        let target = total * 0.5
        var acc: Float = 0
        for b in 0..<bins {
            acc += hist[b]
            if acc >= target {
                return Float(b) / Float(bins - 1)
            }
        }
        return 0.65
    }

    // MARK: - Blur Map Construction & Caching

    private struct MapKey: Hashable {
        let assetsID: UUID?
        let focalBin: Int          // -1 = auto, else 0…200 (0.5 steps)
        let rangeBin: Int          // 0…200
        let tapX: Int              // -1 = none, else 0…1000
        let tapY: Int
        let crop: CGRect
        let turns: Int
        let flipped: Bool
        let straightenBin: Int
        let applyCrop: Bool
        let w: Int
        let h: Int
    }

    private static let cacheLock = NSLock()
    private static var mapCache: [MapKey: (map: CIImage, source: String)] = [:]
    private static var cacheOrder: [MapKey] = []

    static func clearCache() {
        cacheLock.lock()
        mapCache.removeAll()
        cacheOrder.removeAll()
        cacheLock.unlock()
    }

    /// Human-readable description of what's driving Focus Blur for the canvas chip.
    static func activeSourceLabel(recipe: EditRecipe, assets: MaskEngine.Assets?) -> (label: String, isML: Bool) {
        if let src = assets?.depthSource {
            return (src, src.contains("Depth Anything") || src.contains("iPhone"))
        }
        if recipe.focusPoint == nil, (assets?.subject != nil || assets?.people != nil) {
            return ("Vision Subject", false)
        }
        return ("Radial Focus", false)
    }

    /// Builds (or fetches from cache) the framed 0…1 optical blur map for `recipe`.
    /// 0 = razor sharp, 1 = full blur.
    static func blurMap(recipe: EditRecipe, assets: MaskEngine.Assets?,
                        base: CGRect, framedExtent: CGRect, applyCrop: Bool) -> (map: CIImage, source: String) {
        let key = MapKey(
            assetsID: assets?.id,
            focalBin: recipe.focusDepth.map { Int(($0 * 2).rounded()) } ?? -1,
            rangeBin: Int((recipe.focusRangeValue * 2).rounded()),
            tapX: recipe.focusPoint.map { Int(($0.x * 1000).rounded()) } ?? -1,
            tapY: recipe.focusPoint.map { Int(($0.y * 1000).rounded()) } ?? -1,
            crop: recipe.crop,
            turns: recipe.quarterTurns,
            flipped: recipe.flipped,
            straightenBin: Int((recipe.straighten * 10).rounded()),
            applyCrop: applyCrop,
            w: Int(framedExtent.width.rounded()),
            h: Int(framedExtent.height.rounded())
        )
        cacheLock.lock()
        if let hit = mapCache[key] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let built: (map: CIImage, source: String)
        if let assets, let depth = assets.sharpDepth ?? assets.depth,
           depth.count == assets.width * assets.height {
            let focal: Float
            let isAutoSubject: Bool
            if let explicit = recipe.focusDepth {
                focal = Float(min(max(explicit, 0), 100) / 100.0)
                isAutoSubject = recipe.focusPoint == nil
            } else if let pt = recipe.focusPoint, let sampled = sampleDepth(at: pt, in: assets) {
                focal = Float(sampled / 100.0)
                isAutoSubject = false
            } else {
                focal = Float(autoFocalDepth(assets: assets) / 100.0)
                isAutoSubject = true
            }
            let protect = isAutoSubject ? (assets.subject ?? assets.people) : nil
            let coc = circleOfConfusion(depth: depth, width: assets.width, height: assets.height,
                                        focalDepth: focal, range: recipe.focusRangeValue,
                                        subjectProtect: protect)
            let raw = greyCIImage(coc, width: assets.width, height: assets.height)
            let framed = PeopleMask.framed(raw, base: base, recipe: recipe, applyCrop: applyCrop)
                .cropped(to: framedExtent)
            built = (framed, assets.depthSource ?? "Depth Map")
        } else if let assets, recipe.focusPoint == nil,
                  let subj = assets.subject ?? assets.people,
                  subj.count == assets.width * assets.height {
            // Portrait fallback when no depth map is installed: keep subject sharp, blur background.
            let inv = subj.map { max(0, min(1, 1 - $0)) }
            let raw = greyCIImage(inv, width: assets.width, height: assets.height)
            let framed = PeopleMask.framed(raw, base: base, recipe: recipe, applyCrop: applyCrop)
                .cropped(to: framedExtent)
            built = (framed, "Vision Subject")
        } else {
            // Radial lens-focus fallback (works anywhere, even without ML models or in simulator).
            let pt = recipe.focusPoint ?? MaskPoint(x: 0.5, y: 0.5)
            // Transform base-normalized focus point into framed coordinates.
            var geomRecipe = recipe
            if !applyCrop { geomRecipe.crop = CGRect(x: 0, y: 0, width: 1, height: 1) }
            let baseAspect = Double(base.width / max(base.height, 1))
            let framedPt = MaskCoordinates.baseToFramed(pt, recipe: geomRecipe, baseAspect: baseAspect)
            let cx = framedExtent.minX + CGFloat(framedPt.x) * framedExtent.width
            let cy = framedExtent.minY + CGFloat(1 - framedPt.y) * framedExtent.height
            let minDim = min(framedExtent.width, framedExtent.height)
            let rNorm = CGFloat(min(max(recipe.focusRangeValue, 0), 100) / 100.0)
            let r0 = minDim * (0.12 + rNorm * 0.24)
            let r1 = r0 + minDim * (0.28 + rNorm * 0.20)
            let radial = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: cx, y: cy),
                "inputRadius0": r0,
                "inputRadius1": r1,
                "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 1),
                "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
            ])!.outputImage!.cropped(to: framedExtent)
            built = (radial, "Radial Focus")
        }

        cacheLock.lock()
        if mapCache[key] == nil { cacheOrder.append(key) }
        mapCache[key] = built
        while cacheOrder.count > 8 {
            mapCache.removeValue(forKey: cacheOrder.removeFirst())
        }
        cacheLock.unlock()
        return built
    }

    private static func greyCIImage(_ values: [Float], width: Int, height: Int) -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for i in values.indices {
            let v = min(max(values[i], 0), 1)
            px[4 * i] = v; px[4 * i + 1] = v; px[4 * i + 2] = v
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16,
                       size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil)
            .samplingLinear()
    }

    // MARK: - Halo-Free GPU Optical Blur

    /// Applies halo-free, spatially-varying optical lens blur to `image` in linear light.
    /// - `blurMap`: 0 = razor sharp, 1 = full blur (`amount` in 0…1).
    /// - `unit`: `max(width, height) / 1000` so blur radius matches across preview & export.
    static func apply(_ image: CIImage, blurMap: CIImage, amount: Double, unit: CGFloat) -> CIImage {
        let a = min(max(amount, 0), 1)
        guard a > 0.001 else { return image }
        let bounds = image.extent
        guard bounds.width >= 2, bounds.height >= 2, !bounds.isInfinite else { return image }
        let fullRadius = a * maxRadiusPerMille * Double(unit)
        guard fullRadius >= 0.35 else { return image }

        // Move blurMap's red channel into alpha so premultiplying zeroes out sharp foreground
        // pixels BEFORE blurring — preventing bright subjects from bleeding a halo into the
        // blurred background.
        let maskInAlpha = blurMap.cropped(to: bounds).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0),
        ])
        let isolated = image.applyingFilter("CISourceInCompositing", parameters: [
            kCIInputBackgroundImageKey: maskInAlpha,
        ])

        // Half-res blur for medium/large radii (4× faster, ~2.1 ms on 2400×1800, visually
        // identical for radii > 3.5 px); full-res for subtle micro-blur.
        let useHalf = fullRadius > 3.5 && bounds.width >= 64 && bounds.height >= 64
        let blurred: CIImage
        if useHalf {
            let down = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)
                .concatenating(CGAffineTransform(scaleX: 0.5, y: 0.5))
            let halfBounds = CGRect(x: 0, y: 0, width: bounds.width * 0.5, height: bounds.height * 0.5)
            let smallImg = isolated.clampedToExtent().transformed(by: down)
            let smallMask = blurMap.cropped(to: bounds).clampedToExtent().transformed(by: down)
            let mvb = smallImg.applyingFilter("CIMaskedVariableBlur", parameters: [
                kCIInputRadiusKey: fullRadius * 0.5,
                "inputMask": smallMask,
            ])
            let up = CGAffineTransform(scaleX: 2.0, y: 2.0)
                .concatenating(CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
            blurred = mvb
                .unpremultiplyingAlpha()
                .settingAlphaOne(in: halfBounds)
                .transformed(by: up)
                .cropped(to: bounds)
        } else {
            let mvb = isolated.clampedToExtent().applyingFilter("CIMaskedVariableBlur", parameters: [
                kCIInputRadiusKey: fullRadius,
                "inputMask": blurMap.cropped(to: bounds).clampedToExtent(),
            ])
            blurred = mvb
                .unpremultiplyingAlpha()
                .settingAlphaOne(in: bounds)
                .cropped(to: bounds)
        }

        // Smoothly composite blurred background over sharp original using blurMap.
        return blurred.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image,
            kCIInputMaskImageKey: blurMap.cropped(to: bounds),
        ]).cropped(to: bounds)
    }

    /// Subtle warm-amber focus visualizer showing the sharp focal plane (clear) vs
    /// out-of-focus regions (soft translucent tint). Editor-only, never saved.
    static func applyFocusOverlay(_ image: CIImage, blurMap: CIImage, opacity: Double = 0.42) -> CIImage {
        let e = image.extent
        let alpha = CGFloat(min(max(opacity, 0), 1))
        let scaled = blurMap.cropped(to: e).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: alpha, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: alpha, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: alpha, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
        let tint = CIImage(color: CIColor(red: 0.96, green: 0.62, blue: 0.16)).cropped(to: e)
        return tint.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image,
            kCIInputMaskImageKey: scaled,
        ]).cropped(to: e)
    }
}

#if !APP_EXTENSION
/// Tactile camera-style autofocus reticle drawn on the editor canvas when `Texture → Focus`
/// is active and the user taps to pull focus onto a subject or depth plane.
struct FocusReticleOverlay: View {
    let focusPoint: MaskPoint?
    let recipe: EditRecipe
    let baseAspect: Double
    let framedAspect: Double
    let zoom: ZoomState
    let sourceLabel: String
    let isML: Bool
    let isLoadingAssets: Bool
    let showHistogram: Bool
    let pulseTick: Int
    var onTapEngine: () -> Void

    @State private var pulseScale: CGFloat = 1.0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let pt = focusPoint {
                    let framed = MaskCoordinates.baseToFramed(pt, recipe: recipe, baseAspect: baseAspect)
                    let viewPt = MaskCoordinates.framedToView(framed, viewSize: geo.size,
                                                              framedAspect: framedAspect, zoom: zoom)
                    reticle
                        .position(viewPt)
                        .allowsHitTesting(false)
                }

                // Subtle top-right engine chip (matches Mask's chip language).
                VStack {
                    HStack {
                        Spacer()
                        Button(action: onTapEngine) {
                            HStack(spacing: 5) {
                                if isLoadingAssets {
                                    ProgressView().controlSize(.mini).tint(.tan)
                                } else {
                                    Image(systemName: "camera.aperture")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(isML ? Color.tan : .white.opacity(0.75))
                                }
                                Text(isLoadingAssets ? "Finding depth…" : sourceLabel)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .background(.black.opacity(0.68), in: Capsule())
                            .overlay(Capsule().stroke(isML ? Color.tan.opacity(0.42) : Color.white.opacity(0.16), lineWidth: 0.75))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("editor.focus.engineChip")
                        .padding(.top, showHistogram ? 64 : 4)
                        .padding(.trailing, 12)
                    }
                    Spacer()
                }
            }
        }
        .onChange(of: pulseTick) { _, _ in
            pulseScale = 1.28
            withAnimation(.spring(response: 0.28, dampingFraction: 0.62)) {
                pulseScale = 1.0
            }
        }
    }

    private var reticle: some View {
        ZStack {
            Circle()
                .stroke(Color.black.opacity(0.45), lineWidth: 3)
                .frame(width: 56, height: 56)
            Circle()
                .stroke(Color.tan, lineWidth: 1.5)
                .frame(width: 56, height: 56)
            Circle()
                .fill(Color.tan)
                .frame(width: 5, height: 5)
        }
        .scaleEffect(pulseScale)
        .shadow(color: .black.opacity(0.4), radius: 2)
    }
}
#endif
