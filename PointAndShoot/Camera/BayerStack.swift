import Foundation

/// Merges a burst of Bayer RAW frames of one exposure into one cleaner mosaic, the way
/// burst-photography pipelines do (Hasinoff et al., "Burst photography for high dynamic
/// range and low-light imaging on mobile cameras", 2016), written from the paper:
///
/// 1. **Align** each frame to the first (the reference) on a 2×2-binned grey copy of the
///    mosaic: a coarse-to-fine tile search over a 4-level pyramid (16×16 tiles, L1 cost,
///    ±8 px at the coarsest level, ±2 below). Offsets are whole grey pixels = even mosaic
///    pixels, so the colour filter pattern lines up without any resampling.
/// 2. **Merge** in overlapping 32×32 mosaic tiles (stride 16, a sin² window that sums to
///    exactly 1), each frame's tile weighted by how well it matches the reference: a tile
///    that differs by about what noise explains counts fully; one that differs by much more
///    (something moved, or the alignment failed) is faded out. The noise level is learned
///    per frame from the frame itself (the median tile).
///
/// The reference always counts fully, so where nothing else matches the result is simply
/// the first frame. Noise falls by about √N where frames agree: 4 frames ≈ 1 stop, 8 ≈ 1½.
/// Pure Swift on the CPU (unit-tested on synthetic bursts in the simulator).
final class BayerStack {
    let width: Int
    let height: Int
    let black: Float
    let white: Float

    /// Mosaic tile (merge) and grey tile (alignment) sizes.
    static let mergeTile = 32
    static let alignTile = 16

    struct FrameReport: Equatable {
        /// Median alignment offset, mosaic pixels.
        var medianShift: Double
        /// Mean merge weight over tiles (1 = every tile used fully).
        var meanWeight: Double
    }

    private var acc: [Float]
    private var weights: [Float]
    private let refGrey: [[Float]]          // pyramid, level 0 = 2×2-binned mosaic
    private let greyDims: [(w: Int, h: Int)]
    private let window: [Float]
    private(set) var frameCount = 1
    private(set) var reports: [FrameReport] = []

    /// `reference` is row-major with `rowStride` samples a row (≥ width).
    init?(reference: UnsafeBufferPointer<UInt16>, width: Int, height: Int, rowStride: Int,
          black: Float, white: Float) {
        guard width >= 64, height >= 64, width % 2 == 0, height % 2 == 0, rowStride >= width,
              reference.count >= rowStride * (height - 1) + width, white > black else { return nil }
        self.width = width
        self.height = height
        self.black = black
        self.white = white
        var acc = [Float](repeating: 0, count: width * height)
        acc.withUnsafeMutableBufferPointer { a in
            for y in 0..<height {
                let src = y * rowStride, dst = y * width
                for x in 0..<width { a[dst + x] = Float(reference[src + x]) }
            }
        }
        self.acc = acc
        // The windows of every pixel sum to exactly 1, so the reference starts at weight 1.
        self.weights = [Float](repeating: 1, count: width * height)
        let (pyramid, dims) = Self.pyramid(acc, width: width, height: height)
        self.refGrey = pyramid
        self.greyDims = dims
        let t = Self.mergeTile
        self.window = (0..<t).map { i in
            let s = sin(Float.pi * (Float(i) + 0.5) / Float(t))
            return s * s
        }
    }

    // MARK: - Adding frames

    /// Aligns `frame` (same layout as the reference) and merges it in.
    @discardableResult
    func add(_ frame: UnsafeBufferPointer<UInt16>, rowStride: Int) -> FrameReport? {
        guard rowStride >= width, frame.count >= rowStride * (height - 1) + width else { return nil }
        var mosaic = [Float](repeating: 0, count: width * height)
        mosaic.withUnsafeMutableBufferPointer { m in
            for y in 0..<height {
                let src = y * rowStride, dst = y * width
                for x in 0..<width { m[dst + x] = Float(frame[src + x]) }
            }
        }
        let (pyramid, _) = Self.pyramid(mosaic, width: width, height: height)
        let offsets = align(pyramid)
        let report = merge(mosaic, grey: pyramid[0], offsets: offsets)
        frameCount += 1
        reports.append(report)
        return report
    }

    /// The merged mosaic in the frames' own units (black and white unchanged).
    func result() -> [Float] {
        var out = [Float](repeating: 0, count: width * height)
        out.withUnsafeMutableBufferPointer { o in
            acc.withUnsafeBufferPointer { a in
                weights.withUnsafeBufferPointer { w in
                    for i in 0..<o.count { o[i] = w[i] > 0 ? a[i] / w[i] : a[i] }
                }
            }
        }
        return out
    }

    /// The result as 16-bit samples, multiplied by `scale` (to keep the extra precision the
    /// average earned; the DNG's black and white levels must be scaled to match).
    func result16(scale: Float = 1) -> [UInt16] {
        let r = result()
        return r.map { UInt16(max(0, min(65_535, ($0 * scale).rounded()))) }
    }

