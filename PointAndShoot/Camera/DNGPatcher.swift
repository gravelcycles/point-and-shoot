import Foundation

/// Puts a new Bayer mosaic into an existing DNG, keeping everything else the camera wrote:
/// colour matrices, white balance, lens-shading and distortion opcodes, EXIF, GPS, preview.
///
/// The new samples go at the end of the file, uncompressed 16-bit, and only the raw image's
/// own directory entries change (compression, bits per sample, where the data is). The old
/// (compressed) data stays in the file unreferenced: rewriting the whole TIFF to drop it
/// would mean moving every offset in it. With `scale` > 1 the samples carry extra precision
/// (a stack's average) and the black and white levels are scaled to match; a NoiseProfile is
/// divided by the frames' worth of noise the stack removed, so converters denoise less.
enum DNGPatcher {
    enum Failure: Error, Equatable {
        case notTIFF
        case noRawImage
        case unsupported(String)
        case sizeMismatch(expected: Int, got: Int)
    }

    /// A directory entry: where its 12 bytes sit and where its value lives.
    struct Entry {
        var tag: UInt16
        var type: UInt16
        var count: UInt32
        /// Offset of the entry itself (tag at +0, type +2, count +4, value field +8).
        var entryOffset: Int
        /// Offset of the value (the value field when it fits in 4 bytes).
        var valueOffset: Int
    }

    struct RawImage {
        var width: Int
        var height: Int
        var bitsPerSample: Int
        var compression: Int
        var tiled: Bool
        var tileWidth: Int
        var tileHeight: Int
        var entries: [UInt16: Entry]
    }

    // MARK: - Reading

    private struct Reader {
        let data: Data
        let little: Bool

        func u16(_ o: Int) -> UInt16? {
            guard o >= 0, o + 2 <= data.count else { return nil }
            let a = UInt16(data[data.startIndex + o]), b = UInt16(data[data.startIndex + o + 1])
            return little ? a | b << 8 : a << 8 | b
        }

        func u32(_ o: Int) -> UInt32? {
            guard let a = u16(o), let b = u16(o + 2) else { return nil }
            return little ? UInt32(a) | UInt32(b) << 16 : UInt32(a) << 16 | UInt32(b)
        }

        static func typeSize(_ type: UInt16) -> Int {
            switch type {
            case 1, 2, 6, 7: 1
            case 3, 8: 2
            case 4, 9, 11, 13: 4
            case 5, 10, 12: 8
            default: 0
            }
        }

        func entries(at ifd: Int) -> [Entry]? {
            guard let n = u16(ifd), n > 0, n < 1000 else { return nil }
            var out: [Entry] = []
            for k in 0..<Int(n) {
                let e = ifd + 2 + 12 * k
                guard let tag = u16(e), let type = u16(e + 2), let count = u32(e + 4) else { return nil }
                let size = Self.typeSize(type) * Int(count)
                let value: Int
                if size <= 4 {
                    value = e + 8
                } else {
                    guard let o = u32(e + 8) else { return nil }
                    value = Int(o)
                }
                out.append(Entry(tag: tag, type: type, count: count, entryOffset: e, valueOffset: value))
            }
            return out
        }

        /// An ASCII value, without its trailing NULs.
        func ascii(_ e: Entry) -> String? {
            guard e.type == 2, e.count > 0, e.valueOffset >= 0, e.valueOffset + Int(e.count) <= data.count else { return nil }
            let bytes = data[(data.startIndex + e.valueOffset)..<(data.startIndex + e.valueOffset + Int(e.count))]
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }

        /// An unsigned integer value (BYTE, SHORT, LONG) at `index`.
        func uint(_ e: Entry, _ index: Int = 0) -> Int? {
            guard index < Int(e.count) else { return nil }
            switch e.type {
            case 1: return e.valueOffset + index < data.count ? Int(data[data.startIndex + e.valueOffset + index]) : nil
            case 3: return u16(e.valueOffset + 2 * index).map(Int.init)
            case 4, 13: return u32(e.valueOffset + 4 * index).map(Int.init)
            default: return nil
            }
        }
    }

