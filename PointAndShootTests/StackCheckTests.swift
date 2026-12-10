import XCTest
@testable import PointAndShoot

/// The merged stack is checked against the camera's frame 1 (`StackCheck`). On the phone,
/// stacks came out stops too bright and pale pink; these pin the fit and the correction.
final class StackCheckTests: XCTestCase {
    private func scene(_ n: Int = 4000) -> [Float] {
        var rng = SystemRandomNumberGenerator()
        return (0..<n).map { _ in Float.random(in: 0...0.8, using: &rng) }
    }

    func testMatchingMergeFitsSlopeOne() throws {
        let ref = scene()
        let fit = try XCTUnwrap(StackCheck.fit(reference: ref, candidate: ref))
        XCTAssertEqual(fit.slope, 1, accuracy: 1e-6)
        XCTAssertEqual(fit.offset, 0, accuracy: 1e-6)
        XCTAssertTrue(fit.isMatch)
        XCTAssertEqual(StackCheck.unitFactor(slope: fit.slope), 1)
    }

    func testFourTimesTooBrightIsFoundDespiteClipping() throws {
        let ref = scene()
        // The buffer in 14-bit units under a 12-bit white level: 4× and clipped at white.
        let bright = ref.map { min($0 * 4, 1) }
        let fit = try XCTUnwrap(StackCheck.fit(reference: ref, candidate: bright))
        XCTAssertEqual(fit.slope, 4, accuracy: 1e-3)
        XCTAssertFalse(fit.isMatch)
        XCTAssertEqual(StackCheck.unitFactor(slope: fit.slope), 4)
    }

    func testLiftedBlackStillReadsTheSlope() throws {
        let ref = scene()
        // 4× with the black level unscaled: a constant lift as well.
        let lifted = ref.map { min($0 * 4 + 0.03, 1) }
        let fit = try XCTUnwrap(StackCheck.fit(reference: ref, candidate: lifted))
        XCTAssertEqual(fit.slope, 4, accuracy: 1e-3)
        XCTAssertEqual(fit.offset, 0.03, accuracy: 1e-4)
        XCTAssertEqual(StackCheck.unitFactor(slope: fit.slope), 4)
    }

    func testTooDarkAndSmallDifferences() {
        XCTAssertEqual(StackCheck.unitFactor(slope: 0.26), 0.25, "Two stops dark: multiply back")
        XCTAssertEqual(StackCheck.unitFactor(slope: 1.3), 1, "Under half a stop: not a unit mix-up")
        XCTAssertEqual(StackCheck.unitFactor(slope: .nan), 1)
        XCTAssertEqual(StackCheck.unitFactor(slope: -2), 1)
    }

    func testTooFewLitPixelsGiveNoFit() {
        XCTAssertNil(StackCheck.fit(reference: [Float](repeating: 0, count: 5000), candidate: [Float](repeating: 0, count: 5000)))
        XCTAssertNil(StackCheck.fit(reference: [0.1, 0.2], candidate: [0.1]))
    }
}