    // MARK: - Pyramid

    /// Level 0: the mosaic binned 2×2 (one grey per CFA cell); each next level halves it.
    static func pyramid(_ mosaic: [Float], width: Int, height: Int) -> ([[Float]], [(w: Int, h: Int)]) {
        var levels: [[Float]] = [bin2x2(mosaic, width: width, height: height)]
        var dims: [(w: Int, h: Int)] = [(width / 2, height / 2)]
        while levels.count < 4 {
            let (pw, ph) = dims[dims.count - 1]
            let w = pw / 2, h = ph / 2
            guard w >= alignTile * 2, h >= alignTile * 2 else { break }
            levels.append(bin2x2(levels[levels.count - 1], width: pw, height: ph))
            dims.append((w, h))
        }
        return (levels, dims)
    }

    /// Averages each 2×2 block (spelled out step by step: one long expression here took
    /// newer compilers longer than they allow to type-check).
    static func bin2x2(_ source: [Float], width: Int, height: Int) -> [Float] {
        let w = width / 2, h = height / 2
        var out = [Float](repeating: 0, count: w * h)
        source.withUnsafeBufferPointer { (src: UnsafeBufferPointer<Float>) -> Void in
            out.withUnsafeMutableBufferPointer { (dst: inout UnsafeMutableBufferPointer<Float>) -> Void in
                for y in 0..<h {
                    let r0: Int = 2 * y * width
                    let r1: Int = r0 + width
                    for x in 0..<w {
                        let c: Int = 2 * x
                        var sum: Float = src[r0 + c]
                        sum += src[r0 + c + 1]
                        sum += src[r1 + c]
                        sum += src[r1 + c + 1]
                        dst[y * w + x] = 0.25 * sum
                    }
                }
            }
        }
        return out
    }

    // MARK: - Alignment

    struct Offset: Equatable { var dx: Int; var dy: Int }

    /// One offset per level-0 alignment tile (grey pixels): where the tile's content sits
    /// in the frame relative to the reference.
    private func align(_ frame: [[Float]]) -> [Offset] {
        let t = Self.alignTile
        var previous: [Offset] = []
        var prevTiles = (x: 0, y: 0)
        for level in stride(from: greyDims.count - 1, through: 0, by: -1) {
            let (w, h) = greyDims[level]
            let tx = (w + t - 1) / t, ty = (h + t - 1) / t
            let radius = level == greyDims.count - 1 ? 8 : 2
            var offsets = [Offset](repeating: Offset(dx: 0, dy: 0), count: tx * ty)
            refGrey[level].withUnsafeBufferPointer { ref in
                frame[level].withUnsafeBufferPointer { alt in
                    for j in 0..<ty {
                        for i in 0..<tx {
                            var start = Offset(dx: 0, dy: 0)
                            if !previous.isEmpty {
                                // The coarser level's tile covering this one, offset doubled.
                                let pi = min(i / 2, prevTiles.x - 1), pj = min(j / 2, prevTiles.y - 1)
                                let p = previous[pj * prevTiles.x + pi]
                                start = Offset(dx: p.dx * 2, dy: p.dy * 2)
                            }
                            offsets[j * tx + i] = Self.searchTile(ref: ref, alt: alt, w: w, h: h,
                                                                  x0: i * t, y0: j * t, size: t,
                                                                  start: start, radius: radius)
                        }
                    }
                }
            }
            previous = offsets
            prevTiles = (tx, ty)
        }
        return previous
    }

    /// The offset (within `radius` of `start`) with the lowest mean absolute difference.
    private static func searchTile(ref: UnsafeBufferPointer<Float>, alt: UnsafeBufferPointer<Float>,
                                   w: Int, h: Int, x0: Int, y0: Int, size: Int,
                                   start: Offset, radius: Int) -> Offset {
        let x1 = min(x0 + size, w), y1 = min(y0 + size, h)
        var best = start
        var bestCost = Float.infinity
        for dy in (start.dy - radius)...(start.dy + radius) {
            for dx in (start.dx - radius)...(start.dx + radius) {
                // Only the part of the tile whose shifted position is inside the frame.
                let xa = max(x0, -dx), xb = min(x1, w - dx)
                let ya = max(y0, -dy), yb = min(y1, h - dy)
                guard xb - xa >= size / 2, yb - ya >= size / 2 else { continue }
                var sum: Float = 0
                for y in ya..<yb {
                    let r = y * w, a = (y + dy) * w + dx
                    for x in xa..<xb { sum += abs(ref[r + x] - alt[a + x]) }
                }
                let cost = sum / Float((xb - xa) * (yb - ya))
                // Ties go to the smaller move.
                if cost < bestCost || (cost == bestCost && abs(dx) + abs(dy) < abs(best.dx) + abs(best.dy)) {
                    bestCost = cost
                    best = Offset(dx: dx, dy: dy)
                }
            }
        }
        return best
    }

