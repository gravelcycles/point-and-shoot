import CoreGraphics
import CoreImage
import Foundation

/// A 3D color-table look — Point & Shoot's second film/style model.
///
/// While `FilmRecipe` simulates physical negative/print chemistry from scene-linear RAW light
/// (`FilmModel.swift`), `ColorLUTRecipe` applies a display-referred sRGB 3D color cube
/// (`CIColorCubeWithColorSpace`) directly with a continuous `strength` (0…100%) blend, paired
/// with the editor's 4-axis grain (`grain`, `grainSize`, `grainTexture`, `grainBlur`) and
/// optional spatial defaults (`structure`, `vignette`).
///
/// Measured on Snapseed 4.2.6's film styles (`KP1`–`TC1`, `Y01`–`X05`), this model cuts
/// held-out Oklab ΔE from 0.013–0.059 down to 0.002–0.004 (6×–15× tighter fidelity), uses
/// <2 MB of LUT cache RAM instead of 48³ prewarmed negative/print tables, and matches live
/// viewfinder to saved RAW automatically. Also lays the groundwork for user `.cube` imports.
struct ColorLUTRecipe: Codable, Equatable, Hashable {
    /// Identifier in `ColorLUTLibrary` (e.g. `"snap_kp1"`, `"snap_y01"`, `"snap_noir_s01"`).
    var id: String
    /// Style blend strength, 0…100 (100 = full LUT, 0 = original photo).
    var strength: Double = 100
    /// Optional Snapseed RAW Develop base normalization (`nil`/`false` = OFF by default, so
    /// styles start from clean iPhone Camera / Apple `CIRAWFilter` colors with Snapseed's
    /// RAW auto-interpretation normalized out; `true` = applies Snapseed's measured flatter
    /// RAW base before the style LUT and disables Apple Local Tone Mapping on RAWs).
    var rawBase: Bool? = nil
}

/// Loads and indexes compact binary 3D LUT packs (`SnapseedLUTs.bin`) bundled in the app.
///
/// Pack format (raw RFC 1951 deflate via `NSData.decompressed(using: .zlib)`):
/// - 4-byte ASCII magic `"PSLT"`
/// - `UInt16` LE version (`1`), `UInt16` LE dimension `N` (`17`), `UInt16` LE entry count `M`
/// - `M` entries: `UInt8 idLen`, UTF-8 `id`, `N*N*N*3` `UInt8` sRGB bytes in `CIColorCube`
///   order (`b` outer, `g` middle, `r` inner: `((b * N + g) * N + r) * 3`).
enum ColorLUTLibrary {
    struct Entry: Equatable {
        let dimension: Int
        let rgbBytes: Data
    }

    private final class BundleAnchor {}
    private static let lock = NSLock()
    private static var loaded = false
    private static var entries: [String: Entry] = [:]

    /// Returns the stored LUT entry for `id`, lazily loading `SnapseedLUTs.bin` on first access.
    static func entry(for id: String) -> Entry? {
        lock.lock()
        if !loaded {
            loaded = true
            if let pack = loadBundledPack() {
                for (k, v) in pack where entries[k] == nil {
                    entries[k] = v
                }
            }
        }
        let result = entries[id]
        lock.unlock()
        return result
    }

    /// All loaded LUT identifiers (triggers lazy pack load).
    static var allIDs: Set<String> {
        _ = entry(for: "")
        lock.lock()
        let ids = Set(entries.keys)
        lock.unlock()
        return ids
    }

    /// Registers an in-memory LUT (used by unit tests and future `.cube` imports).
    static func register(id: String, dimension: Int, rgbBytes: Data) {
        guard dimension >= 2, rgbBytes.count == dimension * dimension * dimension * 3 else { return }
        lock.lock()
        entries[id] = Entry(dimension: dimension, rgbBytes: rgbBytes)
        lock.unlock()
        ColorLUTPipeline.clearCache(for: id)
    }

    /// Parses a compressed `"PSLT"` pack blob into `[id: Entry]`.
    static func parsePack(_ compressed: Data) -> [String: Entry]? {
        guard let raw = (try? (compressed as NSData).decompressed(using: .zlib)) as Data? else {
            return nil
        }
        return parseUncompressedPack(raw)
    }

    static func parseUncompressedPack(_ raw: Data) -> [String: Entry]? {
        guard raw.count >= 10 else { return nil }
        let bytes = [UInt8](raw)
        guard bytes[0] == 0x50, bytes[1] == 0x53, bytes[2] == 0x4C, bytes[3] == 0x54 else { // "PSLT"
            return nil
        }
        func u16(_ offset: Int) -> Int { Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8) }
        let version = u16(4)
        let dim = u16(6)
        let count = u16(8)
        guard version == 1, dim >= 2, dim <= 64, count >= 0 else { return nil }

