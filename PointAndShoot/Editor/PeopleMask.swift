import Foundation

/// The People and Foreground sliders' masks (the owner, on two people on a ferry deck against a
/// bright sky: "lift the faces and maybe, the foreground overall"; then, on a faces-only mock-up,
/// "looks a tad fake when it's just the face … the whole people in the foreground, not just the
/// face, in a very natural way").
///
/// - **People** `P`: Vision's person segmentation (`.accurate`): body, clothes and hair at full
///   weight, feathered generously so the lift falls off naturally around the silhouette.
/// - **Faces** `F` = E · P: each face Vision finds (`VNDetectFaceRectanglesRequest`) as an ellipse
///   grown from its box (more upward, for the forehead and hair) with a feathered rim, times the
///   matte so it never reaches the sky around the head. It only adds `faceExtra` of the People
///   amount on top, so a face is never much brighter than its own body.
/// - **Foreground** = max(1 − sky, P): everything that isn't sky (`ExtraGrades.skyMask`, or the
///   film's own sky under a film look), and the people even where they look like sky (a white
///   shirt against the clouds). Made in the pipeline, where the sky mask is.
///
/// A lift also adds colour (`liftSaturation`: a pure exposure gain looked flat and grey), with
/// the same mask, luminance-preserving (`saturationMatrix`), so it changes colour, not brightness.
/// And it's shaped by brightness (`liftWeight`): full in the midtones and on skin, tapering to
/// nothing toward black, so a beard, a cap or a jacket's shadows stay deep instead of washing
/// out (the owner, comparing with an AI edit that looked crisp for that reason). On Original a
/// lift also fades out toward white; under film looks the film's shoulder (and Highlight
/// Recovery) holds the highlights.
///
/// Both channels are measured once per shot on an upright image in the frame of the develop
/// *before* the edit's rotation, flip, straighten and crop (`EditPipeline.apply` turns and crops
/// them with the photo, like Apple Tone's gain map), at `longSide` on the long side, feathered
/// (`featherPerMille`), and cached in memory and in the shot's folder (`fileName`), keyed by the
/// original's size and date. The math here is Foundation only, so it's tested on synthetic
/// mattes; Vision, Core Image and the cache are in PeopleMask+Image.swift.
enum PeopleMask {
    /// The masks' long side, in pixels (Vision's person matte is coarser than this anyway).
    static let longSide = 512
    /// The long side of the image Vision looks at (small faces on a deck need the pixels).
    static let visionLongSide: Double = 1536
    /// How much more than the People amount the faces get (0.25: a +1 stop lift gives faces
    /// +1.25 stops).
    static let faceExtra = 0.25
    /// Saturation added per stop of lift, inside the mask (0.15: +1 stop → ×1.15 colour, measured
    /// from luminance). Only on lifts: darkening adds none. An untuned guess; tune on device.
    static let saturationPerStop = 0.15
    /// The shadow taper, in linear luminance around 18% grey: no lift at `taperFromStops` and
    /// below, the full lift from `taperFullStops` up, a smoothstep between on luminance^
    /// `taperPower` (close to even in stops). Untuned guesses.
    static let taperGrey = 0.18
    static let taperFromStops = -7.0
    static let taperFullStops = -3.0
    static let taperPower = 0.25
    /// Original only, lifts only: the lift fades from full at `holdFrom` linear luminance to
    /// none at white (`holdTo`), on the same luminance^`taperPower` scale, so bright clothes and
    /// skin don't run into clipping. Untuned guesses.
    static let holdFrom = 0.35
    static let holdTo = 1.0
    /// A face box grown to an ellipse: wider by `growX`, taller by `growY`, its centre moved up
    /// by `raise` of the box's height (Vision's box runs from the brows to the chin).
    static let growX = 1.35
    static let growY = 1.55
    static let raise = 0.12
    /// The ellipse's rim: full weight inside 1 − `rim` of its radius, fading to 0 at its edge.
    static let rim = 0.45
    /// Gaussian σ of the final feather, per mille of the long side (≈3 px at 512, ≈24 px on a
    /// 4032 px photo): generous, so the lift falls off around the silhouette, not at a line.
    static let featherPerMille: Float = 6
    static let fileName = "people.mask"
    static let magic: UInt32 = 0x314D_5350   // "PSM1", little-endian

