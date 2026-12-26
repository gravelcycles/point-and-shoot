import CoreImage
import XCTest
@testable import PointAndShoot

final class ColorLUTTests: XCTestCase {
    private let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private func renderPatch(r: CGFloat, g: CGFloat, b: CGFloat, recipe: EditRecipe) -> [Float] {
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        // CIImage(color: CIColor(..., colorSpace: sRGB)) already carries sRGB into Core Image's
        // linear working space; matching again would apply sRGB->linear twice.
        let src = CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1, colorSpace: sRGB)!)
            .cropped(to: rect)
        let out = EditPipeline.apply(recipe, to: src, developedFromRAW: false)
        var buf = [Float](repeating: 0, count: 16 * 16 * 4)
        EditPipeline.context.render(out, toBitmap: &buf, rowBytes: 16 * 16, bounds: rect,
                                    format: .RGBAf, colorSpace: sRGB)
        return [buf[0], buf[1], buf[2]]
    }

    func testPackRoundTripAndPipelineBlending() throws {
        // Build a synthetic 2x2x2 "swap R and B" LUT in CIColorCube order (b outer, g mid, r inner)
        let n = 2
        var rgb = Data()
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    rgb.append(UInt8(b * 255))
                    rgb.append(UInt8(g * 255))
                    rgb.append(UInt8(r * 255))
                }
            }
        }
        ColorLUTLibrary.register(id: "test_swap_rb", dimension: n, rgbBytes: rgb)

        // Strength 0 = exact identity
        var r0 = EditRecipe()
        r0.lut = ColorLUTRecipe(id: "test_swap_rb", strength: 0)
        let p0 = renderPatch(r: 0.8, g: 0.3, b: 0.2, recipe: r0)
        XCTAssertEqual(p0[0], 0.8, accuracy: 0.01)
        XCTAssertEqual(p0[1], 0.3, accuracy: 0.01)
        XCTAssertEqual(p0[2], 0.2, accuracy: 0.01)

        // Strength 100 = exact R<->B swap
        var r100 = EditRecipe()
        r100.lut = ColorLUTRecipe(id: "test_swap_rb", strength: 100)
        let p100 = renderPatch(r: 0.8, g: 0.3, b: 0.2, recipe: r100)
        XCTAssertEqual(p100[0], 0.2, accuracy: 0.01)
        XCTAssertEqual(p100[1], 0.3, accuracy: 0.01)
        XCTAssertEqual(p100[2], 0.8, accuracy: 0.01)

        // Strength 50 = exact 50/50 linear sRGB blend
        var r50 = EditRecipe()
        r50.lut = ColorLUTRecipe(id: "test_swap_rb", strength: 50)
        let p50 = renderPatch(r: 0.8, g: 0.3, b: 0.2, recipe: r50)
        XCTAssertEqual(p50[0], 0.5, accuracy: 0.015)
        XCTAssertEqual(p50[1], 0.3, accuracy: 0.015)
        XCTAssertEqual(p50[2], 0.5, accuracy: 0.015)
    }

    func testBundledSnapseedPackCoversEveryLUTLook() throws {
        let lutLooks = Look.all.filter { $0.recipe.lut != nil }
        XCTAssertGreaterThanOrEqual(lutLooks.count, 80, "All Snapseed film styles and looks should be bundled")
        for look in lutLooks {
            let lut = try XCTUnwrap(look.recipe.lut)
            let entry = ColorLUTLibrary.entry(for: lut.id)
            XCTAssertNotNil(entry, "Missing bundled LUT data for look '\(look.id)' (lut id '\(lut.id)')")
            XCTAssertEqual(entry?.dimension, 17, "Expected 17^3 cube for \(lut.id)")
        }
        // Spot-check that KP1 renders visibly different from identity and round-trips through JSON
        let kp1 = try XCTUnwrap(Look.named("snap_kp1"))
        let base = renderPatch(r: 0.65, g: 0.48, b: 0.36, recipe: EditRecipe())
        var rec = kp1.recipe
        rec.grain = 0
        let graded = renderPatch(r: 0.65, g: 0.48, b: 0.36, recipe: rec)
        let diff = abs(base[0] - graded[0]) + abs(base[1] - graded[1]) + abs(base[2] - graded[2])
        XCTAssertGreaterThan(diff, 0.01, "KP1 LUT should visibly grade skin tone")

        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(rec)))
        XCTAssertEqual(decoded.lut, rec.lut)
        XCTAssertNil(EditRecipe().lut)
    }

    func testStartingGradeKeepsGrainForSnapseedLUTLooks() {
        var s = CameraSettings()
        s.captureLook = "snap_kp1"
        let g = s.startingGrade
        XCTAssertNotNil(g?.lut)
        XCTAssertGreaterThan(g?.grain ?? 0, 0, "Snapseed film LUT look should keep its grain")
        XCTAssertGreaterThan(g?.grainTextureValue ?? 0, 0, "Snapseed film LUT look should keep its grain texture")
    }
}
