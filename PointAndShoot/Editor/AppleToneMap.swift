import Foundation

/// Apple Tone under a film look: Apple's local tone mapping, borrowed as a gain map and
/// applied to the plain scene-light develop at a chosen strength (`EditRecipe.appleToneStrength`).
///
/// Why a gain map. The first Apple Tone (a switch, `EditRecipe.printsAppleRender`) printed
/// Apple's whole rendering of the RAW, un-rendered by engine 2's measured *average* curve.
/// That inverse was measured at Apple's default tone settings, so the RAW tab's sliders that
/// tuned it changed contrast, saturation and brightness as well as the local adaptation, and
/// its 0 wasn't "off" (the owner: "the RAW apple tone slider seems to be doing a lot more than
/// scaling between turning apple tone on or off"). Here only the local part is taken:
/// 1. Two small develops of the RAW (`longSide`), identical except `localToneMapAmount`: the
///    camera's own amount and 0 (the rest at the camera's defaults, SDR, no sharpening).
/// 2. Each one's luminance → scene light through engine 2's un-render curve, the same
///    curve for both, so Apple's global curve cancels and only the local tone mapping is left:
///    log2(scene with / scene without), in stops.
/// 3. Smoothed (`blurPerMille` of the long side; Apple's tone mapping is low-frequency), its
///    median subtracted (regions move relative to each other; the photo's overall brightness
///    stays with the film's natural develop exposure), clamped to ±`limit` stops.
/// The pipeline multiplies the develop by 2^(map × strength) before orientation, Local Tone and
/// the film (`EditPipeline.apply`), so the film prints it as exposure. 0 = no map at all.
///
/// The map depends only on the RAW file (it's computed at the camera's own develop, the
/// rendering the viewfinder showed), so it's cached per shot: in memory, and in the shot's
/// folder (`fileName`), keyed by the original's size and date so a replaced RAW rebuilds it.
/// The math (`compute`) works on plain arrays (Foundation only, like FilmModel.swift), so it's
/// tested on synthetic images; the simulator decodes no RAW. Core Image, the RAW develops and
/// the cache are in AppleToneMap+Image.swift.
enum AppleToneMap {
    /// The long side of the two develops the map is measured on.
    static let longSide: CGFloat = 640
    /// Gaussian σ of the smoothing, per mille of the long side (≈2 px at 640).
    static let blurPerMille: Float = 3
    /// The map never moves a region more than this many stops either way.
    static let limit: Float = 3
    /// Scene light added before the log, so the deepest shadows (where both develops are
    /// near black) don't turn sensor noise into gain. ~1/90 of 18% grey.
    static let shadowFloor: Float = 0.002
    static let fileName = "appletone.map"
    static let magic: UInt32 = 0x314D_5441   // "ATM1", little-endian

    // MARK: The map

    /// A gain map in stops, row-major from the top row (as CIContext renders bitmaps), in
    /// the frame of the RAW develop before the edit's rotation, flip, straighten and crop.
    struct Map: Equatable {
        let width: Int
        let height: Int
        let stops: [Float]

        /// The value at fraction `p` (0…1) of the sorted map.
        func percentile(_ p: Double) -> Float {
            guard !stops.isEmpty else { return 0 }
            let sorted = stops.sorted()
            let i = Int((Double(sorted.count - 1) * min(max(p, 0), 1)).rounded())
            return sorted[i]
        }
    }

    /// Scene luminance behind a display luminance: engine 2's measured un-render (the median
    /// scene light behind each display level of Apple's rendering; on a grey it's exactly the
    /// luminance curve).
    static func sceneLuminance(display y: Float) -> Float {
        let v = Double(min(max(y, 0), 1))
        return Float(FilmLUT.sceneFromDisplay(rgb: (v, v, v), engine: 2).0)
    }

