import XCTest
@testable import PointAndShoot

/// Exposure warnings: the live video's blown/crushed shares, the badge's hysteresis, and the
/// RAW's own clipped share counted against its white level.
final class ExposureCheckTests: XCTestCase {
    private func rgba(_ pixels: [(UInt8, UInt8, UInt8)]) -> [UInt8] {
        pixels.flatMap { [$0.0, $0.1, $0.2, 255] }
    }

    func testLiveStatsCountBlownChannelsAndCrushedLuma() {
        // One pixel with only red at white (still blown: any channel), one near-black, two mid.
        let bytes = rgba([(255, 120, 90), (3, 4, 2), (128, 128, 128), (200, 180, 160)])
        let s = bytes.withUnsafeBufferPointer { LiveExposureStats.measure(rgba: $0, pixels: 4) }
        XCTAssertEqual(s.clipped, 0.25, accuracy: 1e-9)
        XCTAssertEqual(s.crushed, 0.25, accuracy: 1e-9)
        let empty = [UInt8]().withUnsafeBufferPointer { LiveExposureStats.measure(rgba: $0, pixels: 0) }
        XCTAssertEqual(empty, LiveExposureStats())
    }

    func testBadgeHasHysteresis() {
        var w = ExposureWarning()
        w = w.next(LiveExposureStats(clipped: 0.015, crushed: 0.4))
        XCTAssertTrue(w.isEmpty, "below both thresholds to enter")
        w = w.next(LiveExposureStats(clipped: 0.03, crushed: 0.5))
        XCTAssertTrue(w.over); XCTAssertTrue(w.under)
        // Between leave and enter: stays on.
        w = w.next(LiveExposureStats(clipped: 0.015, crushed: 0.4))
        XCTAssertTrue(w.over); XCTAssertTrue(w.under)
        w = w.next(LiveExposureStats(clipped: 0.005, crushed: 0.2))
        XCTAssertTrue(w.isEmpty)
    }

    /// A synthetic mosaic: black 528, white 4095; a quarter of the frame's cells has one
    /// sample at white, the rest sits 4 stops under clipping.
    func testBayerClippedShareAndMiddle() throws {
        let width = 64, height = 64
        let black = 528.0, white = 4095.0
        let clip = RawExposureCheck.clipFraction * (white - black)
        let mid = UInt16(black + clip / 16)
        var samples = [UInt16](repeating: mid, count: width * height)
        for y in stride(from: 0, to: height / 2, by: 2) {
            for x in stride(from: 0, to: width / 2, by: 2) { samples[y * width + x + 1] = UInt16(white) }
        }
        let check = try XCTUnwrap(samples.withUnsafeBytes {
            RawExposureCheck.measureBayer($0.baseAddress!, width: width, height: height, rowBytes: width * 2,
                                          black: black, white: white, step: 1)
        })
        XCTAssertEqual(check.clipped, 0.25, accuracy: 1e-9)
        XCTAssertEqual(check.medianStopsUnder, 4, accuracy: 0.01)
        XCTAssertEqual(check.maxSample, white)
        XCTAssertTrue(check.flagsClipped)
        XCTAssertFalse(check.flagsDark)
    }

    func testBayerDarkFrame() throws {
        let width = 32, height = 32
        // 8 stops under clipping everywhere.
        let level = UInt16(64 + (RawExposureCheck.clipFraction * (16_383.0 - 64)) / 256)
        let samples = [UInt16](repeating: level, count: width * height)
        let check = try XCTUnwrap(samples.withUnsafeBytes {
            RawExposureCheck.measureBayer($0.baseAddress!, width: width, height: height, rowBytes: width * 2,
                                          black: 64, white: 16_383)
        })
        XCTAssertEqual(check.clipped, 0)
        XCTAssertEqual(check.medianStopsUnder, 8, accuracy: 0.02)
        XCTAssertTrue(check.flagsDark)
        // At black itself the stops are finite.
        let atBlack = [UInt16](repeating: 64, count: width * height)
        let c2 = try XCTUnwrap(atBlack.withUnsafeBytes {
            RawExposureCheck.measureBayer($0.baseAddress!, width: width, height: height, rowBytes: width * 2,
                                          black: 64, white: 16_383)
        })
        XCTAssertTrue(c2.medianStopsUnder.isFinite)
    }

    func testLinearRGBA16() throws {
        let width = 16, height = 16
        var px = [UInt16](repeating: 8_000, count: width * height * 4)
        // Half the rows have a blown blue channel.
        for y in 0..<(height / 2) { for x in 0..<width { px[(y * width + x) * 4 + 2] = 65_535 } }
        let check = try XCTUnwrap(px.withUnsafeBytes {
            RawExposureCheck.measureRGBA16($0.baseAddress!, width: width, height: height, rowBytes: width * 8,
                                           black: 0, white: 65_535, step: 1)
        })
        XCTAssertEqual(check.clipped, 0.5, accuracy: 1e-9)
    }

    /// Older shot.json files have no check and show nothing; new ones round-trip.
    func testShotKeepsItsCheck() throws {
        let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","kind":"bayerRAW","original":"original.dng"}"#
        let shot = try JSONDecoder().decode(Shot.self, from: Data(old.utf8))
        XCTAssertNil(shot.rawClipped)
        XCTAssertNil(shot.exposureNote.clipped)
        XCTAssertFalse(shot.exposureNote.dark)

        var s = shot
        s.rawClipped = 0.034
        s.rawStopsUnder = 7
        let back = try JSONDecoder().decode(Shot.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.rawClipped, 0.034)
        XCTAssertEqual(back.exposureNote.clipped, "3.4% clipped")
        XCTAssertTrue(back.exposureNote.dark)
        s.rawClipped = 0.004
        XCTAssertNil(s.exposureNote.clipped, "specular highlights alone aren't flagged")
        s.rawClipped = 0.21
        XCTAssertEqual(s.exposureNote.clipped, "21% clipped")
    }
}
