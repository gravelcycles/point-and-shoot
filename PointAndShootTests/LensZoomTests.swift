import XCTest
@testable import PointAndShoot

/// The lens picker labels lenses by zoom relative to the main lens (0.5, 1×, 2, 3), not mm.
final class LensZoomTests: XCTestCase {
    func testIPhoneLensesGetTheirFamiliarNumbers() {
        // (lens mm, main mm, label): 12 Pro, 12 Pro Max, 13–15 Pro, 15 Pro Max / 16 Pro.
        let cases: [(Int, Int, CGFloat)] = [
            (13, 26, 0.5), (26, 26, 1), (52, 26, 2), (65, 26, 2.5), (77, 26, 3),
            (13, 24, 0.5), (24, 24, 1), (48, 24, 2), (120, 24, 5),
            (14, 28, 0.5), (28, 28, 1),
        ]
        for (lens, main, expected) in cases {
            XCTAssertEqual(LensZoom.relative(focalLength: lens, mainFocalLength: main), expected,
                           "\(lens) mm on a \(main) mm main")
        }
    }

    func testOddFocalLengthsRoundToATenth() {
        XCTAssertEqual(LensZoom.relative(focalLength: 35, mainFocalLength: 24), 1.5)   // 1.46: within 12%
        XCTAssertEqual(LensZoom.relative(focalLength: 31, mainFocalLength: 24), 1.3)   // 1.29: not near 1 or 1.5
        XCTAssertEqual(LensZoom.relative(focalLength: 26, mainFocalLength: 0), 1, "no main lens: 1")
    }

    /// The owner: "when I'm zoomed into like 1.5, I want to be able to tap the 1.5 to go back
    /// to the 1x". The chip's device zoom is `lens.zoom` (1 on a physical lens, 2 on the
    /// main lens's 2× crop).
    func testTappingTheChosenChipResetsAPinch() {
        XCTAssertTrue(LensZoom.tapResets(zoomFactor: 1.5, lensZoom: 1))
        XCTAssertTrue(LensZoom.tapResets(zoomFactor: 2.5, lensZoom: 2))
        XCTAssertTrue(LensZoom.tapResets(zoomFactor: 1.04, lensZoom: 1))
        XCTAssertFalse(LensZoom.tapResets(zoomFactor: 1, lensZoom: 1), "already at the lens's zoom")
        XCTAssertFalse(LensZoom.tapResets(zoomFactor: 2.005, lensZoom: 2))
    }

    /// The owner: "when I am on 1x and zoom to 2x or more, auto switch to 2x lens". Lenses of
    /// an iPhone 12 Pro: 0.5, 1, 2.
    func testPinchMovesToTheLensForItsZoom() {
        let lenses: [CGFloat] = [0.5, 1, 2]
        func lens(_ zoom: CGFloat, from current: Int) -> CGFloat { lenses[LensZoom.lensIndex(for: zoom, lensZooms: lenses, current: current)] }
        // Up from 1×: the 1× crop until just past 2, then the telephoto.
        XCTAssertEqual(lens(1.5, from: 1), 1)
        XCTAssertEqual(lens(2.02, from: 1), 1, "resting at 2× doesn't flip lenses")
        XCTAssertEqual(lens(2.1, from: 1), 2)
        XCTAssertEqual(lens(6, from: 1), 2, "past the longest lens: its digital zoom")
        // Down from the telephoto: back to 1× as soon as it can't zoom out further.
        XCTAssertEqual(lens(2.02, from: 2), 2)
        XCTAssertEqual(lens(1.9, from: 2), 1)
        XCTAssertEqual(lens(0.9, from: 1), 0.5)
        XCTAssertEqual(lens(0.7, from: 2), 0.5, "a fast pinch can skip a lens")
        // Up from 0.5 skips straight to the right lens too.
        XCTAssertEqual(lens(3, from: 0), 2)
        // One lens (the front camera): always it.
        XCTAssertEqual(LensZoom.lensIndex(for: 3, lensZooms: [1], current: 0), 0)
        // Main lens with a 2× crop and a 5× telephoto (16 Pro): the crop at 2, the tele past 5.
        let pro: [CGFloat] = [0.5, 1, 2, 5]
        XCTAssertEqual(pro[LensZoom.lensIndex(for: 2.2, lensZooms: pro, current: 1)], 2)
        XCTAssertEqual(pro[LensZoom.lensIndex(for: 5.5, lensZooms: pro, current: 2)], 5)
    }

    /// After tapping "use 1× lens" because the subject is too close for the telephoto,
    /// pinching to adjust framing stays on the main lens instead of jumping straight back.
    func testCloseFocusOverrideStaysOffTelephotoOnPinch() {
        let pro: [CGFloat] = [0.5, 1, 2, 5]
        let cap: CGFloat = 5 - 0.001
        XCTAssertEqual(pro[LensZoom.lensIndex(for: 5.3, lensZooms: pro, current: 1, maxSwitchZoom: cap)], 2,
                       "stays on main glass (2× crop), not the 5× telephoto")
        XCTAssertEqual(pro[LensZoom.lensIndex(for: 6.0, lensZooms: pro, current: 2, maxSwitchZoom: cap)], 2)
        XCTAssertEqual(pro[LensZoom.lensIndex(for: 0.8, lensZooms: pro, current: 1, maxSwitchZoom: cap)], 0.5,
                       "pinching out still reaches the ultra wide")

        let tele2: [CGFloat] = [0.5, 1, 2]
        XCTAssertEqual(tele2[LensZoom.lensIndex(for: 2.5, lensZooms: tele2, current: 1, maxSwitchZoom: 2 - 0.001)], 1)
    }

    func testPinchRange() {
        XCTAssertEqual(LensZoom.clampPinch(0.2, lensZooms: [0.5, 1, 2]), 0.5)
        XCTAssertEqual(LensZoom.clampPinch(40, lensZooms: [0.5, 1, 2]), 10)
        XCTAssertEqual(LensZoom.clampPinch(40, lensZooms: [0.5, 1, 5]), 25)
        XCTAssertEqual(LensZoom.clampPinch(40, lensZooms: [1]), 10, "the front camera")
    }

    func testLabels() {
        XCTAssertEqual(LensZoom.label(0.5), "0.5")
        XCTAssertEqual(LensZoom.label(1), "1")
        XCTAssertEqual(LensZoom.label(2), "2")
        XCTAssertEqual(LensZoom.label(2.5), "2.5")
        XCTAssertEqual(LensZoom.label(1.43), "1.4")
        XCTAssertEqual(LensZoom.label(2.98), "3")
    }
}
