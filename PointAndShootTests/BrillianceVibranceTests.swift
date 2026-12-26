import CoreImage
import XCTest
@testable import PointAndShoot

final class BrillianceVibranceTests: XCTestCase {
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Renders a 64×64 image to sRGB RGBA8 and returns the center pixel in 0…1.
    private func sampleCenter(_ image: CIImage) -> (r: Double, g: Double, b: Double) {
        let e = image.extent
        var px = [UInt8](repeating: 0, count: 4)
        EditPipeline.context.render(
            image, toBitmap: &px, rowBytes: 4,
            bounds: CGRect(x: e.midX.rounded(.down), y: e.midY.rounded(.down), width: 1, height: 1),
            format: .RGBA8, colorSpace: srgb)
        return (Double(px[0]) / 255, Double(px[1]) / 255, Double(px[2]) / 255)
    }

    private func solid(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, size: CGFloat = 64) -> CIImage {
        CIImage(color: CIColor(red: r, green: g, blue: b, colorSpace: srgb)!)
            .cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
    }

    private func luma(_ p: (r: Double, g: Double, b: Double)) -> Double {
        0.2126 * p.r + 0.7152 * p.g + 0.0722 * p.b
    }

    // MARK: Brilliance math & rendering

    func testBrillianceCurveAnchorsEndsAndStaysMonotonic() {
        for amount in stride(from: -1.0, through: 1.0, by: 0.25) {
            let pts = ExtraGrades.brillianceCurve(amount: amount)
            XCTAssertEqual(pts.count, 5)
            XCTAssertEqual(pts[0], CGPoint(x: 0, y: 0))
            XCTAssertEqual(pts[4], CGPoint(x: 1, y: 1))
            for i in 1..<pts.count {
                XCTAssertGreaterThan(pts[i].x, pts[i - 1].x, "x not monotonic at \(amount)")
                XCTAssertGreaterThan(pts[i].y, pts[i - 1].y, "y not monotonic at \(amount)")
            }
        }
        // Positive lifts midtones; negative lowers midtones; 0 is identity.
        XCTAssertEqual(ExtraGrades.brillianceCurve(amount: 0)[2].y, 0.5, accuracy: 1e-9)
        XCTAssertGreaterThan(ExtraGrades.brillianceCurve(amount: 1)[2].y, 0.54)
        XCTAssertLessThan(ExtraGrades.brillianceCurve(amount: -1)[2].y, 0.46)
    }

    func testBrillianceZeroIsExactIdentity() {
        let img = solid(0.32, 0.48, 0.61)
        var recipe = EditRecipe()
        let base = EditPipeline.apply(recipe, to: img, developedFromRAW: false)
        recipe.brillianceValue = 0
        let out = EditPipeline.apply(recipe, to: img, developedFromRAW: false)
        let a = sampleCenter(base), b = sampleCenter(out)
        XCTAssertEqual(a.r, b.r, accuracy: 1e-6)
        XCTAssertEqual(a.g, b.g, accuracy: 1e-6)
        XCTAssertEqual(a.b, b.b, accuracy: 1e-6)
    }

    func testPositiveBrillianceLiftsShadowsAndHoldsHighlights() {
        // Dark patch (sRGB 0.18) should lift significantly at +100.
        let shadow = solid(0.18, 0.18, 0.18)
        let baseShadow = luma(sampleCenter(EditPipeline.apply(EditRecipe(), to: shadow, developedFromRAW: false)))
        var plus = EditRecipe(); plus.brillianceValue = 100
        let liftedShadow = luma(sampleCenter(EditPipeline.apply(plus, to: shadow, developedFromRAW: false)))
        XCTAssertGreaterThan(liftedShadow - baseShadow, 0.08, "Brilliance +100 should lift dark shadows")

        // Bright highlight patch (sRGB 0.90) should be held back (not blown out).
        let bright = solid(0.90, 0.90, 0.90)
        let baseBright = luma(sampleCenter(EditPipeline.apply(EditRecipe(), to: bright, developedFromRAW: false)))
        let heldBright = luma(sampleCenter(EditPipeline.apply(plus, to: bright, developedFromRAW: false)))
        XCTAssertLessThanOrEqual(heldBright, baseBright + 0.01, "Brilliance +100 should hold highlights back")

        // Negative brilliance (-100) should deepen dark and midtone values.
        let mid = solid(0.45, 0.45, 0.45)
        let baseMid = luma(sampleCenter(EditPipeline.apply(EditRecipe(), to: mid, developedFromRAW: false)))
        var minus = EditRecipe(); minus.brillianceValue = -100
        let darkMid = luma(sampleCenter(EditPipeline.apply(minus, to: mid, developedFromRAW: false)))
        XCTAssertLessThan(darkMid, baseMid - 0.05, "Brilliance -100 should darken midtones")
    }