        let payloadLen = dim * dim * dim * 3
        var cursor = 10
        var out: [String: Entry] = [:]
        out.reserveCapacity(count)

        for _ in 0..<count {
            guard cursor < bytes.count else { return nil }
            let idLen = Int(bytes[cursor])
            cursor += 1
            guard idLen > 0, cursor + idLen + payloadLen <= bytes.count else { return nil }
            guard let id = String(bytes: bytes[cursor..<(cursor + idLen)], encoding: .utf8) else { return nil }
            cursor += idLen
            let rgb = raw.subdata(in: cursor..<(cursor + payloadLen))
            cursor += payloadLen
            out[id] = Entry(dimension: dim, rgbBytes: rgb)
        }
        return out
    }

    private static func loadBundledPack() -> [String: Entry]? {
        let bundles = [Bundle.main, Bundle(for: BundleAnchor.self)]
        for bundle in bundles {
            if let url = bundle.url(forResource: "SnapseedLUTs", withExtension: "bin"),
               let data = try? Data(contentsOf: url),
               let parsed = parsePack(data) {
                return parsed
            }
        }
        return nil
    }
}

/// Core Image renderer and lightweight LRU cache for `ColorLUTRecipe`.
enum ColorLUTPipeline {
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private struct CacheKey: Hashable {
        let id: String
        let strengthStep: Int
    }

    #if APP_EXTENSION
    private static let capacity = 4
    #else
    private static let capacity = 24
    #endif

    private static let lock = NSLock()
    private static var cache: [CacheKey: (dimension: Int, data: Data)] = [:]
    private static var order: [CacheKey] = []

    static func clearCaches() {
        lock.lock()
        cache.removeAll()
        order.removeAll()
        lock.unlock()
    }

    static func clearCache(for id: String) {
        lock.lock()
        order.removeAll { $0.id == id }
        for key in cache.keys where key.id == id {
            cache.removeValue(forKey: key)
        }
        lock.unlock()
    }

    /// Applies `recipe` to `image` (working linear sRGB) via a single GPU `CIColorCubeWithColorSpace`
    /// pass in sRGB space. Returns `image` unchanged if `strength <= 0` or the LUT id is missing.
    static func apply(_ image: CIImage, recipe: ColorLUTRecipe) -> CIImage {
        let s = min(max(recipe.strength, 0), 100)
        guard s > 0 else { return image }
        let step = Int(s.rounded())
        guard step > 0, let cube = cubeData(id: recipe.id, strengthStep: step) else { return image }
        return image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": cube.dimension,
            "inputCubeData": cube.data,
            "inputColorSpace": colorSpace,
        ])
    }

    /// Builds (or fetches from LRU cache) the Float32 RGBA `CIColorCube` buffer for `id`
    /// linearly blended with the identity cube by `strengthStep / 100`.
    static func cubeData(id: String, strengthStep: Int) -> (dimension: Int, data: Data)? {
        let key = CacheKey(id: id, strengthStep: strengthStep)
        lock.lock()
        if let hit = cache[key] {
            if let i = order.firstIndex(of: key) { order.remove(at: i) }
            order.append(key)
            lock.unlock()
            return hit
        }
        lock.unlock()

        guard let entry = ColorLUTLibrary.entry(for: id) else { return nil }
        let data = buildCube(entry: entry, strength: Float(strengthStep) / 100)

        lock.lock()
        if cache[key] == nil { order.append(key) }
        cache[key] = (entry.dimension, data)
        while order.count > capacity {
            cache.removeValue(forKey: order.removeFirst())
        }
        lock.unlock()
        return (entry.dimension, data)
    }

    private static func buildCube(entry: ColorLUTLibrary.Entry, strength: Float) -> Data {
        let n = entry.dimension
        let invN1: Float = 1 / Float(n - 1)
        let inv255: Float = 1 / 255
        let oneMinusS = 1 - strength
        var floats = [Float](repeating: 1, count: n * n * n * 4)

        entry.rgbBytes.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var srcIdx = 0
            var dstIdx = 0
            for b in 0..<n {
                let ib = Float(b) * invN1 * oneMinusS
                for g in 0..<n {
                    let ig = Float(g) * invN1 * oneMinusS
                    for r in 0..<n {
                        let ir = Float(r) * invN1 * oneMinusS
                        floats[dstIdx]     = ir + Float(src[srcIdx])     * inv255 * strength
                        floats[dstIdx + 1] = ig + Float(src[srcIdx + 1]) * inv255 * strength
                        floats[dstIdx + 2] = ib + Float(src[srcIdx + 2]) * inv255 * strength
                        floats[dstIdx + 3] = 1
                        srcIdx += 3
                        dstIdx += 4
                    }
                }
            }
        }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
