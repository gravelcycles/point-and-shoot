import CoreImage
import CoreVideo
import Foundation
import Vision

/// The People and Foreground masks in Core Image: finding the people with Vision, caching the
/// masks per shot, and applying the two sliders in the edit (the math is in PeopleMask.swift).
extension PeopleMask {
    /// The two masks as Core Image masks: grey, opaque, unmanaged (no colour matching: the
    /// values are weights, not colours), in the develop's upright frame.
    struct Images {
        /// The refined person matte (Foreground's people).
        let person: CIImage
        /// The matte with its light falloff around it (what People lifts).
        let people: CIImage
        let faces: CIImage
    }

    static func images(_ map: Map) -> Images {
        Images(person: grey(map.person, width: map.width, height: map.height),
               people: grey(map.people, width: map.width, height: map.height),
               faces: grey(map.faces, width: map.width, height: map.height))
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
               faces: framed(images.faces, base: base, recipe: r, applyCrop: applyCrop))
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
    /// the sky mask in `image`'s frame (needed only for Foreground).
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
        if r.foregroundExposureValue != 0, let sky {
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

    // MARK: Finding the people

    /// The masks of an upright image (the develop's frame), or nil where Vision's person
    /// segmentation fails. No people found is a map of zeros, not nil.
    static func build(from image: CIImage, log name: String = "") -> Map? {
        let e = image.extent
        guard e.width > 1, e.height > 1, !e.isInfinite else { return nil }
        let size = mapSize(width: Double(e.width), height: Double(e.height))
        let s = min(1, CGFloat(visionLongSide) / max(e.width, e.height))
        let small = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
        let rect = CGRect(x: 0, y: 0, width: (e.width * s).rounded(), height: (e.height * s).rounded())
        guard let cg = EditPipeline.context.createCGImage(small, from: rect, format: .RGBA8,
                                                          colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        else { return nil }
        let handler = VNImageRequestHandler(cgImage: cg, orientation: .up)

        let segmentation = VNGeneratePersonSegmentationRequest()
        segmentation.qualityLevel = .accurate
        segmentation.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let buffer: CVPixelBuffer
        do {
            try handler.perform([segmentation])
            guard let b = segmentation.results?.first?.pixelBuffer else {
                Diag.error(.editor, "people mask \(name): person segmentation returned nothing")
                return nil
            }
            buffer = b
        } catch {
            Diag.error(.editor, "people mask \(name): person segmentation failed", error)
            return nil
        }
        guard let matte = render(matte: buffer, width: size.width, height: size.height) else { return nil }
        // The guided filter's guide: the photo's display luminance at the map's size.
        let guide = luminance(of: image, width: size.width, height: size.height)

        var faces: [Face] = []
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
        return compose(person: matte, guide: guide, faces: faces, width: size.width, height: size.height)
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

    /// Vision's matte (one 8-bit channel, the whole image stretched over its own size)
    /// resampled to the map's size, 0…1, row-major from the top row.
    private static func render(matte buffer: CVPixelBuffer, width: Int, height: Int) -> [Float]? {
        let m = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        let me = m.extent
        guard me.width > 0, me.height > 0 else { return nil }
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
        for i in out.indices { out[i] = px[4 * i] }
        return out
    }

    /// What Vision looks at for a shot: the RAW at the camera's own develop (where it decodes;
    /// the frame the edit develops in), else the processed original or the camera's preview,
    /// upright, as `ShotRenderer.source` opens them.
    static func visionSource(_ shot: Shot, in dir: URL) -> CIImage? {
        if let raw = ShotRenderer.rawFilter(shot, in: dir) {
            let native = raw.nativeSize
            raw.scaleFactor = Float(min(1, CGFloat(visionLongSide) / max(native.width, native.height)))
            if let image = raw.outputImage, image.extent.width > 1 { return image }
        }
        let file = shot.isRAW ? "capture.jpg" : shot.original
        return CIImage(contentsOf: dir.appendingPathComponent(file), options: [.applyOrientationProperty: true])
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
        let original = dir.appendingPathComponent(shot.original)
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
        guard let source = visionSource(shot, in: dir), let map = build(from: source, log: name) else {
            // Not again this run (the failure is logged); a later launch tries once more.
            memory.setObject(Entry(nil), forKey: key)
            return nil
        }
        Diag.log(.bake, String(format: "people mask %@: built in %ld ms (%ld×%ld), %ld face%@, person %.1f%% of the frame",
                               name, Int(Date().timeIntervalSince(start) * 1000), map.width, map.height,
                               map.faceCount, map.faceCount == 1 ? "" : "s", map.coverage * 100))
        do {
            try encode(map, stamp: stamp).write(to: file, options: .atomic)
        } catch {
            Diag.error(.bake, "couldn't save the people mask of \(name)", error)
        }
        let found = images(map)
        memory.setObject(Entry(found), forKey: key)
        return found
    }
}
