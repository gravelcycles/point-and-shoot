import XCTest
@testable import PointAndShoot

/// The battery log's feature list (the owner: "i think stacked or maybe the exposure hold and
/// flash kills my battery"): each line says what was running.
@MainActor
final class EnergyLogTests: XCTestCase {
    func testDescribeNamesWhatsRunning() {
        var s = CameraSettings()
        s.allLenses = true
        s.rawStack = true
        s.rawStackFrames = 16
        s.exposureWarnings = true
        s.saveLocation = false
        let line = EnergyLog.describe(s, sessionRunning: true)
        XCTAssertTrue(line.hasPrefix("camera on"))
        XCTAssertTrue(line.contains("all lenses"))
        XCTAssertTrue(line.contains("stacked RAW ×16"))
        XCTAssertTrue(line.contains("exposure warnings"))
        XCTAssertFalse(line.contains("GPS"))
        s.allLenses = false
        XCTAssertFalse(EnergyLog.describe(s, sessionRunning: false).contains("all lenses"))
        XCTAssertTrue(EnergyLog.describe(s, sessionRunning: false).hasPrefix("camera paused"))
    }
}
