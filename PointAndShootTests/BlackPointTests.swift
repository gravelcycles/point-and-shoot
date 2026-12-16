import CoreImage
import XCTest
@testable import PointAndShoot

/// Black Point: Core Image's RAW black offset (`shadowBias`) as a grade control, so the look of
/// the first protected stacks (shadows crushed blue-first: darker, warmer, richer) works on
/// any RAW. Matched on the owner's scene: its ProRAW at Black Point ~50 against the stack.
final class BlackPointTests: XCTestCase {

    func testAddsToTheCamerasBias() {
        var d = RAWDefaults()
        d.shadowBias = 16
        var r = EditRecipe()
        XCTAssertEqual(EditPipeline.shadowBias(defaults: d, recipe: r), 16, "Off: the camera's own")
        r.rawBlackPointValue = 50
        XCTAssertEqual(EditPipeline.shadowBias(defaults: d, recipe: r), 66)
        r.rawBlackPointValue = 500
        XCTAssertEqual(EditPipeline.shadowBias(defaults: d, recipe: r), 116, "Clamped to the slider's range")
    }

    func testScaledLikeTheCamerasOnAProtectedStack() {
        // A stack shot 2 stops under: both offsets are quartered, so it looks like a normal frame.
        var d = RAWDefaults()
        d.shadowBias = EditPipeline.shadowBias(camera: 16, stops: 2)
        d.shadowBiasScale = EditPipeline.shadowBias(camera: 1, stops: 2)
        var r = EditRecipe()
        r.rawBlackPointValue = 40
        XCTAssertEqual(EditPipeline.shadowBias(defaults: d, recipe: r), 14, accuracy: 1e-5)
    }

    func testConfigureAppliesIt() throws {
        guard let raw = CIRAWFilter(imageData: TestDNG.make(width: 64, height: 48, bayer: true),
                                    identifierHint: "com.adobe.raw-image") else {
            throw XCTSkip("no RAW filter here")
        }
        let d = EditPipeline.readDefaults(raw)
        var r = EditRecipe()
        r.rawBlackPointValue = 30
        EditPipeline.configure(raw, recipe: r, defaults: d)
        XCTAssertEqual(raw.shadowBias, d.shadowBias + 30, accuracy: 1e-4)
    }

    func testZeroIsStoredAsNilAndOlderGradesDecode() throws {
        var r = try XCTUnwrap(Look.named("phromagraph")).recipe
        r.rawBlackPointValue = 0
        XCTAssertNil(r.rawBlackPoint)
        r.rawBlackPointValue = 50
        let data = try JSONEncoder().encode(r)
        XCTAssertEqual(EditRecipe.decodeSaved(data)?.rawBlackPoint, 50)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "rawBlackPoint")
        let older = try JSONSerialization.data(withJSONObject: object)
        XCTAssertNil(EditRecipe.decodeSaved(older)?.rawBlackPoint)
    }

    func testStaysThroughALookChange() throws {
        var r = try XCTUnwrap(Look.named("phromagraph")).recipe
        r.rawBlackPointValue = 50
        let moved = r.withLook(try XCTUnwrap(Look.named("noir")))
        XCTAssertEqual(moved.rawBlackPoint, 50)
    }

    func testIsAnOptionalControlWithHelp() {
        XCTAssertNotNil(Adjustment.catalog["rawBlack"])
        XCTAssertNotNil(EditorHelp.controls["rawBlack"])
        XCTAssertTrue(EditorExtra.allCases.contains(.blackPoint))
        XCTAssertFalse(EditorExtra.blackPoint.isFilm)
        XCTAssertEqual(EditorExtra.hidden("blackPoint"), [.blackPoint])
    }

    func testToneSubTabsPlaceBlackPointRightAfterContrast() {
        for isFilm in [false, true] {
            let ids = EditorView.toneSubTabs(isFilm: isFilm, hasRAW: true, hidden: [], advanced: true).map(\.id)
            XCTAssertEqual(Array(ids.prefix(4)), ["exposure", "contrast", "blackPoint", "shadowHighlight"],
                           "isFilm=\(isFilm)")
            if isFilm {
                XCTAssertEqual(ids, ["exposure", "contrast", "blackPoint", "shadowHighlight",
                                     "recovery", "toneCurve", "light", "sky",
                                     "whitesBlacks", "fade", "process"])
            } else {
                XCTAssertEqual(ids, ["exposure", "contrast", "blackPoint", "shadowHighlight",
                                     "toneCurve", "light", "sky", "whitesBlacks"])
            }
            // Essential mode (advanced: false) hides Whites/Blacks, Fade, and Push / Pull.
            let essential = EditorView.toneSubTabs(isFilm: isFilm, hasRAW: true, hidden: [], advanced: false).map(\.id)
            XCTAssertFalse(essential.contains("whitesBlacks"))
            XCTAssertFalse(essential.contains("fade"))
            XCTAssertFalse(essential.contains("process"))
            // Without RAW or when hidden, Black Point is absent and Contrast is followed by Shadow/Highlight.
            let noRAW = EditorView.toneSubTabs(isFilm: isFilm, hasRAW: false, hidden: []).map(\.id)
            XCTAssertFalse(noRAW.contains("blackPoint"))
            XCTAssertEqual(Array(noRAW.prefix(3)), ["exposure", "contrast", "shadowHighlight"])
            let hidden = EditorView.toneSubTabs(isFilm: isFilm, hasRAW: true, hidden: [.blackPoint]).map(\.id)
            XCTAssertFalse(hidden.contains("blackPoint"))
            XCTAssertEqual(Array(hidden.prefix(3)), ["exposure", "contrast", "shadowHighlight"])
        }
    }
}
