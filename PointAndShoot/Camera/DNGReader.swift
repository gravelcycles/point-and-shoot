import Foundation

/// Reads a DNG's TIFF structure: Apple's semantic mattes, the orientation, and where the main
/// image's pixels sit (duplicate checks). It never writes one.
enum DNGReader {
    enum Failure: Error, Equatable {
        case notTIFF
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
}