    /// Every IFD: IFD0's chain and the SubIFDs under each.
    private static func allIFDs(_ r: Reader) -> [[Entry]] {
        guard let first = r.u32(4) else { return [] }
        var queue = [Int(first)]
        var seen = Set<Int>()
        var out: [[Entry]] = []
        while let ifd = queue.first {
            queue.removeFirst()
            guard ifd > 0, ifd < r.data.count, !seen.contains(ifd), seen.count < 32,
                  let entries = r.entries(at: ifd) else { continue }
            seen.insert(ifd)
            out.append(entries)
            if let sub = entries.first(where: { $0.tag == 330 }) {
                for k in 0..<Int(sub.count) { if let o = r.uint(sub, k) { queue.append(o) } }
            }
            let next = ifd + 2 + 12 * entries.count
            if let n = r.u32(next), n != 0 { queue.append(Int(n)) }
        }
        return out
    }

    private static func reader(_ data: Data) throws -> Reader {
        guard data.count > 8 else { throw Failure.notTIFF }
        let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
        let little: Bool
        if b0 == 0x49 && b1 == 0x49 { little = true } else if b0 == 0x4D && b1 == 0x4D { little = false } else {
            throw Failure.notTIFF
        }
        let r = Reader(data: data, little: little)
        guard r.u16(2) == 42 else { throw Failure.notTIFF }
        return r
    }

    /// The full-resolution CFA image (NewSubfileType 0, PhotometricInterpretation CFA).
    static func rawImage(in data: Data) throws -> RawImage {
        let r = try reader(data)
        for entries in allIFDs(r) {
            var map: [UInt16: Entry] = [:]
            for e in entries { map[e.tag] = e }
            let subfile = map[254].flatMap { r.uint($0) } ?? 0
            guard subfile == 0, let photometric = map[262].flatMap({ r.uint($0) }), photometric == 32803 else { continue }
            guard let w = map[256].flatMap({ r.uint($0) }), let h = map[257].flatMap({ r.uint($0) }) else { continue }
            let tiled = map[324] != nil
            return RawImage(width: w, height: h,
                            bitsPerSample: map[258].flatMap { r.uint($0) } ?? 16,
                            compression: map[259].flatMap { r.uint($0) } ?? 1,
                            tiled: tiled,
                            tileWidth: tiled ? (map[322].flatMap { r.uint($0) } ?? w) : w,
                            tileHeight: tiled ? (map[323].flatMap { r.uint($0) } ?? h) : h,
                            entries: map)
        }
        throw Failure.noRawImage
    }

    /// Where the main image's pixels sit (its tiles or strips, in order): the largest
    /// full-resolution IFD (NewSubfileType 0), Bayer or linear (ProRAW). Metadata never moves
    /// into these ranges, so they identify the photo however its tags were rewritten.
    static func mainImageRanges(in data: Data) -> [Range<Int>]? {
        guard let r = try? reader(data) else { return nil }
        var best: (area: Int, ranges: [Range<Int>])?
        for entries in allIFDs(r) {
            var map: [UInt16: Entry] = [:]
            for e in entries { map[e.tag] = e }
            guard (map[254].flatMap { r.uint($0) } ?? 0) == 0,
                  let w = map[256].flatMap({ r.uint($0) }), let h = map[257].flatMap({ r.uint($0) }),
                  let offsets = map[324] ?? map[273], let counts = map[325] ?? map[279],
                  offsets.count == counts.count, offsets.count > 0, w * h > (best?.area ?? 0) else { continue }
            var ranges: [Range<Int>] = []
            for k in 0..<Int(offsets.count) {
                guard let o = r.uint(offsets, k), let c = r.uint(counts, k), c > 0, o + c <= data.count else {
                    ranges = []
                    break
                }
                ranges.append(o..<(o + c))
            }
            if !ranges.isEmpty { best = (w * h, ranges) }
        }
        return best?.ranges
    }

    /// The largest power-of-two scale (≤ `limit`) the DNG's levels can take: the white level
    /// must stay under 65,536 and the levels must be stored as integers we can rewrite.
    static func usableScale(in data: Data, white: Double, limit: Int = 4) -> Int {
        guard let raw = try? rawImage(in: data) else { return 1 }
        // A linearization table maps the stored values: scaling them would break it.
        if raw.entries[50712] != nil { return 1 }
        for tag: UInt16 in [50714, 50717] {
            if let e = raw.entries[tag], ![3, 4, 5].contains(e.type) { return 1 }
        }
        if let e = raw.entries[50715] ?? raw.entries[50716], ![5, 10].contains(e.type) { return 1 }
        var s = 1
        while s * 2 <= limit && white * Double(s * 2) <= 65_535 { s *= 2 }
        // A SHORT white level must fit too.
        if let e = raw.entries[50717], e.type == 3, white * Double(s) > 65_535 { return 1 }
        return s
    }

