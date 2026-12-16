import ImageIO
import XCTest
@testable import PointAndShoot

/// Stacked RAW on synthetic bursts: a textured scene, shaken by whole CFA cells between
/// frames, with sensor-like noise, and sometimes something moving through it.
final class BayerStackTests: XCTestCase {
    private let w = 256, h = 192
    private let black: Float = 64, white: Float = 16_383
    private let sigma: Float = 60

    /// Deterministic Gaussian noise (LCG + Box-Muller).
    private struct Noise {
        var state: UInt64
        mutating func uniform() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float((state >> 11) & 0xFFFFFF) / Float(0x1000000) + 1e-7
        }
        mutating func gaussian() -> Float {
            let u = uniform(), v = uniform()
            return sqrt(-2 * log(u)) * cos(2 * .pi * v)
        }
    }

    /// The clean scene at mosaic position (x, y), any integer (it extends past the frame).
    private func scene(_ x: Int, _ y: Int) -> Float {
        let fx = Float(x), fy = Float(y)
        let checker: Float = ((x >> 4) + (y >> 4)) & 1 == 0 ? 0 : 900
        let cfa: Float = (x & 1 == 0 && y & 1 == 0) ? 1.2 : (x & 1 == 1 && y & 1 == 1) ? 0.8 : 1
        return black + cfa * (2_000 + 900 * sin(fx * 0.13) * cos(fy * 0.09) + 500 * sin(fx * 0.031 + fy * 0.047) + checker)
    }

    /// A frame shifted by (dx, dy) mosaic pixels: its (x, y) shows the scene's (x - dx, y - dy).
    private func frame(dx: Int, dy: Int, seed: UInt64, square: (x: Int, y: Int)? = nil) -> [UInt16] {
        var n = Noise(state: seed)
        var out = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var v = scene(x - dx, y - dy)
                if let sq = square, x >= sq.x, x < sq.x + 24, y >= sq.y, y < sq.y + 24 { v += 3_000 }
                v += sigma * n.gaussian()
                out[y * w + x] = UInt16(max(0, min(65_535, v.rounded())))
            }
        }
        return out
    }

    private func makeStack(_ reference: [UInt16]) -> BayerStack {
        reference.withUnsafeBufferPointer {
            BayerStack(reference: $0, width: w, height: h, rowStride: w, black: black, white: white)!
        }
    }

    /// RMS error against the clean scene, away from the borders (shifted frames have no
    /// data to give there).
    private func rmsError(_ image: [Float], margin: Int = 20) -> Float {
        var sum: Double = 0
        var n = 0
        for y in margin..<(h - margin) {
            for x in margin..<(w - margin) {
                let d = Double(image[y * w + x] - scene(x, y))
                sum += d * d
                n += 1
            }
        }
        return Float(sqrt(sum / Double(n)))
    }

    func testFourShakenFramesHalveTheNoise() {
        let shifts = [(0, 0), (4, -2), (-6, 2), (2, 8)]
        let frames = shifts.enumerated().map { frame(dx: $1.0, dy: $1.1, seed: UInt64($0 + 1)) }
        let stack = makeStack(frames[0])
        let single = rmsError(stack.result())
        XCTAssertEqual(single, sigma, accuracy: sigma * 0.1, "the reference alone carries the sensor's noise")
        for (k, f) in frames.enumerated().dropFirst() {
            let report = f.withUnsafeBufferPointer { stack.add($0, rowStride: w) }
            let expected = Double(abs(shifts[k].0) + abs(shifts[k].1))
            XCTAssertEqual(report?.medianShift ?? -1, expected, accuracy: 0.01, "frame \(k) aligned")
            XCTAssertGreaterThan(report?.meanWeight ?? 0, 0.8, "frame \(k) mostly used")
        }
        XCTAssertEqual(stack.frameCount, 4)
        let merged = rmsError(stack.result())
        // √4 = 2 in theory; window seams and the odd rejected tile cost a little.
        XCTAssertLessThan(merged, sigma * 0.62, "4 frames: about half the noise (got \(merged) from \(single))")
    }

    func testEightFramesGoFurther() {
        let shifts = [(0, 0), (2, 0), (0, 2), (-2, -2), (4, 2), (-4, 0), (2, -4), (0, 6)]
        let frames = shifts.enumerated().map { frame(dx: $1.0, dy: $1.1, seed: UInt64(100 + $0)) }
        let stack = makeStack(frames[0])
        for f in frames.dropFirst() { _ = f.withUnsafeBufferPointer { stack.add($0, rowStride: w) } }
        let merged = rmsError(stack.result())
        XCTAssertLessThan(merged, sigma * 0.45, "8 frames: about 1/√8 of the noise (got \(merged))")
    }

    func testSomethingMovingDoesNotGhost() {
        // A bright square in each later frame, somewhere else every time; never in the reference.
        let squares = [(40, 40), (120, 60), (180, 120)]
        let reference = frame(dx: 0, dy: 0, seed: 7)
        let stack = makeStack(reference)
        for (k, sq) in squares.enumerated() {
            let f = frame(dx: 2 * (k + 1), dy: 0, seed: UInt64(8 + k), square: (sq.0 + 2 * (k + 1), sq.1))
            _ = f.withUnsafeBufferPointer { stack.add($0, rowStride: w) }
        }
        let merged = stack.result()
        for sq in squares {
            var err: Float = 0
            for y in sq.1..<(sq.1 + 24) {
                for x in sq.0..<(sq.0 + 24) { err += merged[y * w + x] - scene(x, y) }
            }
            err /= 24 * 24
            // A plain average would leave 3000 / 4 = 750 of the square behind.
            XCTAssertLessThan(abs(err), 120, "ghost of the square at \(sq): \(err)")
        }
    }

    func testIdenticalFramesChangeNothing() {
        let f = frame(dx: 0, dy: 0, seed: 3)
        let stack = makeStack(f)
        _ = f.withUnsafeBufferPointer { stack.add($0, rowStride: w) }
        let out = stack.result16()
        XCTAssertEqual(out, f)
    }

    func testScaledResultKeepsPrecision() {
        let f = frame(dx: 0, dy: 0, seed: 4)
        let stack = makeStack(f)
        let out = stack.result16(scale: 4)
        for i in stride(from: 0, to: f.count, by: 97) { XCTAssertEqual(Int(out[i]), Int(f[i]) * 4) }
    }

    func testRowStrideIsHonoured() {
        // Rows padded to 300 samples, as a pixel buffer's bytes-per-row can be.
        let f = frame(dx: 0, dy: 0, seed: 5)
        var padded = [UInt16](repeating: 9, count: 300 * h)
        for y in 0..<h { for x in 0..<w { padded[y * 300 + x] = f[y * w + x] } }
        let stack = padded.withUnsafeBufferPointer {
            BayerStack(reference: $0, width: w, height: h, rowStride: 300, black: black, white: white)!
        }
        _ = padded.withUnsafeBufferPointer { stack.add($0, rowStride: 300) }
        XCTAssertEqual(stack.result16(), f)
    }

    func testRefusesUnusableSizes() {
        let tiny = [UInt16](repeating: 0, count: 32 * 32)
        XCTAssertNil(tiny.withUnsafeBufferPointer {
            BayerStack(reference: $0, width: 32, height: 32, rowStride: 32, black: 0, white: 1)
        })
        let odd = [UInt16](repeating: 0, count: 129 * 128)
        XCTAssertNil(odd.withUnsafeBufferPointer {
            BayerStack(reference: $0, width: 129, height: 128, rowStride: 129, black: 0, white: 1)
        })
    }

    func testEffectiveFrames() {
        let r = [BayerStack.FrameReport(medianShift: 0, meanWeight: 1), .init(medianShift: 2, meanWeight: 0.5)]
        XCTAssertEqual(StackCaptureProcessor.effectiveFrames(r), 2.5, accuracy: 1e-9)
    }

    // MARK: - DNG

    private func u32(_ d: Data, _ o: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(d[d.startIndex + o + $1]) << (8 * UInt32($1)) }
    }

    private func u16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[d.startIndex + o]) | UInt16(d[d.startIndex + o + 1]) << 8
    }

    func testDNGPatchPutsTheNewMosaicIn() throws {
        let dng = TestDNG.make(width: 64, height: 48, bayer: true)
        let raw = try DNGPatcher.rawImage(in: dng)
        XCTAssertEqual(raw.width, 64)
        XCTAssertEqual(raw.height, 48)
        XCTAssertFalse(raw.tiled)

        let samples = (0..<(64 * 48)).map { UInt16(($0 * 37) & 0x3FFF) }
        let out = try DNGPatcher.replacingRaw(in: dng, samples: samples, width: 64, height: 48)
        let patched = try DNGPatcher.rawImage(in: out)
        XCTAssertEqual(patched.compression, 1)
        XCTAssertEqual(patched.bitsPerSample, 16)
        let offsetEntry = try XCTUnwrap(patched.entries[273])
        let start = Int(u32(out, offsetEntry.valueOffset))
        XCTAssertGreaterThanOrEqual(start, dng.count, "new samples go at the end")
        XCTAssertEqual(Int(u32(out, try XCTUnwrap(patched.entries[279]).valueOffset)), 64 * 48 * 2)
        for i in [0, 1, 64, 1000, 64 * 48 - 1] {
            XCTAssertEqual(u16(out, start + 2 * i), samples[i], "sample \(i)")
        }
        // Everything else ImageIO reads is unchanged.
        let before = try XCTUnwrap(CGImageSourceCreateWithData(dng as CFData, nil))
        let after = try XCTUnwrap(CGImageSourceCreateWithData(out as CFData, nil))
        let pb = CGImageSourceCopyPropertiesAtIndex(before, 0, nil) as? [String: Any]
        let pa = CGImageSourceCopyPropertiesAtIndex(after, 0, nil) as? [String: Any]
        XCTAssertEqual(pb?[kCGImagePropertyPixelWidth as String] as? Int, pa?[kCGImagePropertyPixelWidth as String] as? Int)
        XCTAssertEqual((pb?[kCGImagePropertyDNGDictionary as String] as? [String: Any])?.count,
                       (pa?[kCGImagePropertyDNGDictionary as String] as? [String: Any])?.count)
    }

    func testDNGPatchScalesTheLevels() throws {
        let dng = TestDNG.make(width: 64, height: 48, bayer: true)
        XCTAssertEqual(DNGPatcher.usableScale(in: dng, white: 65_535), 1, "no room above 65,535")
        XCTAssertEqual(DNGPatcher.usableScale(in: dng, white: 16_383), 4)
        XCTAssertEqual(DNGPatcher.usableScale(in: dng, white: 4_095), 4, "capped at 4")
        let out = try DNGPatcher.replacingRaw(in: dng, samples: .init(repeating: 1, count: 64 * 48),
                                              width: 64, height: 48, scale: 2)
        let white = try XCTUnwrap(DNGPatcher.rawImage(in: out).entries[50717])
        XCTAssertEqual(u32(out, white.valueOffset), 131_070)
    }

    func testLevelsComeFromTheRawImage() throws {
        let dng = TestDNG.make(width: 64, height: 48, bayer: true)
        let levels = try XCTUnwrap(DNGPatcher.levels(in: dng))
        XCTAssertEqual(levels.black, 0)
        XCTAssertEqual(levels.white, 65_535)
        XCTAssertEqual(DNGPatcher.linearizationCount(in: dng), 0)
        // No table: asking for the identity changes nothing else.
        let samples = [UInt16](repeating: 9, count: 64 * 48)
        XCTAssertEqual(try DNGPatcher.replacingRaw(in: dng, samples: samples, width: 64, height: 48, identityLinearization: true),
                       try DNGPatcher.replacingRaw(in: dng, samples: samples, width: 64, height: 48))
        XCTAssertNil(DNGPatcher.levels(in: TestDNG.make(width: 64, height: 48, bayer: false)), "no CFA image")
    }

    func testDNGPatchWorksOnASlice() throws {
        // Data sliced out of a bigger buffer has a non-zero startIndex.
        let dng = TestDNG.make(width: 64, height: 48, bayer: true)
        let slice = (Data([1, 2, 3]) + dng)[3...]
        let out = try DNGPatcher.replacingRaw(in: slice, samples: .init(repeating: 7, count: 64 * 48), width: 64, height: 48)
        XCTAssertEqual(out.startIndex, 0)
        XCTAssertEqual(try DNGPatcher.rawImage(in: out).compression, 1)
    }

    func testDNGPatchRefusesTheWrongSize() {
        let dng = TestDNG.make(width: 64, height: 48, bayer: true)
        XCTAssertThrowsError(try DNGPatcher.replacingRaw(in: dng, samples: .init(repeating: 0, count: 10), width: 2, height: 5))
        XCTAssertThrowsError(try DNGPatcher.rawImage(in: TestDNG.make(width: 64, height: 48, bayer: false)),
                             "a linear (ProRAW-like) DNG has no CFA image")
        XCTAssertThrowsError(try DNGPatcher.rawImage(in: Data("not a tiff".utf8)))
    }

    func testShotRecordsStackFrames() throws {
        var shot = Shot(kind: .bayerRAW, original: "original.dng")
        shot.stackFrames = 8
        let back = try JSONDecoder().decode(Shot.self, from: JSONEncoder().encode(shot))
        XCTAssertEqual(back.stackFrames, 8)
        let old = try JSONDecoder().decode(Shot.self, from: JSONEncoder().encode(Shot(kind: .bayerRAW, original: "original.dng")))
        XCTAssertNil(old.stackFrames)
    }
}