    func testBrillianceWorksOnFilmLooksAndRecipeRoundTrip() throws {
        // Zero is stored as nil so untouched recipes omit the key and older recipes decode fine.
        var r = EditRecipe()
        XCTAssertNil(r.brilliance)
        r.brillianceValue = 45
        XCTAssertEqual(r.brilliance, 45)
        let data = try JSONEncoder().encode(r)
        let decoded = EditRecipe.decodeSaved(data)
        XCTAssertEqual(decoded?.brillianceValue, 45)

        r.brillianceValue = 0
        XCTAssertNil(r.brilliance)

        // Older JSON without a `brilliance` key decodes cleanly with default 0.
        let legacyJSON = Data("{\"exposure\":10}".utf8)
        let legacy = EditRecipe.decodeSaved(legacyJSON)
        XCTAssertNotNil(legacy)
        XCTAssertEqual(legacy?.brillianceValue, 0)

        // Look change clears brilliance; pasting a grade carries it.
        var graded = EditRecipe(); graded.brillianceValue = 60
        let pasted = graded.look(appliedTo: EditRecipe())
        XCTAssertEqual(pasted.brillianceValue, 60)
        graded.resetTone()
        XCTAssertEqual(graded.brillianceValue, 0)

        // Film look responds to brilliance cleanly.
        let img = solid(0.22, 0.22, 0.22)
        var filmBase = EditRecipe().withLook(Look.named("print") ?? Look.all[1])
        filmBase.grain = 0
        let baseY = luma(sampleCenter(EditPipeline.apply(filmBase, to: img, developedFromRAW: false)))
        var filmPlus = filmBase; filmPlus.brillianceValue = 80
        let plusY = luma(sampleCenter(EditPipeline.apply(filmPlus, to: img, developedFromRAW: false)))
        XCTAssertGreaterThan(plusY, baseY + 0.03, "Brilliance + should lift shadows on film looks too")
    }

    // MARK: Vibrance & UI layout

    func testVibranceBoostsMutedColorsMoreThanSaturatedAndKeepsGreyNeutral() {
        let grey = solid(0.5, 0.5, 0.5)
        var v = EditRecipe(); v.vibrance = 100
        let outGrey = sampleCenter(EditPipeline.apply(v, to: grey, developedFromRAW: false))
        XCTAssertEqual(outGrey.r, outGrey.g, accuracy: 0.01)
        XCTAssertEqual(outGrey.g, outGrey.b, accuracy: 0.01)

        // Muted blue-grey gets a clear chroma boost with Vibrance +100.
        let muted = solid(0.42, 0.48, 0.58)
        let baseMuted = sampleCenter(EditPipeline.apply(EditRecipe(), to: muted, developedFromRAW: false))
        let boostedMuted = sampleCenter(EditPipeline.apply(v, to: muted, developedFromRAW: false))
        let baseSpread = max(baseMuted.r, baseMuted.g, baseMuted.b) - min(baseMuted.r, baseMuted.g, baseMuted.b)
        let boostSpread = max(boostedMuted.r, boostedMuted.g, boostedMuted.b) - min(boostedMuted.r, boostedMuted.g, boostedMuted.b)
        XCTAssertGreaterThan(boostSpread, baseSpread + 0.05, "Vibrance +100 should enrich muted colours")
    }

    func testEditorSubTabsAndHelpExposeBrillianceAndVibrance() {
        let toneIDs = EditorView.toneSubTabs(isFilm: false, hasRAW: true, hidden: []).map(\.id)
        XCTAssertEqual(toneIDs.first, "exposure")
        XCTAssertEqual(toneIDs.dropFirst().first, "brilliance")

        let colorIDs = EditorView.colorSubTabs(hidden: [], advanced: false).map(\.id)
        XCTAssertEqual(colorIDs, ["balance", "saturation", "vibrance", "mixer"])

        XCTAssertNotNil(Adjustment.catalog["brilliance"])
        XCTAssertNotNil(Adjustment.catalog["vibrance"])
        XCTAssertNotNil(EditorHelp.controls["brilliance"])
        XCTAssertNotNil(EditorHelp.controls["vibrance"])
        XCTAssertNotNil(EditorHelp.together("brilliance", isFilm: false))
        XCTAssertNotNil(EditorHelp.together("vibrance", isFilm: false))
    }
}