    // MARK: - Writing

    /// A copy of `dng` whose raw image is `samples` (width × height, row-major).
    ///
    /// `identityLinearization`: a LinearizationTable on the raw image is replaced by the
    /// identity (65,536 entries appended), for samples that are already linear. Whether the
    /// camera's buffer is linear or holds the table's indices is unknown, so the stack tries
    /// both and keeps the one that develops like the camera's own frame (`StackCheck`).
    static func replacingRaw(in dng: Data, samples: [UInt16], width: Int, height: Int,
                             scale: Int = 1, noiseDivisor: Double = 1,
                             identityLinearization: Bool = false) throws -> Data {
        let r = try reader(dng)
        let raw = try rawImage(in: dng)
        guard raw.width == width, raw.height == height else {
            throw Failure.sizeMismatch(expected: raw.width * raw.height, got: width * height)
        }
        guard samples.count == width * height else {
            throw Failure.sizeMismatch(expected: width * height, got: samples.count)
        }
        if let spp = raw.entries[277].flatMap({ r.uint($0) }), spp != 1 {
            throw Failure.unsupported("\(spp) samples per pixel")
        }
        guard let compressionEntry = raw.entries[259], compressionEntry.type == 3 else {
            throw Failure.unsupported("no Compression entry")
        }
        guard let bpsEntry = raw.entries[258], bpsEntry.type == 3, bpsEntry.count == 1 else {
            throw Failure.unsupported("BitsPerSample layout")
        }

        var out = Data(capacity: dng.count + samples.count * 2 + 4096)
        out.append(dng)     // zero-based, whatever `dng` was sliced from
        func pad() { if out.count % 2 == 1 { out.append(0) } }
        func put16(_ v: UInt16, at o: Int) {
            let b = r.little ? [UInt8(v & 0xff), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xff)]
            out.replaceSubrange(o..<(o + 2), with: b)
        }
        func bytes32(_ v: UInt32) -> [UInt8] {
            var b = [UInt8](repeating: 0, count: 4)
            for k in 0..<4 {
                let byte = UInt8(truncatingIfNeeded: v >> UInt32(8 * k))
                b[r.little ? k : 3 - k] = byte
            }
            return b
        }
        func put32(_ v: UInt32, at o: Int) {
            out.replaceSubrange(o..<(o + 4), with: bytes32(v))
        }
        func append16(_ values: UnsafeBufferPointer<UInt16>) {
            var bytes = [UInt8](repeating: 0, count: values.count * 2)
            for (i, v) in values.enumerated() {
                if r.little { bytes[2 * i] = UInt8(v & 0xff); bytes[2 * i + 1] = UInt8(v >> 8) } else {
                    bytes[2 * i] = UInt8(v >> 8); bytes[2 * i + 1] = UInt8(v & 0xff)
                }
            }
            out.append(contentsOf: bytes)
        }
        func append32(_ values: [UInt32]) -> Int {
            pad()
            let at = out.count
            for v in values {
                out.append(contentsOf: bytes32(v))
            }
            return at
        }
        /// Rewrites an entry as LONGs: inline for one value, else pointing at `values` appended.
        func rewriteLongs(_ e: Entry, _ values: [UInt32]) {
            put16(4, at: e.entryOffset + 2)
            put32(UInt32(values.count), at: e.entryOffset + 4)
            if values.count == 1 {
                put32(values[0], at: e.entryOffset + 8)
            } else {
                let at = append32(values)
                put32(UInt32(at), at: e.entryOffset + 8)
            }
        }

