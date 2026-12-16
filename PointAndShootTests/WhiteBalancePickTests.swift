import XCTest
@testable import PointAndShoot

/// The WB eyedropper's gain math: a sampled grey turns neutral, AVFoundation's gain rules
/// hold, and bad samples are refused.
final class WhiteBalancePickTests: XCTestCase {
    func testWarmGreyGetsMoreBlueLessRed() {
        // Tungsten-ish: a grey reads warm under today's gains.
        let now = WhiteBalancePick.Gains(red: 2.0, green: 1.0, blue: 1.5)
        let c = WhiteBalancePick.corrected(now, r: 0.30, g: 0.20, b: 0.10, maxGain: 4)
        // Red × 2/3, blue × 2; green stays the smallest (1).
        XCTAssertEqual(c.red, 4.0 / 3.0, accuracy: 1e-5)
        XCTAssertEqual(c.green, 1, accuracy: 1e-5)
        XCTAssertEqual(c.blue, 3, accuracy: 1e-5)
    }

    /// When red ends up the smallest, everything is scaled so it's 1.
    func testSmallestGainIsOne() {
        let now = WhiteBalancePick.Gains(red: 1.2, green: 1.0, blue: 2.0)
        let c = WhiteBalancePick.corrected(now, r: 0.4, g: 0.2, b: 0.2, maxGain: 4)
        // Red 0.6 → scale by 1/0.6.
        XCTAssertEqual(c.red, 1, accuracy: 1e-5)
        XCTAssertEqual(c.green, 1 / 0.6, accuracy: 1e-4)
        XCTAssertEqual(c.blue, 2 / 0.6, accuracy: 1e-4)
    }

    func testGainsStayWithinTheDeviceRange() {
        let now = WhiteBalancePick.Gains(red: 3.5, green: 1, blue: 1)
        let c = WhiteBalancePick.corrected(now, r: 0.01, g: 0.2, b: 0.2, maxGain: 4)
        XCTAssertLessThanOrEqual(c.red, 4)
        XCTAssertGreaterThanOrEqual(c.green, 1)
        XCTAssertGreaterThanOrEqual(c.blue, 1)
    }

    func testNeutralSampleChangesNothing() {
        let now = WhiteBalancePick.Gains(red: 1.9, green: 1, blue: 1.6)
        XCTAssertEqual(WhiteBalancePick.corrected(now, r: 0.2, g: 0.2, b: 0.2, maxGain: 4), now)
        XCTAssertEqual(WhiteBalancePick.residual(r: 0.2, g: 0.2, b: 0.2), 0)
        XCTAssertEqual(WhiteBalancePick.residual(r: 0.22, g: 0.2, b: 0.19), 0.1, accuracy: 1e-9)
    }

    func testRefusesBlownAndDarkPatches() {
        XCTAssertEqual(WhiteBalancePick.problem(r: 0.95, g: 0.6, b: 0.5), .blown)
        XCTAssertEqual(WhiteBalancePick.problem(r: 0.005, g: 0.008, b: 0.006), .tooDark)
        XCTAssertNil(WhiteBalancePick.problem(r: 0.3, g: 0.25, b: 0.2))
    }

    func testPickedModeKeepsItsTemperature() {
        XCTAssertEqual(WhiteBalanceMode.picked(kelvin: 4150, tint: 6).kelvin, 4150)
        XCTAssertEqual(WhiteBalanceMode.kelvin(5600).kelvin, 5600)
        XCTAssertNil(WhiteBalanceMode.auto.kelvin)
    }
}