    /// A face Vision found: its bounding box, normalized to the image, origin at the bottom
    /// left (Vision's convention).
    struct Face: Equatable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double
    }

    /// An axis-aligned ellipse in map pixels, y up from the bottom row.
    struct Ellipse: Equatable {
        var cx: Double
        var cy: Double
        var rx: Double
        var ry: Double
    }

    /// The two masks, 0…1, row-major from the top row (as CIContext renders bitmaps), in the
    /// develop's upright frame before the edit's geometry.
    struct Map: Equatable {
        let width: Int
        let height: Int
        /// The person matte, feathered.
        let person: [Float]
        /// The faces (ellipses × the matte), feathered: where the extra `faceExtra` goes.
        let faces: [Float]
        /// How many faces Vision found (for the log).
        let faceCount: Int

        /// The share of the frame that's person (the matte's mean).
        var coverage: Double {
            person.isEmpty ? 0 : Double(person.reduce(0, +)) / Double(person.count)
        }
    }

    // MARK: The math

    /// The map size for an image of `width` × `height`: `longSide` on the long side, aspect kept.
    static func mapSize(width: Double, height: Double) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (1, 1) }
        let s = Double(longSide) / max(width, height)
        return (max(1, Int((width * s).rounded())), max(1, Int((height * s).rounded())))
    }

    /// A face's ellipse in a `width` × `height` map (y up, like the box).
    static func ellipse(for face: Face, width: Int, height: Int) -> Ellipse {
        let w = Double(width), h = Double(height)
        let bw = face.width * w, bh = face.height * h
        return Ellipse(cx: (face.x + face.width / 2) * w,
                       cy: (face.y + face.height / 2) * h + raise * bh,
                       rx: max(0.5, bw / 2 * growX),
                       ry: max(0.5, bh / 2 * growY))
    }

    /// The ellipse's weight at a point (map pixels, y up): 1 inside, a smooth fall over the rim.
    static func weight(_ e: Ellipse, x: Double, y: Double) -> Float {
        let dx = (x - e.cx) / e.rx, dy = (y - e.cy) / e.ry
        let d = (dx * dx + dy * dy).squareRoot()
        let t = min(max((d - (1 - rim)) / rim, 0), 1)
        return Float(1 - t * t * (3 - 2 * t))
    }

    /// The faces mask at one pixel: a face (`face`, 0…1) only where there's a person.
    static func facesWeight(person p: Float, face e: Float) -> Float {
        min(max(p, 0), 1) * min(max(e, 0), 1)
    }

    /// The stops a pixel is lifted by People at `stops`, given its masks: the person's amount,
    /// plus `faceExtra` of it on the face (the pipeline applies the two one after the other).
    static func peopleStops(_ stops: Double, person p: Float, face f: Float) -> Double {
        stops * Double(min(max(p, 0), 1)) + faceExtra * stops * Double(min(max(f, 0), 1))
    }

    /// The taper's ends on the shaped scale (luminance^`taperPower`): (no lift, full lift).
    static var taperBounds: (Double, Double) {
        (pow(taperGrey * pow(2, taperFromStops), taperPower), pow(taperGrey * pow(2, taperFullStops), taperPower))
    }
    /// The highlight hold's ends on the shaped scale: (full lift, none).
    static var holdBounds: (Double, Double) { (pow(holdFrom, taperPower), pow(holdTo, taperPower)) }

    static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// How much of the People/Foreground amount a pixel of linear luminance `y` gets (0…1):
    /// none near black, all of it from about 3 stops under grey up, and on Original's lifts
    /// (`holdHighlights`) fading out again toward white. The pipeline multiplies it into the mask.
    static func liftWeight(luminance y: Double, holdHighlights: Bool) -> Double {
        let t = pow(max(y, 0), taperPower)
        let (t0, t1) = taperBounds
        var w = smoothstep(t0, t1, t)
        if holdHighlights {
            let (h0, h1) = holdBounds
            w *= 1 - smoothstep(h0, h1, t)
        }
        return w
    }

    /// The saturation added with a lift of `stops` (0 when darkening).
    static func liftSaturation(stops: Double) -> Double {
        stops > 0 ? stops * saturationPerStop : 0
    }

    /// Rec.709 luminance weights (the working space's primaries: linear sRGB).
    static let luma = (r: 0.2126, g: 0.7152, b: 0.0722)

    /// The colour matrix (rows R, G, B) that adds `amount` saturation about luminance in linear
    /// light: c' = Y + (1 + amount)(c − Y). Luminance is unchanged, so it's colour, not light.
    static func saturationMatrix(_ amount: Double) -> [[Double]] {
        let k = 1 + amount
        let w = [luma.r, luma.g, luma.b]
        return (0..<3).map { row in
            (0..<3).map { col in (row == col ? k : 0) - amount * w[col] }
        }
    }

    /// The Foreground mask at one pixel: whatever isn't sky, and the people wherever they are.
    static func foregroundWeight(sky s: Float, person p: Float) -> Float {
        max(1 - min(max(s, 0), 1), min(max(p, 0), 1))
    }

    /// The two masks from a person matte (row-major from the top row, 0…1) and the faces
    /// found, feathered. The faces' ellipses are drawn y-up, so row j is y = height − j − ½.
    static func compose(person matte: [Float], faces: [Face], width: Int, height: Int) -> Map {
        precondition(matte.count == width * height, "matte size")
        let ellipses = faces.map { ellipse(for: $0, width: width, height: height) }
        var f = [Float](repeating: 0, count: matte.count)
        for j in 0..<height {
            let y = Double(height - j) - 0.5
            for i in 0..<width {
                let x = Double(i) + 0.5
                var e: Float = 0
                for el in ellipses { e = max(e, weight(el, x: x, y: y)) }
                f[j * width + i] = facesWeight(person: matte[j * width + i], face: e)
            }
        }
        let sigma = max(0.5, Float(max(width, height)) * featherPerMille / 1000)
        func clamp(_ v: [Float]) -> [Float] { v.map { min(max($0.isFinite ? $0 : 0, 0), 1) } }
        let p = clamp(AppleToneMap.blur(clamp(matte), width: width, height: height, sigma: sigma))
        let fs = clamp(AppleToneMap.blur(f, width: width, height: height, sigma: sigma))
        return Map(width: width, height: height, person: p, faces: fs, faceCount: faces.count)
    }

    // MARK: The cached file

    /// "PSM1", width, height, the original's size and date, the face count, then the person
    /// matte and the faces mask as bytes.
    static func encode(_ map: Map, stamp: AppleToneMap.FileStamp) -> Data {
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        put(magic); put(UInt32(map.width)); put(UInt32(map.height))
        put(stamp.size); put(stamp.date.bitPattern); put(UInt32(map.faceCount))
        for v in map.person + map.faces { d.append(UInt8((min(max(v, 0), 1) * 255).rounded())) }
        return d
    }

    static func decode(_ data: Data, stamp: AppleToneMap.FileStamp) -> Map? {
        let header = 4 + 4 + 4 + 8 + 8 + 4
        guard data.count >= header else { return nil }
        func get<T: FixedWidthInteger>(_ at: Int, _: T.Type) -> T {
            var v: T = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: (data.startIndex + at)..<(data.startIndex + at + MemoryLayout<T>.size)) }
            return T(littleEndian: v)
        }
        guard get(0, UInt32.self) == magic else { return nil }
        let w = Int(get(4, UInt32.self)), h = Int(get(8, UInt32.self))
        let n = w * h
        guard get(12, UInt64.self) == stamp.size, Double(bitPattern: get(20, UInt64.self)) == stamp.date,
              w > 0, h > 0, data.count == header + 2 * n else { return nil }
        let faces = Int(get(28, UInt32.self))
        let bytes = [UInt8](data[(data.startIndex + header)...])
        let p = bytes[0..<n].map { Float($0) / 255 }
        let f = bytes[n..<(2 * n)].map { Float($0) / 255 }
        return Map(width: w, height: h, person: p, faces: f, faceCount: faces)
    }
}