    /// Luminance of linear RGBA pixels (Rec.709/sRGB primaries; the same Y as Rec.2020's
    /// once converted), never below 0.
    static func luminance(rgba: [Float]) -> [Float] {
        var y = [Float](repeating: 0, count: rgba.count / 4)
        for i in y.indices {
            let r: Float = rgba[4 * i], g: Float = rgba[4 * i + 1], b: Float = rgba[4 * i + 2]
            let v: Float = 0.2126 * r + 0.7152 * g + 0.0722 * b
            y[i] = max(0, v)
        }
        return y
    }

    /// The map from two display luminance images of one RAW: Apple's local tone mapping on
    /// (`withLTM`) and off (`without`). See the type's notes for the steps.
    static func compute(withLTM a: [Float], without b: [Float], width: Int, height: Int) -> Map {
        precondition(a.count == width * height && b.count == a.count, "map sizes")
        var m = [Float](repeating: 0, count: a.count)
        for i in m.indices {
            let v = log2((sceneLuminance(display: a[i]) + shadowFloor) / (sceneLuminance(display: b[i]) + shadowFloor))
            m[i] = v.isFinite ? min(max(v, -2 * limit), 2 * limit) : 0
        }
        m = blur(m, width: width, height: height, sigma: max(0.5, Float(max(width, height)) * blurPerMille / 1000))
        let med = median(m)
        // Clamping is monotone, so the median stays exactly 0.
        for i in m.indices { m[i] = min(max(m[i] - med, -limit), limit) }
        return Map(width: width, height: height, stops: m)
    }

    static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    /// Separable Gaussian blur, edges clamped.
    static func blur(_ values: [Float], width: Int, height: Int, sigma: Float) -> [Float] {
        let r = max(1, Int((3 * sigma).rounded(.up)))
        var k = (-r...r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = k.reduce(0, +)
        k = k.map { $0 / sum }
        var tmp = [Float](repeating: 0, count: values.count)
        var out = [Float](repeating: 0, count: values.count)
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                var acc: Float = 0
                for j in -r...r { acc += k[j + r] * values[row + min(max(x + j, 0), width - 1)] }
                tmp[row + x] = acc
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                var acc: Float = 0
                for j in -r...r { acc += k[j + r] * tmp[min(max(y + j, 0), height - 1) * width + x] }
                out[y * width + x] = acc
            }
        }
        return out
    }

    // MARK: The cached file

    struct FileStamp: Equatable {
        var size: UInt64
        var date: Double
    }

    static func fileStamp(_ url: URL) -> FileStamp {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let date = (attrs?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        return FileStamp(size: size, date: date)
    }

    /// "ATM1", width, height, the original's size and date, then the stops as UInt16 over
    /// ±`limit` (steps of ~0.0001 stop).
    static func encode(_ map: Map, stamp: FileStamp) -> Data {
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        put(magic); put(UInt32(map.width)); put(UInt32(map.height))
        put(stamp.size); put(stamp.date.bitPattern)
        for s in map.stops {
            let u = ((min(max(s, -limit), limit) + limit) / (2 * limit) * 65535).rounded()
            put(UInt16(u))
        }
        return d
    }

    static func decode(_ data: Data, stamp: FileStamp) -> Map? {
        let header = 4 + 4 + 4 + 8 + 8
        guard data.count >= header else { return nil }
        func get<T: FixedWidthInteger>(_ at: Int, _: T.Type) -> T {
            var v: T = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: (data.startIndex + at)..<(data.startIndex + at + MemoryLayout<T>.size)) }
            return T(littleEndian: v)
        }
        guard get(0, UInt32.self) == magic else { return nil }
        let w = Int(get(4, UInt32.self)), h = Int(get(8, UInt32.self))
        guard get(12, UInt64.self) == stamp.size, Double(bitPattern: get(20, UInt64.self)) == stamp.date,
              w > 0, h > 0, data.count == header + w * h * 2 else { return nil }
        let stops = (0..<(w * h)).map { i -> Float in
            Float(get(header + 2 * i, UInt16.self)) / 65535 * 2 * limit - limit
        }
        return Map(width: w, height: h, stops: stops)
    }
}
