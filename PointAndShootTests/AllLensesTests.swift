import XCTest
@testable import PointAndShoot

/// All lenses at once: the pure decisions around constituent photo delivery.
final class AllLensesTests: XCTestCase {
    func testFormatsTryProRAWFirstThenProcessed() {
        XCTAssertEqual(AllLenses.formats(proRAW: true, hevc: true, failed: []), [.proRAW, .heif])
        XCTAssertEqual(AllLenses.formats(proRAW: false, hevc: true, failed: []), [.heif])
        XCTAssertEqual(AllLenses.formats(proRAW: true, hevc: false, failed: []), [.proRAW, .jpeg])
    }

    func testAFailedFormatIsSkippedUntilTheNextReconfigure() {
        XCTAssertEqual(AllLenses.formats(proRAW: true, hevc: true, failed: [.proRAW]), [.heif])
        XCTAssertEqual(AllLenses.formats(proRAW: true, hevc: true, failed: [.proRAW, .heif]), [])
    }

    func testMainCameraZoomOnTheVirtualDevice() {
        // Triple camera: the ultra wide owns 1.0, the main camera starts at 2.
        XCTAssertEqual(AllLenses.mainZoom(hasUltraWide: true, switchOvers: [2, 6]), 2)
        // Dual (wide + tele): the main camera is 1.0.
        XCTAssertEqual(AllLenses.mainZoom(hasUltraWide: false, switchOvers: [2]), 1)
        XCTAssertEqual(AllLenses.mainZoom(hasUltraWide: true, switchOvers: []), 2)
    }

    func testGroupDatesKeepLensOrder() {
        let base = Date(timeIntervalSince1970: 1_000)
        let d = AllLenses.captureDates(base: base, zooms: [2, 0.5, 1])
        XCTAssertEqual(d[0.5], base)
        XCTAssertLessThan(d[0.5]!, d[1]!)
        XCTAssertLessThan(d[1]!, d[2]!)
        XCTAssertLessThan(d[2]!.timeIntervalSince(base), 0.01)
    }

    func testShotRecordsItsGroup() throws {
        var shot = Shot(kind: .processed, original: "original.heic")
        let group = UUID()
        shot.groupID = group
        shot.groupZoom = 0.5
        let back = try JSONDecoder().decode(Shot.self, from: JSONEncoder().encode(shot))
        XCTAssertEqual(back.groupID, group)
        XCTAssertEqual(back.groupZoom, 0.5)
        let old = try JSONDecoder().decode(Shot.self, from: JSONEncoder().encode(Shot(kind: .proRAW, original: "original.dng")))
        XCTAssertNil(old.groupID)
        XCTAssertNil(old.groupZoom)
    }

    func testOffByDefault() {
        XCTAssertFalse(CameraSettings().allLenses)
    }

    /// The 0.5 photo was cropped to the 1× view at the main camera's zoom (the owner: ".5 only
    /// shows what appeared in the 1 viewfinder"): All lenses runs at the widest view, and the
    /// viewfinder outlines where the narrower lenses' photos land.
    func testWidestViewAndGuides() {
        XCTAssertEqual(AllLenses.viewZoom, 1)
        let g = AllLenses.guides(relativeZooms: [2, 0.5, 1, 1])
        XCTAssertEqual(g.map(\.zoom), [1, 2])
        XCTAssertEqual(g.map(\.fraction), [0.5, 0.25])
        XCTAssertTrue(AllLenses.guides(relativeZooms: [1]).isEmpty)
        XCTAssertTrue(AllLenses.guides(relativeZooms: []).isEmpty)
    }
}