        // The samples, uncompressed, in the file's byte order.
        pad()
        if raw.tiled {
            guard let offsetsEntry = raw.entries[324], let countsEntry = raw.entries[325] else {
                throw Failure.unsupported("tiles without offsets")
            }
            let tw = raw.tileWidth, th = raw.tileHeight
            let across = (width + tw - 1) / tw, down = (height + th - 1) / th
            guard Int(offsetsEntry.count) == across * down else { throw Failure.unsupported("tile count") }
            var offsets: [UInt32] = []
            var tile = [UInt16](repeating: 0, count: tw * th)
            samples.withUnsafeBufferPointer { s in
                for ty in 0..<down {
                    for tx in 0..<across {
                        for y in 0..<th {
                            // Past the image's edge: repeat the last row / column.
                            let sy = min(ty * th + y, height - 1)
                            for x in 0..<tw {
                                let sx = min(tx * tw + x, width - 1)
                                tile[y * tw + x] = s[sy * width + sx]
                            }
                        }
                        pad()
                        offsets.append(UInt32(out.count))
                        tile.withUnsafeBufferPointer { append16($0) }
                    }
                }
            }
            guard out.count < Int(UInt32.max) else { throw Failure.unsupported("file too large") }
            rewriteLongs(offsetsEntry, offsets)
            rewriteLongs(countsEntry, Array(repeating: UInt32(tw * th * 2), count: offsets.count))
        } else {
            guard let offsetsEntry = raw.entries[273], let countsEntry = raw.entries[279] else {
                throw Failure.unsupported("strips without offsets")
            }
            let start = out.count
            samples.withUnsafeBufferPointer { append16($0) }
            guard out.count < Int(UInt32.max) else { throw Failure.unsupported("file too large") }
            rewriteLongs(offsetsEntry, [UInt32(start)])
            rewriteLongs(countsEntry, [UInt32(samples.count * 2)])
            if let rows = raw.entries[278] { rewriteLongs(rows, [UInt32(height)]) }
        }
        if identityLinearization, let table = raw.entries[50712] {
            pad()
            let at = out.count
            let identity = (0..<65_536).map { UInt16($0) }
            identity.withUnsafeBufferPointer { append16($0) }
            put16(3, at: table.entryOffset + 2)
            put32(65_536, at: table.entryOffset + 4)
            put32(UInt32(at), at: table.entryOffset + 8)
        }
        put16(1, at: compressionEntry.valueOffset)      // uncompressed
        put16(16, at: bpsEntry.valueOffset)
        if let predictor = raw.entries[317], predictor.type == 3 { put16(1, at: predictor.valueOffset) }

        if scale > 1 {
            let s = UInt32(scale)
            for tag: UInt16 in [50714, 50717] {           // BlackLevel, WhiteLevel
                guard let e = raw.entries[tag] else { continue }
                for k in 0..<Int(e.count) {
                    switch e.type {
                    case 3:
                        guard let v = r.u16(e.valueOffset + 2 * k), UInt32(v) * s <= 65_535 else {
                            throw Failure.unsupported("level overflow")
                        }
                        put16(UInt16(UInt32(v) * s), at: e.valueOffset + 2 * k)
                    case 4:
                        guard let v = r.u32(e.valueOffset + 4 * k) else { throw Failure.unsupported("level") }
                        put32(v * s, at: e.valueOffset + 4 * k)
                    case 5:
                        // Rational: scale the numerator.
                        guard let n = r.u32(e.valueOffset + 8 * k) else { throw Failure.unsupported("level") }
                        put32(n * s, at: e.valueOffset + 8 * k)
                    default:
                        throw Failure.unsupported("level type \(e.type)")
                    }
                }
            }
            for tag: UInt16 in [50715, 50716] {           // BlackLevelDeltaH/V (rationals)
                guard let e = raw.entries[tag] else { continue }
                for k in 0..<Int(e.count) {
                    let o = e.valueOffset + 8 * k
                    guard let n = r.u32(o) else { continue }
                    if e.type == 10 {
                        put32(UInt32(bitPattern: Int32(bitPattern: n) &* Int32(scale)), at: o)
                    } else {
                        put32(n * s, at: o)
                    }
                }
            }
        }

