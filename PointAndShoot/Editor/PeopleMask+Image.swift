import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Vision

/// The People and Foreground masks in Core Image: reading Apple's mattes from a ProRAW or
/// finding the people with Vision, caching the masks per shot, and applying the two sliders in
/// the edit (the math is in PeopleMask.swift).
extension PeopleMask {
    /// The two masks as Core Image masks: grey, opaque, unmanaged (no colour matching: the
    /// values are weights, not colours), in the develop's upright frame.
    struct Images {
        /// The refined person matte (Foreground's people).
        let person: CIImage
        /// The matte with its light falloff around it (what People lifts).
        let people: CIImage
        let faces: CIImage
        /// Apple's sky matte, when the photo had one (Foreground's "not sky").
        var sky: CIImage? = nil
    }

    static func images(_ map: Map) -> Images {
        Images(person: grey(map.person, width: map.width, height: map.height),
               people: grey(map.people, width: map.width, height: map.height),
               faces: grey(map.faces, width: map.width, height: map.height),
               sky: map.sky.map { grey($0, width: map.width, height: map.height) })
    }

    private static func grey(_ values: [Float], width: Int, height: Int) -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for i in values.indices {
            px[4 * i] = values[i]; px[4 * i + 1] = values[i]; px[4 * i + 2] = values[i]
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16,
                       size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil)
            .samplingLinear()
    }

    // MARK: Following the photo's geometry

    /// One mask stretched over the develop (`base`, the frame it was measured in), then
    /// turned, flipped, straightened and cropped exactly as `EditPipeline.apply` does the photo.
    static func framed(_ mask: CIImage, base: CGRect, recipe r: EditRecipe, applyCrop: Bool) -> CIImage {
        let g = mask.extent
        guard g.width > 0, g.height > 0, base.width > 0, base.height > 0, !base.isInfinite else { return mask }
        let t = CGAffineTransform(translationX: -g.minX, y: -g.minY)
            .concatenating(CGAffineTransform(scaleX: base.width / g.width, y: base.height / g.height))
            .concatenating(CGAffineTransform(translationX: base.minX, y: base.minY))
        var m = EditPipeline.orient(mask.clampedToExtent().transformed(by: t).cropped(to: base), recipe: r)
        if applyCrop && r.crop != CGRect(x: 0, y: 0, width: 1, height: 1) {
            m = EditPipeline.crop(m, to: r.crop)
        }
        return m
    }

    static func framed(_ images: Images, base: CGRect, recipe r: EditRecipe, applyCrop: Bool) -> Images {
        Images(person: framed(images.person, base: base, recipe: r, applyCrop: applyCrop),
               people: framed(images.people, base: base, recipe: r, applyCrop: applyCrop),
               faces: framed(images.faces, base: base, recipe: r, applyCrop: applyCrop),
               sky: images.sky.map { framed($0, base: base, recipe: r, applyCrop: applyCrop) })
    }

    // MARK: Applying

    /// Foreground's mask: 1 − the sky, max'd with the person matte (where there is one),
    /// softened a little so the crease between the two never shows.
    static func foregroundMask(sky: CIImage, person: CIImage?, unit: CGFloat) -> CIImage {
        let e = sky.extent
        var m = sky.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: -1, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: -1, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: -1, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 1),
        ])
        if let person {
            m = person.cropped(to: e).applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: m])
        }
        return m.clampedToExtent().applyingGaussianBlur(sigma: Double(max(1, 3 * unit))).cropped(to: e)
    }

    /// People and Foreground on `image` (scene light under a film look, before the film; the
    /// develop before the tone controls on Original). `people`: the masks already framed like
    /// `image` (nil until they're built: People waits, Foreground uses the sky alone). `sky`:
    /// our sky mask in `image`'s frame, for Foreground when the photo has no sky matte of its
    /// own (`people.sky`, Apple's, wins).
    static func apply(_ image: CIImage, recipe r: EditRecipe, people: Images?, sky: CIImage?, unit: CGFloat) -> CIImage {
        var out = image
        let e = image.extent
        let original = r.film == nil
        let stops = r.peopleExposureValue / 50
        if stops != 0, let people {
            // The whole person (fading out around them), then a little more on the faces.
            out = lift(out, mask: people.people.cropped(to: e), stops: stops, original: original)
            out = lift(out, mask: people.faces.cropped(to: e), stops: faceExtra * stops, original: original)
        }
        if r.foregroundExposureValue != 0, let sky = people?.sky?.cropped(to: e) ?? sky {
            out = lift(out, mask: foregroundMask(sky: sky, person: people?.person, unit: unit),
                       stops: r.foregroundExposureValue / 50, original: original)
        }
        return out
    }

    /// `stops` more (or less) light inside `mask`, shaped by brightness (`liftWeight`: the
    /// darkest parts stay deep; on Original a lift fades out toward white), with
    /// `liftSaturation` more colour on a lift, all in linear light (the colour about luminance,
    /// so it doesn't change brightness).
    static func lift(_ image: CIImage, mask: CIImage, stops: Double, original: Bool) -> CIImage {
        guard stops != 0 else { return image }
        var adjusted = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
        let s = liftSaturation(stops: stops)
        if s > 0 { adjusted = saturate(adjusted, by: s) }
        let shaped = weight(image, holdHighlights: original && stops > 0)
            .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: mask])
        return adjusted.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: shaped,
        ]).cropped(to: image.extent)
    }

    /// `liftWeight` of every pixel of `image`, as a grey opaque mask: luminance, clamped,
    /// ^`taperPower`, then a smoothstep ramp (or two) between the bounds.
    static func weight(_ image: CIImage, holdHighlights: Bool) -> CIImage {
        let y = CIVector(x: CGFloat(luma.r), y: CGFloat(luma.g), z: CGFloat(luma.b), w: 0)
        let shaped = image
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": y, "inputGVector": y, "inputBVector": y,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputMaxComponents": CIVector(x: 1e4, y: 1e4, z: 1e4, w: 1),
            ])
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": taperPower])
        let (t0, t1) = taperBounds
        let shadows = ramp(shaped, from: t0, to: t1)
        guard holdHighlights else { return shadows.cropped(to: image.extent) }
        let (h0, h1) = holdBounds
        // Reversed ends: 1 below h0, 0 above h1 (the smoothstep is symmetric).
        let highlights = ramp(shaped, from: h1, to: h0)
        return highlights.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: shadows])
            .cropped(to: image.extent)
    }

    /// smoothstep(a, b, x) of a grey opaque image: (x − a)/(b − a), clamped to 0…1, then
    /// 3u² − 2u³ exactly (CIColorPolynomial: plain arithmetic on the working values; CIToneCurve
    /// measured as working in sRGB-encoded values on CI's simulator, ~0.15 off the reference).
    private static func ramp(_ image: CIImage, from a: Double, to b: Double) -> CIImage {
        let k = CGFloat(1 / (b - a)), c = CGFloat(-a / (b - a))
        let cubic = CIVector(x: 0, y: 0, z: 3, w: -2)
        return image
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
    }

    /// `saturationMatrix` on linear light, never below 0 (a negative channel would mean
    /// nothing to the film). The images here are opaque, so CIColorMatrix's un-premultiply
    /// is harmless.
    static func saturate(_ image: CIImage, by amount: Double) -> CIImage {
        let m = saturationMatrix(amount)
        func row(_ i: Int) -> CIVector { CIVector(x: CGFloat(m[i][0]), y: CGFloat(m[i][1]), z: CGFloat(m[i][2]), w: 0) }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": row(0), "inputGVector": row(1), "inputBVector": row(2),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        ]).applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1e6, y: 1e6, z: 1e6, w: 1),
        ])
    }

    // MARK: Apple's mattes

    /// The mattes an iPhone ProRAW carries (DNG 1.6 semantic masks, SubIFDs of IFD0, half the
    /// photo's size, 8-bit JPEG): their SemanticNames, and Core Image's option for reading them.
    enum AppleMatte: String, CaseIterable {
        case person = "urn:com:apple:photo:2018:aux:portraiteffectsmatte"
        case hair = "urn:com:apple:photo:2019:aux:semantichairmatte"
        case skin = "urn:com:apple:photo:2019:aux:semanticskinmatte"
        case sky = "urn:com:apple:photo:2020:aux:semanticskymatte"

        var option: CIImageOption {
            switch self {
            case .person: .auxiliaryPortraitEffectsMatte
            case .hair: .auxiliarySemanticSegmentationHairMatte
            case .skin: .auxiliarySemanticSegmentationSkinMatte
            case .sky: .auxiliarySemanticSegmentationSkyMatte
            }
        }
        var label: String {
            switch self {
            case .person: "portrait matte"
            case .hair: "hair matte"
            case .skin: "skin matte"
            case .sky: "sky matte"
            }
        }
    }

    /// One of Apple's mattes in a DNG, upright (the DNG's Orientation applied, as CIRAWFilter
    /// applies it to the develop), unmanaged, or nil when the file has none. ImageIO first
    /// (`source` "ImageIO"), else the SubIFD found by SemanticName with its JPEG strips or tiles
    /// decoded ("DNG SubIFD").
    static func appleMatte(_ kind: AppleMatte, in dng: Data) -> (image: CIImage, source: String)? {
        let orientation = DNGReader.orientation(in: dng).flatMap { CGImagePropertyOrientation(rawValue: UInt32($0)) } ?? .up
        if let m = CIImage(data: dng, options: [kind.option: true, .colorSpace: NSNull()]),
           m.extent.width > 1, m.extent.height > 1, !m.extent.isInfinite {
            return (upright(m, orientation), "ImageIO")
        }
        guard let stored = DNGReader.semanticImage(named: kind.rawValue, in: dng), let m = decode(stored) else { return nil }
        return (upright(m, orientation), "DNG SubIFD")
    }

    /// Fast header check: returns true if `data` (HEIC/JPEG/DNG) carries an embedded Apple
    /// disparity or depth auxiliary map without decoding the main image.
    static func hasEmbeddedDepth(in data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeDisparity) != nil {
            return true
        }
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeDepth) != nil {
            return true
        }
        return false
    }

    /// Reads an embedded Apple disparity or depth map from an iPhone Portrait / Next-Gen
    /// Portrait HEIC, LiDAR depth capture, or ProRAW DNG, oriented upright.
    ///
    /// Prefers ImageIO + `AVDepthData` converted to `kCVPixelFormatType_DisparityFloat32`
    /// (`1/distance`, near = larger, physically linear in optical Circle of Confusion) with
    /// occlusion-hole inpainting, then falls back to Core Image's `.auxiliaryDisparity` /
    /// `.auxiliaryDepth` options.
    ///
    /// `isDisparity == true` means larger values are closer (`1 = near`);
    /// `isDisparity == false` means distance depth (smaller values are closer, inverted on normalize).
    static func embeddedDepth(in data: Data) -> (image: CIImage, isDisparity: Bool, source: String)? {
        let orientation: CGImagePropertyOrientation = {
            if let raw = DNGReader.orientation(in: data), let o = CGImagePropertyOrientation(rawValue: UInt32(raw)) {
                return o
            }
            if let src = CGImageSourceCreateWithData(data as CFData, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let raw = props[kCGImagePropertyOrientation] as? UInt32,
               let o = CGImagePropertyOrientation(rawValue: raw) {
                return o
            }
            return .up
        }()

        // 1. Native AVDepthData path: preserves exact 32-bit calibrated float disparity and
        // fills stereo/LiDAR occlusion holes before orientation and normalization.
        if let src = CGImageSourceCreateWithData(data as CFData, nil) {
            let candidates: [(CFString, String)] = [
                (kCGImageAuxiliaryDataTypeDisparity, "iPhone Disparity"),
                (kCGImageAuxiliaryDataTypeDepth, "iPhone Depth"),
            ]
            for (auxType, label) in candidates {
                if let auxDict = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, auxType) as? [AnyHashable: Any],
                   let avDepth = try? AVDepthData(fromDictionaryRepresentation: auxDict) {
                    let disparity = avDepth.depthDataType == kCVPixelFormatType_DisparityFloat32
                        ? avDepth
                        : avDepth.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
                    if let ci = floatDisparityImage(from: disparity.depthDataMap) {
                        return (upright(ci, orientation), true, label)
                    }
                }
            }
        }

        // 2. Fallback: Core Image auxiliary disparity / depth decoding.
        if let m = CIImage(data: data, options: [.auxiliaryDisparity: true, .colorSpace: NSNull()]),
           m.extent.width > 1, m.extent.height > 1, !m.extent.isInfinite {
            return (upright(m, orientation), true, "iPhone Disparity")
        }
        if let m = CIImage(data: data, options: [.auxiliaryDepth: true, .colorSpace: NSNull()]),
           m.extent.width > 1, m.extent.height > 1, !m.extent.isInfinite {
            return (upright(m, orientation), false, "iPhone Depth")
        }
        return nil
    }

    /// Reads a `kCVPixelFormatType_DisparityFloat32` `CVPixelBuffer`, fills NaN/Inf/≤0
    /// occlusion holes from valid neighbors, and returns an unmanaged `.RGBAf` `CIImage`.
    private static func floatDisparityImage(from pb: CVPixelBuffer) -> CIImage? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard w > 1, h > 1 else { return nil }
        let fmt = CVPixelBufferGetPixelFormatType(pb)

        var raw = [Float](repeating: .nan, count: w * h)
        switch fmt {
        case kCVPixelFormatType_DisparityFloat32, kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_OneComponent32Float:
            for y in 0..<h {
                let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
                let dst = y * w
                for x in 0..<w { raw[dst + x] = row[x] }
            }
        case kCVPixelFormatType_DisparityFloat16, kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_OneComponent16Half:
            for y in 0..<h {
                let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float16.self)
                let dst = y * w
                for x in 0..<w { raw[dst + x] = Float(row[x]) }
            }
        default:
            return nil
        }

        let filled = fillDepthHoles(raw, width: w, height: h)
        var rgba = [Float](repeating: 1, count: w * h * 4)
        for i in filled.indices {
            let v = filled[i]
            rgba[4 * i] = v; rgba[4 * i + 1] = v; rgba[4 * i + 2] = v
        }
        let data = rgba.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: w * 16,
                       size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: nil)
            .samplingLinear()
    }

    /// Fills non-finite or non-positive (`<= 0`) occlusion holes in an iPhone disparity/depth
    /// map by propagating nearest valid neighbors horizontally and vertically.
    static func fillDepthHoles(_ raw: [Float], width w: Int, height h: Int) -> [Float] {
        guard w > 0, h > 0, raw.count == w * h else { return raw }
        var out = raw
        var hasHole = false
        var validSum: Double = 0
        var validCount = 0
        for i in out.indices {
            let v = out[i]
            if v.isFinite && v > 0 {
                validSum += Double(v)
                validCount += 1
            } else {
                out[i] = .nan
                hasHole = true
            }
        }
        guard hasHole else { return out }
        let fallback = validCount > 0 ? Float(validSum / Double(validCount)) : 0.0

        // Forward + backward horizontal propagation.
        for y in 0..<h {
            let row = y * w
            var last: Float = .nan
            for x in 0..<w {
                let v = out[row + x]
                if v.isFinite { last = v } else if last.isFinite { out[row + x] = last }
            }
            last = .nan
            for x in stride(from: w - 1, through: 0, by: -1) {
                let v = out[row + x]
                if v.isFinite { last = v } else if last.isFinite { out[row + x] = last }
            }
        }
        // Forward + backward vertical propagation for any all-hole rows.
        for x in 0..<w {
            var last: Float = .nan
            for y in 0..<h {
                let v = out[y * w + x]
                if v.isFinite { last = v } else if last.isFinite { out[y * w + x] = last }
            }
            last = .nan
            for y in stride(from: h - 1, through: 0, by: -1) {
                let v = out[y * w + x]
                if v.isFinite { last = v } else if last.isFinite { out[y * w + x] = last }
            }
        }
        for i in out.indices where !out[i].isFinite {
            out[i] = fallback
        }
        return out
    }

    private static func upright(_ m: CIImage, _ orientation: CGImagePropertyOrientation) -> CIImage {
        let o = m.oriented(orientation)
        return o.transformed(by: CGAffineTransform(translationX: -o.extent.minX, y: -o.extent.minY))
    }

    /// A stored semantic image's strips (or tiles) decoded and put together, y up like Core
    /// Image (strip 0 is the top), cropped to its size. nil when a piece won't decode.
    static func decode(_ stored: DNGReader.SemanticImage) -> CIImage? {
        let w = CGFloat(stored.width), h = CGFloat(stored.height)
        var canvas = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        let across = stored.tileWidth.map { max(1, (stored.width + $0 - 1) / $0) } ?? 1
        for (k, data) in stored.pieces.enumerated() {
            guard let piece = CIImage(data: data, options: [.colorSpace: NSNull()]), piece.extent.height > 0 else { return nil }
            let pe = piece.extent
            let x: CGFloat, top: CGFloat
            if let tw = stored.tileWidth, let th = stored.tileHeight {
                x = CGFloat((k % across) * tw)
                top = CGFloat((k / across) * th)
            } else {
                x = 0
                top = CGFloat(k * stored.rowsPerStrip)
            }
            let placed = piece.transformed(by: CGAffineTransform(translationX: x - pe.minX, y: h - top - pe.height - pe.minY))
            canvas = placed.composited(over: canvas)
        }
        return canvas.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    // MARK: Finding the people

    /// The masks of an upright image (the develop's frame), from Apple's mattes where `mattes`
    /// has them, else Vision (people, face boxes) and our sky mask in the pipeline. nil where
    /// there's no person matte at all (Vision's segmentation failed). No people found is a map
    /// of zeros. `sources` says where each mask came from, for the log.
    static func build(from image: CIImage, mattes: [AppleMatte: CIImage] = [:], log name: String = "")
        -> (map: Map, sources: String)? {
        let e = image.extent
        guard e.width > 1, e.height > 1, !e.isInfinite else { return nil }
        let size = mapSize(width: Double(e.width), height: Double(e.height))
        func sampled(_ kind: AppleMatte) -> [Float]? {
            mattes[kind].flatMap { render(grey: $0, width: size.width, height: size.height) }
        }
        let applePerson = sampled(.person), skin = sampled(.skin), sky = sampled(.sky)
        var faces: [Face] = []
        var handler: VNImageRequestHandler?
        if applePerson == nil || skin == nil {
            let s = min(1, CGFloat(visionLongSide) / max(e.width, e.height))
            let small = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                .transformed(by: CGAffineTransform(scaleX: s, y: s))
            let rect = CGRect(x: 0, y: 0, width: (e.width * s).rounded(), height: (e.height * s).rounded())
            if let cg = EditPipeline.context.createCGImage(small, from: rect, format: .RGBA8,
                                                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) {
                handler = VNImageRequestHandler(cgImage: cg, orientation: .up)
            }
        }

        var matte = applePerson
        if matte == nil, let handler {
            let segmentation = VNGeneratePersonSegmentationRequest()
            segmentation.qualityLevel = .accurate
            segmentation.outputPixelFormat = kCVPixelFormatType_OneComponent8
            do {
                try handler.perform([segmentation])
                if let b = segmentation.results?.first?.pixelBuffer {
                    matte = render(grey: CIImage(cvPixelBuffer: b, options: [.colorSpace: NSNull()]),
                                   width: size.width, height: size.height)
                } else {
                    Diag.error(.editor, "people mask \(name): person segmentation returned nothing")
                }
            } catch {
                Diag.error(.editor, "people mask \(name): person segmentation failed", error)
            }
        }
        guard let matte else { return nil }

        if skin == nil, let handler {
            let faceRequest = VNDetectFaceRectanglesRequest()
            do {
                try handler.perform([faceRequest])
                faces = (faceRequest.results ?? []).map { (o: VNFaceObservation) -> Face in
                    let b = o.boundingBox
                    return Face(x: Double(b.minX), y: Double(b.minY), width: Double(b.width), height: Double(b.height))
                }
            } catch {
                // The people still get their lift; only the faces' extra is lost.
                Diag.error(.editor, "people mask \(name): face detection failed", error)
            }
        }
        // The guided filter's guide: the photo's display luminance at the map's size.
        let guide = luminance(of: image, width: size.width, height: size.height)
        let map = compose(person: matte, guide: guide, faces: faces, skin: skin, sky: sky,
                          width: size.width, height: size.height)
        let sources = [
            "people from " + (applePerson != nil ? "Apple's portrait matte" : "Vision"),
            "faces from " + (skin != nil ? "Apple's skin matte" : "Vision (\(faces.count) found)"),
            "sky from " + (sky != nil ? "Apple's sky matte" : "the colour-based sky mask"),
        ].joined(separator: ", ")
        return (map, sources)
    }

    /// The image's luminance (sRGB-encoded, 0…1) at `width` × `height`, row-major from the top.
    private static func luminance(of image: CIImage, width: Int, height: Int) -> [Float]? {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return nil }
        let t = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: CGFloat(width) / e.width, y: CGFloat(height) / e.height))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var px = [Float](repeating: 0, count: width * height * 4)
        EditPipeline.context.render(image.clampedToExtent().transformed(by: t).cropped(to: bounds), toBitmap: &px,
                                    rowBytes: width * 16, bounds: bounds, format: .RGBAf,
                                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var y = [Float](repeating: 0, count: width * height)
        for i in y.indices {
            let v: Float = 0.2126 * px[4 * i] + 0.7152 * px[4 * i + 1] + 0.0722 * px[4 * i + 2]
            y[i] = min(max(v, 0), 1)
        }
        return y
    }

    /// A one-channel matte (Vision's, or one of Apple's: the whole image stretched over its own
    /// size; the value in red) resampled to the map's size, 0…1, row-major from the top row.
    private static func render(grey m: CIImage, width: Int, height: Int) -> [Float]? {
        let me = m.extent
        guard me.width > 0, me.height > 0, !me.isInfinite else { return nil }
        let grey = m.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
        ])
        let sx = CGFloat(width) / me.width, sy = CGFloat(height) / me.height
        let scaled = grey.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -me.minX, y: -me.minY).concatenating(CGAffineTransform(scaleX: sx, y: sy)))
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var px = [Float](repeating: 0, count: width * height * 4)
        EditPipeline.context.render(scaled.cropped(to: bounds), toBitmap: &px, rowBytes: width * 16, bounds: bounds,
                                    format: .RGBAf, colorSpace: nil)
        var out = [Float](repeating: 0, count: width * height)
        for i in out.indices { out[i] = min(max(px[4 * i], 0), 1) }
        return out
    }

    #if !APP_EXTENSION
    /// What Vision looks at for a shot: the RAW at the camera's own develop (where it decodes;
    /// the frame the edit develops in), else the processed original or the camera's preview,
    /// upright, as `ShotRenderer.source` opens them.
    static func visionSource(_ shot: Shot, in dir: URL) -> CIImage? {
        if let raw = ShotRenderer.rawFilter(shot, in: dir) {
            let native = raw.nativeSize
            raw.scaleFactor = Float(min(1, CGFloat(visionLongSide) / max(native.width, native.height)))
            if let image = raw.outputImage, image.extent.width > 1 { return image }
        }
        let url = shot.isRAW ? dir.appendingPathComponent("capture.jpg") : ShotRenderer.originalURL(for: shot, in: dir)
        return CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
    }

    // MARK: Cache

    private final class Entry {
        let images: Images?
        init(_ images: Images?) { self.images = images }
    }
    private static let memory: NSCache<NSString, Entry> = {
        let c = NSCache<NSString, Entry>()
        c.countLimit = 4
        return c
    }()

    /// A shot's masks (nil: Vision couldn't run), from memory, the shot's folder, or built now
    /// (a few hundred ms). Blocking: call it off the main thread.
    static func masks(for shot: Shot, in dir: URL) -> Images? {
        let original = ShotRenderer.originalURL(for: shot, in: dir)
        let stamp = AppleToneMap.fileStamp(original)
        let key = "\(shot.id.uuidString)|\(stamp.size)|\(stamp.date)" as NSString
        if let hit = memory.object(forKey: key) { return hit.images }
        let file = dir.appendingPathComponent(fileName)
        if let data = try? Data(contentsOf: file), let map = decode(data, stamp: stamp) {
            let found = images(map)
            memory.setObject(Entry(found), forKey: key)
            return found
        }
        let name = String(shot.id.uuidString.prefix(8))
        let start = Date()
        // A ProRAW's own mattes, where it has them.
        var mattes: [AppleMatte: CIImage] = [:]
        var read: [String] = []
        if shot.isRAW, let dng = ShotRenderer.originalData(shot, in: dir) {
            for kind in AppleMatte.allCases {
                if let found = appleMatte(kind, in: dng) {
                    mattes[kind] = found.image
                    read.append(String(format: "%@ %.0f×%.0f via %@", kind.label, found.image.extent.width,
                                       found.image.extent.height, found.source))
                }
            }
        }
        guard let source = visionSource(shot, in: dir), let built = build(from: source, mattes: mattes, log: name) else {
            // Not again this run (the failure is logged); a later launch tries once more.
            memory.setObject(Entry(nil), forKey: key)
            return nil
        }
        let map = built.map
        Diag.log(.bake, String(format: "people mask %@: built in %ld ms (%ld×%ld), %@, person %.1f%% of the frame%@",
                               name, Int(Date().timeIntervalSince(start) * 1000), map.width, map.height,
                               built.sources, map.coverage * 100,
                               read.isEmpty ? " (no Apple mattes in the file)" : " (read " + read.joined(separator: ", ") + ")"))
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try encode(map, stamp: stamp).write(to: file, options: .atomic)
        } catch {
            Diag.error(.bake, "couldn't save the people mask of \(name)", error)
        }
        let found = images(map)
        memory.setObject(Entry(found), forKey: key)
        return found
    }
    #endif
}