    // MARK: - Merge

    private func merge(_ mosaic: [Float], grey: [Float], offsets: [Offset]) -> FrameReport {
        let t = Self.mergeTile, half = t / 2
        let at = Self.alignTile
        let (gw, gh) = greyDims[0]
        let atx = (gw + at - 1) / at, aty = (gh + at - 1) / at
        // Merge tiles start half a tile before the frame so every pixel sees two per axis.
        let mtx = (width + half - 1) / half + 1
        let mty = (height + half - 1) / half + 1

        struct Tile { var ox: Int; var oy: Int; var off: Offset; var distance: Float; var signal: Float }
        var tiles: [Tile] = []
        tiles.reserveCapacity(mtx * mty)

        // Pass 1: each tile's offset, how far it is from the reference, and its brightness.
        refGrey[0].withUnsafeBufferPointer { ref in
            grey.withUnsafeBufferPointer { alt in
                for j in 0..<mty {
                    for i in 0..<mtx {
                        let ox = i * half - half, oy = j * half - half
                        // The alignment tile under this tile's centre (grey pixels).
                        let cx = min(max((ox + half) / 2, 0), gw - 1), cy = min(max((oy + half) / 2, 0), gh - 1)
                        let off = offsets[min(cy / at, aty - 1) * atx + min(cx / at, atx - 1)]
                        let gx0 = max(ox / 2, 0, -off.dx), gx1 = min((ox + t) / 2, gw, gw - off.dx)
                        let gy0 = max(oy / 2, 0, -off.dy), gy1 = min((oy + t) / 2, gh, gh - off.dy)
                        var d: Float = 0, m: Float = 0
                        var n = 0
                        if gx1 > gx0 && gy1 > gy0 {
                            for y in gy0..<gy1 {
                                let r = y * gw, a = (y + off.dy) * gw + off.dx
                                for x in gx0..<gx1 {
                                    d += abs(ref[r + x] - alt[a + x])
                                    m += ref[r + x]
                                }
                            }
                            n = (gx1 - gx0) * (gy1 - gy0)
                        }
                        tiles.append(Tile(ox: ox, oy: oy, off: off,
                                          distance: n > 0 ? d / Float(n) : .infinity,
                                          signal: n > 0 ? max(0, m / Float(n) - black) : 0))
                    }
                }
            }
        }

        // The noise this frame should show at each brightness: d ≈ k·√(signal + c), with k
        // the median over tiles (most tiles are static and aligned).
        let c = max(1, 0.002 * (white - black))
        var ratios = tiles.compactMap { $0.distance.isFinite ? $0.distance / sqrt($0.signal + c) : nil }
        ratios.sort()
        let k = ratios.isEmpty ? 0 : ratios[ratios.count / 2]

        // Pass 2: merge with weights from 1 (within 1.5× the expected noise) to 0 (3×).
        var weightSum: Double = 0
        var shifts: [Double] = []
        shifts.reserveCapacity(tiles.count)
        mosaic.withUnsafeBufferPointer { src in
            acc.withUnsafeMutableBufferPointer { a in
                weights.withUnsafeMutableBufferPointer { wsum in
                    window.withUnsafeBufferPointer { win in
                        for tile in tiles {
                            let expected = k * sqrt(tile.signal + c)
                            var w: Float = 0
                            if tile.distance.isFinite && expected > 0 {
                                w = min(1, max(0, (3 * expected - tile.distance) / (1.5 * expected)))
                            } else if tile.distance == 0 {
                                w = 1
                            }
                            weightSum += Double(w)
                            shifts.append(Double(abs(tile.off.dx) + abs(tile.off.dy)) * 2)
                            guard w > 0 else { continue }
                            let sx = tile.off.dx * 2, sy = tile.off.dy * 2   // even: CFA phase kept
                            let x0 = max(tile.ox, 0, -sx), x1 = min(tile.ox + t, width, width - sx)
                            let y0 = max(tile.oy, 0, -sy), y1 = min(tile.oy + t, height, height - sy)
                            guard x1 > x0 && y1 > y0 else { continue }
                            for y in y0..<y1 {
                                let wy = w * win[y - tile.oy]
                                let row = y * width, srow = (y + sy) * width + sx
                                for x in x0..<x1 {
                                    let ww = wy * win[x - tile.ox]
                                    a[row + x] += ww * src[srow + x]
                                    wsum[row + x] += ww
                                }
                            }
                        }
                    }
                }
            }
        }
        shifts.sort()
        return FrameReport(medianShift: shifts.isEmpty ? 0 : shifts[shifts.count / 2],
                           meanWeight: tiles.isEmpty ? 0 : weightSum / Double(tiles.count))
    }
}