        // NoiseProfile (doubles, pairs of scale/offset per plane): an average of N frames has
        // 1/N of the variance. It may sit in IFD0 rather than the raw image's directory.
        if noiseDivisor > 1 {
            for entries in allIFDs(r) {
                guard let e = entries.first(where: { $0.tag == 51041 }), e.type == 12 else { continue }
                for k in 0..<Int(e.count) {
                    let o = e.valueOffset + 8 * k
                    guard o + 8 <= out.count else { continue }
                    var bits: UInt64 = 0
                    for b in 0..<8 {
                        let byte = UInt64(out[out.startIndex + o + b])
                        bits |= r.little ? byte << (8 * UInt64(b)) : byte << (8 * UInt64(7 - b))
                    }
                    let value = Double(bitPattern: bits) / noiseDivisor
                    let nb = value.bitPattern
                    let bytes: [UInt8] = (0..<8).map { b in
                        let shift = r.little ? 8 * UInt64(b) : 8 * UInt64(7 - b)
                        return UInt8((nb >> shift) & 0xff)
                    }
                    out.replaceSubrange((o)..<(o + 8), with: bytes)
                }
            }
        }
        return out
    }

    // MARK: - Semantic mattes

    /// An auxiliary image stored in its own IFD (DNG 1.6 semantic masks, which iPhone ProRAWs
    /// carry as SubIFDs of IFD0: Apple's portrait, sky and skin mattes), named by tag 52526
    /// (SemanticName). `pieces` are its strips (rows `rowsPerStrip` each) or tiles, in order,
    /// as stored: each a standalone JPEG for Compression 7 / 34892.
    struct SemanticImage: Equatable {
        var name: String
        var width: Int
        var height: Int
        var compression: Int
        var rowsPerStrip: Int
        /// Tile size when the image is tiled (nil: strips).
        var tileWidth: Int?
        var tileHeight: Int?
        var pieces: [Data]
    }

    /// Every IFD that has a SemanticName, with its strips or tiles.
    static func semanticImages(in data: Data) -> [SemanticImage] {
        guard let r = try? reader(data) else { return [] }
        var out: [SemanticImage] = []
        for entries in allIFDs(r) {
            var map: [UInt16: Entry] = [:]
            for e in entries { map[e.tag] = e }
            guard let nameEntry = map[52526], let name = r.ascii(nameEntry),
                  let w = map[256].flatMap({ r.uint($0) }), let h = map[257].flatMap({ r.uint($0) }), w > 0, h > 0
            else { continue }
            let tiled = map[324] != nil && map[325] != nil
            guard let offsets = map[tiled ? 324 : 273], let counts = map[tiled ? 325 : 279],
                  offsets.count == counts.count, offsets.count > 0, offsets.count < 100_000 else { continue }
            var pieces: [Data] = []
            for k in 0..<Int(offsets.count) {
                guard let o = r.uint(offsets, k), let n = r.uint(counts, k), n > 0, o >= 0, o + n <= data.count else {
                    pieces = []
                    break
                }
                pieces.append(data.subdata(in: (data.startIndex + o)..<(data.startIndex + o + n)))
            }
            guard !pieces.isEmpty else { continue }
            out.append(SemanticImage(name: name, width: w, height: h,
                                     compression: map[259].flatMap { r.uint($0) } ?? 1,
                                     rowsPerStrip: map[278].flatMap { r.uint($0) } ?? h,
                                     tileWidth: tiled ? map[322].flatMap { r.uint($0) } : nil,
                                     tileHeight: tiled ? map[323].flatMap { r.uint($0) } : nil,
                                     pieces: pieces))
        }
        return out
    }

    /// The semantic image named `name` (exactly, or as a prefix of a longer name), or nil.
    static func semanticImage(named name: String, in data: Data) -> SemanticImage? {
        let all = semanticImages(in: data)
        return all.first { $0.name == name } ?? all.first { $0.name.hasPrefix(name) }
    }

    /// IFD0's Orientation (tag 274; 1…8), or nil.
    static func orientation(in data: Data) -> Int? {
        guard let r = try? reader(data), let first = r.u32(4), let entries = r.entries(at: Int(first)),
              let e = entries.first(where: { $0.tag == 274 }), let v = r.uint(e), (1...8).contains(v) else { return nil }
        return v
    }

    // MARK: - Baseline exposure

    /// BaselineExposure (tag 50730, SRATIONAL, stops), from any directory; nil when absent.
    /// The raw image's own BlackLevel (the mean of its values) and WhiteLevel, read from its
    /// directory: ImageIO's DNG dictionary may describe another IFD or leave them out.
    static func levels(in data: Data) -> (black: Double, white: Double)? {
        guard let r = try? reader(data), let raw = try? rawImage(in: data) else { return nil }
        func values(_ tag: UInt16) -> [Double] {
            guard let e = raw.entries[tag] else { return [] }
            return (0..<Int(min(e.count, 64))).compactMap { k -> Double? in
                switch e.type {
                case 3, 4: return r.uint(e, k).map(Double.init)
                case 5:
                    guard let n = r.u32(e.valueOffset + 8 * k), let d = r.u32(e.valueOffset + 8 * k + 4), d != 0 else { return nil }
                    return Double(n) / Double(d)
                default: return nil
                }
            }
        }
        let white = values(50717), black = values(50714)
        guard !white.isEmpty else { return nil }
        let b = black.isEmpty ? 0 : black.reduce(0, +) / Double(black.count)
        return (b, white.reduce(0, +) / Double(white.count))
    }

    /// Entries in the raw image's LinearizationTable (0: none).
    static func linearizationCount(in data: Data) -> Int {
        (try? rawImage(in: data)).flatMap { $0.entries[50712].map { Int($0.count) } } ?? 0
    }

    static func baselineExposure(in data: Data) throws -> Double? {
        let r = try reader(data)
        for entries in allIFDs(r) {
            guard let e = entries.first(where: { $0.tag == 50730 }), [5, 10].contains(e.type), e.count >= 1,
                  let n = r.u32(e.valueOffset), let d = r.u32(e.valueOffset + 4), d != 0 else { continue }
            let num = e.type == 10 ? Double(Int32(bitPattern: n)) : Double(n)
            let den = e.type == 10 ? Double(Int32(bitPattern: d)) : Double(d)
            return num / den
        }
        return nil
    }

    /// A copy of `dng` whose BaselineExposure is `stops` higher (Protect highlights: frames
    /// shot k stops under develop back at normal brightness in every converter, CIRAWFilter
    /// included). An existing value is rewritten in place; without one, IFD0 is copied to the
    /// end of the file with the tag added (directories may sit anywhere; every other offset
    /// in it is absolute and stays valid) and the header pointed at the copy.
    static func withBaselineExposure(adding stops: Double, to dng: Data) throws -> Data {
        guard stops != 0 else { return dng }
        let r = try reader(dng)
        var out = Data(dng)     // zero-based
        func bytes32(_ v: UInt32) -> [UInt8] {
            (0..<4).map { k in UInt8(truncatingIfNeeded: v >> UInt32(8 * (r.little ? k : 3 - k))) }
        }
        func bytes16(_ v: UInt16) -> [UInt8] {
            r.little ? [UInt8(v & 0xff), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xff)]
        }
        /// An SRATIONAL for `value`, in 1/100,000ths.
        func srational(_ value: Double) throws -> [UInt8] {
            let n = (value * 100_000).rounded()
            guard abs(n) < Double(Int32.max) else { throw Failure.unsupported("baseline exposure \(value)") }
            return bytes32(UInt32(bitPattern: Int32(n))) + bytes32(100_000)
        }

        for entries in allIFDs(r) {
            guard let e = entries.first(where: { $0.tag == 50730 }) else { continue }
            guard [5, 10].contains(e.type), e.count >= 1, e.valueOffset + 8 <= out.count,
                  let n = r.u32(e.valueOffset), let d = r.u32(e.valueOffset + 4), d != 0 else {
                throw Failure.unsupported("BaselineExposure layout")
            }
            let old = e.type == 10 ? Double(Int32(bitPattern: n)) / Double(Int32(bitPattern: d)) : Double(n) / Double(d)
            out.replaceSubrange(e.entryOffset + 2..<e.entryOffset + 4, with: bytes16(10))     // SRATIONAL
            out.replaceSubrange(e.valueOffset..<e.valueOffset + 8, with: try srational(old + stops))
            return out
        }

        // None: add it to IFD0.
        guard let ifd0 = r.u32(4).map(Int.init), let entries = r.entries(at: ifd0) else { throw Failure.notTIFF }
        let nextPointer = ifd0 + 2 + 12 * entries.count
        guard let next = r.u32(nextPointer) else { throw Failure.notTIFF }
        if out.count % 2 == 1 { out.append(0) }
        let valueAt = out.count
        out.append(contentsOf: try srational(stops))
        let newIFD = out.count
        guard newIFD + 2 + 12 * (entries.count + 1) + 4 < Int(UInt32.max) else { throw Failure.unsupported("file too large") }
        var rows: [(tag: UInt16, bytes: [UInt8])] = entries.map { e in
            (e.tag, Array(dng[dng.startIndex + e.entryOffset ..< dng.startIndex + e.entryOffset + 12]))
        }
        rows.append((50730, bytes16(50730) + bytes16(10) + bytes32(1) + bytes32(UInt32(valueAt))))
        rows.sort { $0.tag < $1.tag }      // TIFF wants ascending tags
        out.append(contentsOf: bytes16(UInt16(rows.count)))
        for row in rows { out.append(contentsOf: row.bytes) }
        out.append(contentsOf: bytes32(next))
        out.replaceSubrange(4..<8, with: bytes32(UInt32(newIFD)))
        return out
    }
}
