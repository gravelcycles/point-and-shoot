import CoreImage
import XCTest
@testable import PointAndShoot

/// Apple Tone as a strength (the owner: "the RAW apple tone slider seems to be doing a lot more
/// than scaling between turning apple tone on or off"): Apple's local tone mapping borrowed as
/// a gain map measured from the RAW, applied to the plain develop. The simulator decodes no
/// RAW, so the map's math runs on synthetic luminance images and the GPU path on synthetic
/// maps.
final class AppleToneTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    private func flat(_ v: Double, _ rect: CGRect) -> CIImage {
        CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: linear)!).cropped(to: rect)
    }

    /// Linear pixel (the working space) at a point of `image`.
    private func pixel(_ image: CIImage, _ x: CGFloat, _ y: CGFloat) -> [Float] {
        var px = [Float](repeating: 0, count: 4)
        EditPipeline.context.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: nil)
        return px
    }

    private func luminance(_ px: [Float]) -> Float { 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2] }

    /// A film look on today's engine, no grain or halation (nothing spatial but the map).
    private var filmRecipe: EditRecipe {
        var r = Look.printLook.recipe
        r.grain = 0
        r.film?.halation = 0
        r.film?.engine = FilmLUT.currentEngine
        return r
    }

    // MARK: The map's math

    /// Two display luminance images, identical except a third of the frame that Apple's local
    /// tone mapping lifted: the map is the scene-light ratio (through engine 2's un-render, not
    /// the display ratio), its median is 0 so the untouched majority stays put, and it's clamped.
    func testGainMapMath() {
        let w = 90, h = 60
        var off = [Float](repeating: 0.6, count: w * h), on = off
        for y in 0..<h { for x in 0..<(w / 3) { off[y * w + x] = 0.03; on[y * w + x] = 0.06 } }
        let map = AppleToneMap.compute(withLTM: on, without: off, width: w, height: h)
        XCTAssertEqual(map.width, w); XCTAssertEqual(map.stops.count, w * h)
        XCTAssertEqual(AppleToneMap.median(map.stops), 0, accuracy: 1e-6, "the median region never moves")
        let lifted = map.stops[30 * w + 5], held = map.stops[30 * w + 70]
        XCTAssertEqual(held, 0, accuracy: 1e-5)
        // In scene light: engine 2's curve, not log2(0.06 / 0.03) = 1 stop of display.
        let s = { AppleToneMap.sceneLuminance(display: $0) + AppleToneMap.shadowFloor }
        let expected = log2(s(0.06) / s(0.03))
        XCTAssertEqual(lifted, expected, accuracy: 1e-4)
        XCTAssertNotEqual(expected, 1, accuracy: 0.05, "the un-render changes the ratio")
        XCTAssertEqual(AppleToneMap.sceneLuminance(display: 0.2), 0.18, accuracy: 1e-5, "engine 2's anchor")
        XCTAssertEqual(map.percentile(0.95), expected, accuracy: 1e-4)
        XCTAssertEqual(map.percentile(0.05), 0, accuracy: 1e-5)
        // Identical develops: no map at all.
        XCTAssertEqual(AppleToneMap.compute(withLTM: off, without: off, width: w, height: h).stops.map(abs).max() ?? 1, 0)
        // Clamped to ±limit, however far apart the two are.
        var black = off, white = off
        for i in 0..<(w * h) where i % w < w / 3 { black[i] = 0; white[i] = 1 }
        let clamped = AppleToneMap.compute(withLTM: white, without: black, width: w, height: h)
        XCTAssertEqual(clamped.stops.max() ?? 0, AppleToneMap.limit, accuracy: 1e-6)
        XCTAssertTrue(clamped.stops.allSatisfy { $0.isFinite && abs($0) <= AppleToneMap.limit })
    }

    /// Smoothing: noise doesn't come through as gain, and a lone hot pixel is spread out.
    func testGainMapIsSmoothed() {
        let w = 640, h = 32
        let off = [Float](repeating: 0.2, count: w * h)
        var on = off
        on[16 * w + 100] = 0.4
        let map = AppleToneMap.compute(withLTM: on, without: off, width: w, height: h)
        let s = { AppleToneMap.sceneLuminance(display: $0) + AppleToneMap.shadowFloor }
        let raw = log2(s(0.4) / s(0.2))
        XCTAssertLessThan(map.stops[16 * w + 100], raw * 0.2, "a single pixel is blurred away")
        XCTAssertGreaterThan(map.stops[16 * w + 101], 0, "into its neighbours")
        // σ of a few per mille of the long side.
        let blurred = AppleToneMap.blur([0, 0, 0, 1, 0, 0, 0], width: 7, height: 1, sigma: 1)
        XCTAssertEqual(blurred.reduce(0, +), 1, accuracy: 1e-5, "the blur keeps the total")
        XCTAssertEqual(blurred[2], blurred[4], accuracy: 1e-6)
    }

    /// The cached file reads back the same map, and a different original (a replaced RAW)
    /// makes it stale.
    func testMapFileRoundTrip() {
        let map = AppleToneMap.Map(width: 3, height: 2, stops: [-3, -1.25, 0, 0.5, 2.75, 3])
        let stamp = AppleToneMap.FileStamp(size: 123_456, date: 789.5)
        let data = AppleToneMap.encode(map, stamp: stamp)
        let back = AppleToneMap.decode(data, stamp: stamp)
        XCTAssertEqual(back?.width, 3); XCTAssertEqual(back?.height, 2)
        for (a, b) in zip(back?.stops ?? [], map.stops) { XCTAssertEqual(a, b, accuracy: 2e-4) }
        XCTAssertNil(AppleToneMap.decode(data, stamp: AppleToneMap.FileStamp(size: 1, date: 789.5)))
        XCTAssertNil(AppleToneMap.decode(data.prefix(10), stamp: stamp))
    }

    // MARK: Applying

    /// The gain on the GPU: 2^(map × strength), with the map stretched over the frame.
    func testGainIsAppliedAtStrength() {
        let base = flat(0.18, CGRect(x: 0, y: 0, width: 200, height: 100))
        let gain = AppleToneMap.Map(width: 4, height: 2, stops: Array(repeating: 1, count: 8)).gainImage()
        for (strength, expected) in [(1.0, 0.36), (0.5, 0.18 * pow(2, 0.5)), (0.25, 0.18 * pow(2, 0.25))] {
            let out = AppleToneMap.apply(gain, to: base, strength: strength)
            XCTAssertEqual(out.extent, base.extent)
            let px = pixel(out, 100, 50)
            XCTAssertEqual(Double(px[0]), expected, accuracy: 0.002, "strength \(strength)")
            XCTAssertEqual(px[3], 1, accuracy: 1e-4, "opaque")
        }
        XCTAssertTrue(AppleToneMap.apply(gain, to: base, strength: 0) === base, "0 is the base itself")
    }

    /// Strength 0 renders exactly as Apple Tone off, map or no map; above 0 it's used only
    /// under a film look on its RAW develop.
    func testStrengthZeroIsTheIdentity() {
        let base = flat(0.18, CGRect(x: 0, y: 0, width: 64, height: 48))
            .composited(over: flat(0.02, CGRect(x: 0, y: 0, width: 32, height: 48)))
        let gain = AppleToneMap.Map(width: 2, height: 2, stops: [1, -1, 0.5, -0.5]).gainImage()
        func all(_ img: CIImage) -> [Float] {
            var px = [Float](repeating: 0, count: 64 * 48 * 4)
            EditPipeline.context.render(img, toBitmap: &px, rowBytes: 64 * 16, bounds: CGRect(x: 0, y: 0, width: 64, height: 48),
                                        format: .RGBAf, colorSpace: nil)
            return px
        }
        let r = filmRecipe
        XCTAssertFalse(r.usesAppleToneMap)
        XCTAssertEqual(all(EditPipeline.apply(r, to: base, developedFromRAW: true, appleTone: gain)),
                       all(EditPipeline.apply(r, to: base, developedFromRAW: true)))
        var on = r
        on.appleToneStrengthValue = 80
        XCTAssertTrue(on.usesAppleToneMap)
        XCTAssertNotEqual(all(EditPipeline.apply(on, to: base, developedFromRAW: true, appleTone: gain)),
                          all(EditPipeline.apply(on, to: base, developedFromRAW: true)))
        // Not on a processed photo (no RAW to measure), not on Original (it drives Apple's own
        // local tone mapping in the develop instead).
        XCTAssertEqual(all(EditPipeline.apply(on, to: base, developedFromRAW: false, appleTone: gain)),
                       all(EditPipeline.apply(on, to: base, developedFromRAW: false)))
        var original = EditRecipe()
        original.appleToneStrengthValue = 80
        XCTAssertFalse(original.usesAppleToneMap)
        XCTAssertTrue(Adjustment.appleToneOriginal.keyPath == \EditRecipe.rawLocalTone)
        XCTAssertEqual(Adjustment.appleToneOriginal.id, "appleTone")
    }

    /// The map is measured on the develop before the edit's geometry and applied there, so it
    /// lands on the same part of the picture whatever the rotation, flip, straighten or crop:
    /// the brightened area is exactly where a marker painted on that part of the develop ends up.
    func testGainMapFollowsRotationFlipAndCrop() {
        let size = CGRect(x: 0, y: 0, width: 200, height: 100)
        let base = flat(0.18, size)
        // The map's top-left quarter (rows from the top) is +1 stop.
        var stops = [Float](repeating: 0, count: 20 * 10)
        for y in 0..<5 { for x in 0..<10 { stops[y * 20 + x] = 1 } }
        let gain = AppleToneMap.Map(width: 20, height: 10, stops: stops).gainImage()
        // The same quarter of the develop (top-left: CI is y-up), painted red.
        let marker = CIImage(color: CIColor(red: 1, green: 0, blue: 0, colorSpace: linear)!)
            .cropped(to: CGRect(x: 0, y: 50, width: 100, height: 50))
            .composited(over: flat(0, size))
        let geometries: [(Int, Bool, CGRect)] = [
            (0, false, CropGeometry.full),
            (1, false, CropGeometry.full),
            (2, true, CropGeometry.full),
            (3, false, CGRect(x: 0, y: 0, width: 1, height: 0.5)),
            (1, true, CGRect(x: 0.5, y: 0, width: 0.5, height: 1)),
        ]
        var marked = 0
        for (turns, flipped, crop) in geometries {
            var on = filmRecipe
            on.quarterTurns = turns
            on.flipped = flipped
            on.crop = crop
            on.appleToneStrengthValue = 100
            var off = on
            off.appleToneStrengthValue = 0
            var plain = EditRecipe()
            plain.quarterTurns = turns
            plain.flipped = flipped
            plain.crop = crop
            let lit = EditPipeline.apply(on, to: base, developedFromRAW: true, appleTone: gain)
            let unlit = EditPipeline.apply(off, to: base, developedFromRAW: true, appleTone: gain)
            let where_ = EditPipeline.apply(plain, to: marker, developedFromRAW: false)
            XCTAssertEqual(lit.extent, where_.extent)
            let e = lit.extent
            for fx in [0.25, 0.75] { for fy in [0.25, 0.75] {
                let x = e.minX + e.width * fx, y = e.minY + e.height * fy
                let red = pixel(where_, x, y)[0]
                let ratio = luminance(pixel(lit, x, y)) / max(luminance(pixel(unlit, x, y)), 1e-6)
                let label = "turns \(turns) flipped \(flipped) crop \(crop) at (\(fx), \(fy))"
                if red > 0.5 {
                    marked += 1
                    XCTAssertGreaterThan(ratio, 1.3, "brightened where the marker is: " + label)
                } else {
                    XCTAssertEqual(ratio, 1, accuracy: 0.02, "untouched elsewhere: " + label)
                }
            } }
        }
        // Each full-frame geometry shows the marked quarter (a crop may leave it out).
        XCTAssertGreaterThanOrEqual(marked, 3)
    }

    // MARK: Recipe

    /// Older edits decode with no strength; the strength stays when the look changes; Local
    /// Tone (no slider any more) is cleared by a look change like Subject.
    func testRecipeBackCompatAndLookChanges() throws {
        let old = EditRecipe.decodeSaved(try JSONEncoder().encode(filmRecipe))
        XCTAssertNil(old?.appleToneStrength)
        XCTAssertEqual(old?.appleToneSlider, 0)
        var r = filmRecipe
        r.appleToneStrengthValue = 60
        let json = String(decoding: try JSONEncoder().encode(r), as: UTF8.self)
        XCTAssertTrue(json.contains("\"appleToneStrength\":60"))
        XCTAssertEqual(EditRecipe.decodeSaved(Data(json.utf8))?.appleToneStrength, 60)
        for look in Look.all {
            XCTAssertEqual(r.withLook(look).appleToneStrength, 60, look.id)
            XCTAssertNil(look.recipe.appleToneStrength, look.id)
        }
        var kept = r
        kept.resetTone()
        XCTAssertEqual(kept.appleToneStrength, 60, "resetTone keeps it, like the RAW develop")
        var local = r
        local.localTone = 40
        XCTAssertNil(local.withLook(Look.all[1]).localTone, "Local Tone has no slider: a look change clears it")
        XCTAssertEqual(EditRecipe.decodeSaved(try JSONEncoder().encode(local))?.localTone, 40, "but it still decodes")
        r.appleToneStrengthValue = 0
        XCTAssertNil(r.appleToneStrength)
        r.appleToneStrengthValue = 140
        XCTAssertEqual(r.appleToneStrength, 100)
    }

    /// An edit made with the classic Apple Tone switch keeps rendering exactly as it did (Apple's
    /// rendering, un-rendered: no map, no film develop exposure); the slider shows it at 100,
    /// and moving it moves the edit to the strength.
    func testClassicAppleToneKeepsItsPath() throws {
        var classic = filmRecipe
        classic.appleTone = true
        classic.rawFilmExposure = 1.5
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(classic)))
        XCTAssertTrue(decoded.printsAppleRender)
        XCTAssertFalse(decoded.usesAppleToneMap)
        XCTAssertEqual(decoded.appleToneSlider, 100)
        XCTAssertEqual(EditPipeline.rawExposureSplit(decoded).develop, 0, accuracy: 1e-9, "the classic develop exposure")
        // A map handed to the pipeline is ignored: the old display-referred path.
        let base = flat(0.18, CGRect(x: 0, y: 0, width: 32, height: 32))
        let gain = AppleToneMap.Map(width: 2, height: 2, stops: [1, 1, 1, 1]).gainImage()
        XCTAssertEqual(pixel(EditPipeline.apply(decoded, to: base, developedFromRAW: true, appleTone: gain), 16, 16),
                       pixel(EditPipeline.apply(decoded, to: base, developedFromRAW: true), 16, 16))
        // Classic still survives a look change (how the RAW is developed).
        XCTAssertTrue(decoded.withLook(Look.all.first { $0.recipe.film != nil && $0.id != decoded.look }!).printsAppleRender)
        // Moving the slider converts it.
        var moved = decoded
        moved.appleToneSlider = 70
        XCTAssertNil(moved.appleTone)
        XCTAssertEqual(moved.appleToneStrength, 70)
        XCTAssertFalse(moved.printsAppleRender)
        XCTAssertTrue(moved.usesAppleToneMap)
        XCTAssertEqual(EditPipeline.rawExposureSplit(moved).develop, 1.5, accuracy: 1e-9, "back on the film's natural develop")
        // Highlight Recovery's develop headroom: kept on the new path, none on the classic one.
        var recover = moved
        recover.highlightRecoveryValue = 50
        XCTAssertEqual(EditPipeline.rawExposureSplit(recover).after, EditPipeline.recoveryHeadroom, accuracy: 1e-9)
        var classicRecover = decoded
        classicRecover.highlightRecoveryValue = 50
        XCTAssertEqual(EditPipeline.rawExposureSplit(classicRecover).after, 0, accuracy: 1e-9)
        // Back to 0: the plain develop, not the classic one.
        moved.appleToneSlider = 0
        XCTAssertNil(moved.appleTone); XCTAssertNil(moved.appleToneStrength)
        XCTAssertFalse(moved.printsAppleRender)
    }

    /// The Diagnostics lines say which Apple Tone a develop used.
    func testDevelopSummaryNamesAppleTone() {
        var r = filmRecipe
        r.rawFilmExposure = 1
        XCTAssertFalse(r.developSummary.contains("Apple Tone"))
        r.appleToneStrengthValue = 45
        XCTAssertTrue(r.developSummary.contains("Apple Tone 45"))
        r.appleToneStrength = nil
        r.appleTone = true
        XCTAssertTrue(r.developSummary.contains("Apple Tone classic"))
    }
}
