import CoreImage
import Foundation

/// Apple Tone's gain map in Core Image: building it from a RAW, caching it per shot, and
/// applying it to a develop (the math is in AppleToneMap.swift).
extension AppleToneMap.Map {
    /// The linear gain 2^stops in every channel, alpha 1, unmanaged (no colour matching:
    /// the values are gains, not colours).
    func gainImage() -> CIImage {
        var px = [Float](repeating: 1, count: width * height * 4)
        for i in stops.indices {
            let g = exp2(stops[i])
            px[4 * i] = g; px[4 * i + 1] = g; px[4 * i + 2] = g
        }
        let data = px.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: width * 16,
                       size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: nil)
            .samplingLinear()
    }
}

extension AppleToneMap {
    // MARK: Applying

    /// `base` × 2^(map × strength), the map stretched over `base`'s whole extent (both are
    /// the same unrotated frame). `strength` 0…1; 0 returns `base` itself.
    static func apply(_ gain: CIImage, to base: CIImage, strength: Double) -> CIImage {
        guard strength > 0 else { return base }
        let e = base.extent, g = gain.extent
        guard g.width > 0, g.height > 0, e.width > 0, e.height > 0, !e.isInfinite else { return base }
        let t = CGAffineTransform(translationX: -g.minX, y: -g.minY)
            .concatenating(CGAffineTransform(scaleX: e.width / g.width, y: e.height / g.height))
            .concatenating(CGAffineTransform(translationX: e.minX, y: e.minY))
        var up = gain.clampedToExtent().transformed(by: t)
        // 2^(m·s) = (2^m)^s.
        if abs(strength - 1) > 1e-9 {
            up = up.applyingFilter("CIGammaAdjust", parameters: ["inputPower": strength])
        }
        return base.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: up.cropped(to: e)])
            .cropped(to: e)
    }

    // MARK: Building from a RAW

    /// The map of a freshly opened RAW filter (it's reconfigured), or nil where the RAW has
    /// no local tone mapping to borrow.
    static func build(_ raw: CIRAWFilter) -> Map? {
        guard raw.isLocalToneMapSupported else { return nil }
        let amount = raw.localToneMapAmount
        guard amount > 0.001 else { return nil }
        let native = raw.nativeSize
        guard native.width > 1, native.height > 1 else { return nil }
        raw.scaleFactor = Float(min(1, longSide / max(native.width, native.height)))
        raw.extendedDynamicRangeAmount = 0
        if raw.isSharpnessSupported { raw.sharpnessAmount = 0 }
        if raw.isDetailSupported { raw.detailAmount = 0 }
        raw.localToneMapAmount = amount
        guard let on = render(raw.outputImage) else { return nil }
        raw.localToneMapAmount = 0
        guard let off = render(raw.outputImage), off.width == on.width, off.height == on.height else { return nil }
        return compute(withLTM: luminance(rgba: on.pixels), without: luminance(rgba: off.pixels),
                       width: on.width, height: on.height)
    }

    private static func render(_ image: CIImage?) -> (pixels: [Float], width: Int, height: Int)? {
        guard let image else { return nil }
        let e = image.extent.integral
        let w = Int(e.width), h = Int(e.height)
        guard w > 1, h > 1, w * h < 4_000_000 else { return nil }
        var px = [Float](repeating: 0, count: w * h * 4)
        EditPipeline.context.render(image, toBitmap: &px, rowBytes: w * 16, bounds: e, format: .RGBAf,
                                    colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        return (px, w, h)
    }

    // MARK: Cache

    private final class Entry {
        let image: CIImage?
        init(_ image: CIImage?) { self.image = image }
    }
    private static let memory: NSCache<NSString, Entry> = {
        let c = NSCache<NSString, Entry>()
        c.countLimit = 4
        return c
    }()

    #if !APP_EXTENSION
    /// The gain image for a shot (nil: no RAW, or nothing to borrow), from memory, the shot's
    /// folder, or built now. Blocking: call it off the main thread.
    static func gain(for shot: Shot, in dir: URL) -> CIImage? {
        guard shot.isRAW else { return nil }
        let original = ShotRenderer.originalURL(for: shot, in: dir)
        let stamp = fileStamp(original)
        let key = "\(shot.id.uuidString)|\(stamp.size)|\(stamp.date)" as NSString
        if let hit = memory.object(forKey: key) { return hit.image }
        let file = dir.appendingPathComponent(fileName)
        if let data = try? Data(contentsOf: file), let map = decode(data, stamp: stamp) {
            let image = map.gainImage()
            memory.setObject(Entry(image), forKey: key)
            return image
        }
        let start = Date()
        guard let raw = ShotRenderer.rawFilter(shot, in: dir) else { return nil }   // not decodable (simulator)
        guard let map = build(raw) else {
            Diag.log(.bake, "Apple Tone map \(shot.id.uuidString.prefix(8)): this RAW has no local tone mapping to borrow")
            memory.setObject(Entry(nil), forKey: key)
            return nil
        }
        Diag.log(.bake, String(format: "Apple Tone map %@: built in %ld ms (%ld×%ld), p5 %+.2f, median 0, p95 %+.2f stops",
                               String(shot.id.uuidString.prefix(8)), Int(Date().timeIntervalSince(start) * 1000),
                               map.width, map.height, map.percentile(0.05), map.percentile(0.95)))
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try encode(map, stamp: stamp).write(to: file, options: .atomic)
        } catch {
            Diag.error(.bake, "couldn't save the Apple Tone map of \(shot.id.uuidString.prefix(8))", error)
        }
        let image = map.gainImage()
        memory.setObject(Entry(image), forKey: key)
        return image
    }
    #endif
}
