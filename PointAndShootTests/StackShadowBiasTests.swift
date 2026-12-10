import CoreImage
import XCTest
@testable import PointAndShoot

/// A Protect-highlights stack's frames sit k stops under; the DNG's baseline brings them
/// back, but CIRAWFilter's shadow bias (a black offset in sensor units) doesn't scale with
/// it, so the develop divides it by 2^k (`EditPipeline.readDefaults`). Measured on the
/// owner's iPhone 12 Pro Bayer DNGs: the same samples labelled 2 stops under crushed
/// everything below ~0.1 developed to black (blue negative in 32% of the frame); with the
/// bias ÷ 4 they matched the plain frame within ~1–3% at every level.
final class StackShadowBiasTests: XCTestCase {

    func testBiasFollowsTheFramesDown() {
        XCTAssertEqual(EditPipeline.shadowBias(camera: 16, stops: 2), 4, accuracy: 1e-6)
        XCTAssertEqual(EditPipeline.shadowBias(camera: 13.7465, stops: 1), 6.87325, accuracy: 1e-4)
        XCTAssertEqual(EditPipeline.shadowBias(camera: 16, stops: 1.5), 16 / Float(pow(2, 1.5)), accuracy: 1e-5)
    }

    func testNoCompensationLeavesTheCamerasBias() {
        XCTAssertEqual(EditPipeline.shadowBias(camera: 16, stops: 0), 16)
        XCTAssertEqual(EditPipeline.shadowBias(camera: 16, stops: -2), 16)
        XCTAssertEqual(EditPipeline.shadowBias(camera: 16, stops: .nan), 16)
        XCTAssertEqual(EditPipeline.shadowBias(camera: 0, stops: 2), 0)    // ProRAW
    }

    func testConfigureAppliesTheDefaultsBias() throws {
        // The simulator can't decode RAW pixels, but may still open the filter.
        guard let raw = CIRAWFilter(imageData: TestDNG.make(width: 64, height: 48, bayer: true),
                                    identifierHint: "com.adobe.raw-image") else {
            throw XCTSkip("no RAW filter here")
        }
        var d = EditPipeline.readDefaults(raw, shadowBiasStops: 2)
        XCTAssertEqual(d.shadowBias, EditPipeline.shadowBias(camera: raw.shadowBias, stops: 2), accuracy: 1e-6)
        d.shadowBias = 3.5
        EditPipeline.configure(raw, recipe: EditRecipe(), defaults: d)
        XCTAssertEqual(raw.shadowBias, 3.5, accuracy: 1e-6)
    }

    // MARK: Records

    func testShotRecordCarriesIt() throws {
        var shot = Shot(kind: .bayerRAW, original: "original.dng")
        shot.stackUnderexposure = 2
        shot.shadowBiasStops = 2
        let back = try JSONDecoder().decode(Shot.self, from: JSONEncoder().encode(shot))
        XCTAssertEqual(back.shadowBiasStops, 2)
        // Stacks saved before the fix have none: their develop keeps the camera's bias.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(shot)) as? [String: Any])
        object.removeValue(forKey: "shadowBiasStops")
        let older = try JSONDecoder().decode(Shot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.shadowBiasStops)
        XCTAssertEqual(older.stackUnderexposure, 2)
        object["shadowBiasStops"] = "two"
        XCTAssertNil(try JSONDecoder().decode(Shot.self, from: JSONSerialization.data(withJSONObject: object)).shadowBiasStops)
    }
}
