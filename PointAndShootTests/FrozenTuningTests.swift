import CoreImage
import XCTest
@testable import PointAndShoot

/// A photo keeps the film tuning it was rendered with: tuning Print in code later must not
/// change older Print photos, even when they're reopened and re-saved in the editor.
final class FrozenTuningTests: XCTestCase {
    private func image() -> CIImage {
        CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 64, y: 48),
            "inputColor0": CIColor(red: 0.05, green: 0.05, blue: 0.08),
            "inputColor1": CIColor(red: 0.95, green: 0.8, blue: 0.6),
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
    }

    private func pixels(_ recipe: EditRecipe) -> [Float] {
        var r = recipe
        r.grain = 0   // grain is random; compare tone and colour only
        let out = EditPipeline.apply(r, to: image(), developedFromRAW: false)
        let rect = CGRect(x: 0, y: 0, width: 64, height: 48)
        var buf = [Float](repeating: 0, count: 64 * 48 * 4)
        EditPipeline.context.render(out.cropped(to: rect), toBitmap: &buf, rowBytes: 64 * 16, bounds: rect,
                                    format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return buf
    }

    private func maxDiff(_ a: [Float], _ b: [Float]) -> Float {
        var m: Float = 0
        for i in 0..<min(a.count, b.count) { m = max(m, abs(a[i] - b[i])) }
        return m
    }

    private var printRecipe: EditRecipe { Look.printLook.recipe }

    func testStockTuningRoundTripsThroughJSON() throws {
        for stock in FilmStock.all.values {
            let data = try JSONEncoder().encode(stock)
            XCTAssertEqual(try JSONDecoder().decode(FilmStock.self, from: data), stock, stock.id)
            XCTAssertLessThan(data.count, 20_000, "\(stock.id): tuning is \(data.count) bytes")
        }
    }

    func testPickingALookPinsItsCurrentTuning() {
        for look in Look.all {
            let r = look.recipe
            guard let film = r.film else { continue }
            XCTAssertEqual(film.tuning, FilmStock.named(film.stock), "\(look.id): tuning not pinned at pick time")
            XCTAssertEqual(film.engine, FilmRecipe.currentEngine)
        }
    }

    func testFreezingNeverReplacesAPinnedTuning() {
        var r = printRecipe
        var older = FilmStock.printLook
        older.exposure += 1
        r.film?.tuning = older
        r.freezeFilmTuning()
        XCTAssertEqual(r.film?.tuning, older, "An already pinned tuning must never be replaced")

        var plain = EditRecipe()
        plain.freezeFilmTuning()
        XCTAssertNil(plain.film, "Non-film edits stay as they are")
    }

    // MARK: Photos taken before tunings were pinned

    /// A Print edit as the first Print build (#9) saved it: no stock id, no tuning, 15% NR.
    private var printV1Edit: EditRecipe {
        var r = printRecipe
        r.film = FilmRecipe(stock: nil, tuning: nil, engine: nil, halation: 50, crossover: 0)
        r.rawNoiseReduction = 15
        r.rawInitialized = true
        return r
    }

    /// A Print edit as #20–#27 saved it: still no stock id or tuning, NR floored at 50.
    private var printV2Edit: EditRecipe {
        var r = printV1Edit
        r.rawNoiseReduction = 62
        return r
    }

    func testPrintFromTheFirstBuildResolvesToPrintAsItShipped() throws {
        let stock = try XCTUnwrap(FilmStock.resolved(for: printV1Edit))
        XCTAssertEqual(stock, FilmStock.Legacy.printV1)
        XCTAssertEqual(stock.grainDensity, 0.012, "#9 shipped Print with 0.012 D grain")
    }

    func testPrintFromAfterTheGrainFixResolvesToThatPrint() throws {
        let stock = try XCTUnwrap(FilmStock.resolved(for: printV2Edit))
        XCTAssertEqual(stock, FilmStock.Legacy.v2["print"])
        XCTAssertEqual(stock.grainDensity, 0.008, "#20 shipped Print with 0.008 D grain")
    }

    func testStockEditsFromBeforePinningResolveToTheStocksAsShipped() {
        for id in FilmStock.Legacy.v2.keys {
            var r = EditRecipe()
            r.film = FilmRecipe(stock: id, tuning: nil, engine: nil)
            XCTAssertEqual(FilmStock.resolved(for: r), FilmStock.Legacy.v2[id], id)
        }
        // Stocks added after pinning (Phromagraph) were always pinned; an unpinned one
        // falls back to the stock as it is now.
        for id in FilmStock.all.keys where FilmStock.Legacy.v2[id] == nil {
            var r = EditRecipe()
            r.film = FilmRecipe(stock: id, tuning: nil, engine: nil)
            XCTAssertEqual(FilmStock.resolved(for: r), FilmStock.named(id), id)
        }
    }

    // MARK: Retired looks

    /// The filters replaced by the looks keep rendering exactly as they were made:
    /// pinned tuning first, else the frozen history, never Print or a current look.
    func testRetiredLooksStillRenderWithTheirOwnTuning() throws {
        // Print left the pickers but its stock stays (the default stock, the base of the
        // others): `testPrintIsRetiredFromThePickersButStillRendersAndIsNamed`.
        for (id, entry) in Look.retired where id != Look.printID {
            XCTAssertNil(FilmStock.all[id], "\(id) is retired but still offered")
            // Retired before pinning: the frozen history. Retired since: still generated.
            let shipped = try XCTUnwrap(FilmStock.Legacy.v2[id] ?? FilmStock.retiredStocks[id],
                                        "\(id) missing from the frozen history and the retired stocks")
            var unpinned = EditRecipe()
            unpinned.look = id
            unpinned.film = FilmRecipe(stock: id, tuning: nil, engine: nil)
            XCTAssertEqual(FilmStock.resolved(for: unpinned), shipped, id)
            XCTAssertEqual(FilmStock.namedOrRetired(id), shipped, id)
            XCTAssertEqual(Look.displayName(id), entry.name, "the editor should still name \(id)")
        }
    }

    /// Print is no longer a look you can pick, but photos made with it render exactly as
    /// before (pinned tuning, or the frozen history) and are still called Print.
    func testPrintIsRetiredFromThePickersButStillRendersAndIsNamed() {
        XCTAssertNil(Look.named(Look.printID), "Print isn't offered")
        XCTAssertFalse(Look.all.contains { $0.id == Look.printID })
        XCTAssertEqual(Look.displayName(Look.printID), "Print")
        XCTAssertEqual(Look.retired[Look.printID]?.successor, "phromagraph")
        XCTAssertNotNil(FilmStock.all[FilmStock.printLook.id], "Print's stock stays: the default and the others' base")
        let pinned = printRecipe
        XCTAssertEqual(pinned.look, Look.printID)
        XCTAssertEqual(FilmStock.resolved(for: pinned), FilmStock.printLook)
        var unpinned = pinned
        unpinned.film?.tuning = nil
        unpinned.film?.stock = nil
        XCTAssertEqual(FilmStock.resolved(for: unpinned), FilmStock.Legacy.v2[Look.printID] ?? FilmStock.printLook)
    }

    /// PR #35's Desert, Pastel, Amber Haze and Sodium (retired 2026-11-24): their photos
    /// pinned their tuning, so they render exactly as made, keep their name, fill a field
    /// their tuning lacks from their own stock (not Print), and never come back as picks.
    func testRemovedGradesKeepRenderingAndTheirNames() throws {
        for (id, name) in [("desert", "Desert"), ("pastel", "Pastel"), ("amber", "Amber Haze"), ("sodium", "Sodium")] {
            XCTAssertNil(Look.named(id), "\(id) is offered again")
            XCTAssertNil(FilmStock.all[id], "\(id) is retired but still prewarmed and counted")
            XCTAssertFalse(LookSet.allCases.contains { $0.looks.contains { $0.id == id } }, id)
            XCTAssertEqual(Look.displayName(id), name, "the viewer and editor should still name \(id)")
            let stock = try XCTUnwrap(FilmStock.retiredStocks[id], id)
            XCTAssertEqual(stock.id, id)
            XCTAssertNotEqual(stock, FilmStock.printLook, id)
            XCTAssertEqual(FilmStock.namedOrRetired(id), stock, id)

            // A photo made with it, as the look pinned it, renders with that tuning.
            var r = EditRecipe()
            r.look = id
            r.film = FilmRecipe(stock: id, tuning: stock, engine: FilmRecipe.currentEngine)
            r.grain = FilmRecipe.defaultGrain
            XCTAssertEqual(FilmStock.resolved(for: r), stock, id)
            let data = try JSONEncoder().encode(r)
            XCTAssertEqual(EditRecipe.decodeSaved(data)?.film?.tuning, stock, "\(id): reopens with its tuning")
            XCTAssertEqual(EditRecipe.decodeSaved(data)?.look, id)

            // Pinned before a field existed: it fills from its own stock.
            var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var film = try XCTUnwrap(obj["film"] as? [String: Any])
            var tuning = try XCTUnwrap(film["tuning"] as? [String: Any])
            tuning.removeValue(forKey: "shadowTint")
            film["tuning"] = tuning
            obj["film"] = film
            let reopened = try XCTUnwrap(EditRecipe.decodeSaved(try JSONSerialization.data(withJSONObject: obj)))
            XCTAssertEqual(reopened.film?.tuning, stock, "\(id): a missing field must come from \(id), not Print")

            // Unpinned (never shipped that way, but safe): its own stock, not Print.
            r.film?.tuning = nil
            XCTAssertEqual(FilmStock.resolved(for: r), stock, id)
        }
    }

    func testRetiredPinnedTuningMissingAFieldFillsFromItsOwnStock() throws {
        var r = EditRecipe()
        r.look = "cine"
        r.film = FilmRecipe(stock: "cine", tuning: FilmStock.Legacy.v2["cine"], engine: 1)
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as? [String: Any])
        var film = try XCTUnwrap(obj["film"] as? [String: Any])
        var tuning = try XCTUnwrap(film["tuning"] as? [String: Any])
        tuning.removeValue(forKey: "shadowTint")      // as if pinned before the field existed
        film["tuning"] = tuning
        obj["film"] = film
        let reopened = try XCTUnwrap(EditRecipe.decodeSaved(try JSONSerialization.data(withJSONObject: obj)))
        XCTAssertEqual(reopened.film?.tuning, FilmStock.Legacy.v2["cine"],
                       "A retired look's missing field must come from that look, not from Print")
    }

    func testSavingAnOlderEditPinsTheTuningItWasMadeWith() {
        var r = printV1Edit
        r.freezeFilmTuning()
        XCTAssertEqual(r.film?.tuning, FilmStock.Legacy.printV1, "Re-saving must keep its original look")
    }

    /// The frozen history must never change: it's what older photos re-render with.
    func testFrozenHistoryIsUntouched() {
        func fnv(_ s: String) -> UInt64 {
            var h: UInt64 = 0xcbf29ce484222325
            for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
            return h
        }
        XCTAssertEqual(fnv(FilmStock.Legacy.printV1JSON), FilmStock.Legacy.printV1Fingerprint,
                       "FilmStock+Legacy.swift was edited: older Print photos would change")
        XCTAssertEqual(fnv(FilmStock.Legacy.v2JSON), FilmStock.Legacy.v2Fingerprint,
                       "FilmStock+Legacy.swift was edited: older filter photos would change")
        XCTAssertEqual(FilmStock.Legacy.v2.count, 12, "every stock that existed is in the history")
    }

    func testOlderPrintEditRendersWithItsOwnGrain() {
        // Same tone and colour as today's Print (only grain changed), so with grain off the
        // older edit renders the same as Print on the same engine; the stock it resolves to
        // carries the old grain.
        var engineOne = printRecipe
        engineOne.film?.engine = 1
        XCTAssertLessThan(maxDiff(pixels(printV1Edit), pixels(engineOne)), 1e-4)
    }

    // MARK: Engine 2 (display-referred un-render measured from Apple's rendering)

    func testUnversionedEditsRenderWithEngineOne() {
        XCTAssertEqual(printV1Edit.film?.renderEngine, 1)
        var r = printV1Edit
        r.freezeFilmTuning()
        XCTAssertEqual(r.film?.engine, 1, "Saving an edit from before versioning must keep engine 1's math")
        XCTAssertEqual(printRecipe.film?.engine, FilmRecipe.currentEngine, "New looks pin the current engine")
    }

    func testEngineOneUnrenderIsUnchanged() {
        // Engine 1's un-render, exactly as it shipped: display = 1.273·s / (1 + 0.808·s) on
        // luminance, channel ratios kept.
        for c in [(0.5, 0.4, 0.3), (0.9, 0.2, 0.1), (0.05, 0.06, 0.08), (1.0, 1.0, 1.0)] {
            let y = 0.2627 * c.0 + 0.6780 * c.1 + 0.0593 * c.2
            let k = min(y, 0.995) / (1.273 - 0.808 * min(y, 0.995)) / y
            let got = FilmLUT.sceneFromDisplay(rgb: c, engine: 1)
            XCTAssertEqual(got.0, c.0 * k, accuracy: 1e-12)
            XCTAssertEqual(got.1, c.1 * k, accuracy: 1e-12)
            XCTAssertEqual(got.2, c.2 * k, accuracy: 1e-12)
        }
    }

    func testEngineTwoUnrendersWithApplesCurveAndSaturation() {
        // Mid grey keeps its anchor (display 0.20 = scene 0.18) and stays neutral.
        let g = FilmLUT.sceneFromDisplay(rgb: (0.2, 0.2, 0.2), engine: 2)
        XCTAssertEqual(g.0, 0.18, accuracy: 1e-9)
        XCTAssertEqual(g.2, 0.18, accuracy: 1e-9)
        // Apple crushes shadows: a dark display value is far more scene light than engine 1
        // assumed (display 0.01: about −2.8 stops, not −4.5).
        let dark2 = FilmLUT.sceneFromDisplay(rgb: (0.01, 0.01, 0.01), engine: 2).1
        let dark1 = FilmLUT.sceneFromDisplay(rgb: (0.01, 0.01, 0.01), engine: 1).1
        XCTAssertGreaterThan(log2(dark2 / dark1), 1)
        // Near white sits about +3.5 stops over grey, where the RAW develop clips too.
        let w = FilmLUT.sceneFromDisplay(rgb: (0.95, 0.95, 0.95), engine: 2)
        XCTAssertEqual(log2(w.1 / 0.18), 3.45, accuracy: 0.15)
        // Apple's saturation is divided out: a display color comes back less saturated.
        let c = (0.4, 0.2, 0.1)
        let one = FilmLUT.sceneFromDisplay(rgb: c, engine: 1), two = FilmLUT.sceneFromDisplay(rgb: c, engine: 2)
        XCTAssertLessThan(two.0 / two.2, one.0 / one.2)
        // Monotone in brightness (up to display 0.995, where both engines clamp).
        var last = 0.0
        for i in 1...199 {
            let v = Double(i) / 200
            let s = FilmLUT.sceneFromDisplay(rgb: (v, v, v), engine: 2).1
            XCTAssertGreaterThan(s, last, "not monotone at \(v)")
            last = s
        }
    }

    func testProcessedPhotosRenderDifferentlyOnEngineTwo() {
        var engineOne = printRecipe
        engineOne.film?.engine = 1
        XCTAssertGreaterThan(maxDiff(pixels(printRecipe), pixels(engineOne)), 0.01, "Engine 2 had no effect")
    }

    /// Exposure on a processed photo used to scale display values before un-rendering, so
    /// +1 EV clipped everything above display 0.5 to the same white.
    func testExposureOnAProcessedPhotoNoLongerClipsHighlights() {
        let rect = CGRect(x: 0, y: 0, width: 2, height: 1)
        let bright = CIImage(color: CIColor(red: 0.75, green: 0.75, blue: 0.75)).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        let brighter = CIImage(color: CIColor(red: 0.95, green: 0.95, blue: 0.95)).cropped(to: CGRect(x: 1, y: 0, width: 1, height: 1))
        let img = brighter.composited(over: bright)
        func render(_ engine: Int) -> [Float] {
            var r = printRecipe
            r.grain = 0
            r.film?.halation = 0
            r.film?.engine = engine
            r.exposure = 50     // +1 EV
            let out = EditPipeline.apply(r, to: img, developedFromRAW: false)
            var buf = [Float](repeating: 0, count: 8)
            EditPipeline.context.render(out.cropped(to: rect), toBitmap: &buf, rowBytes: 32, bounds: rect,
                                        format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return buf
        }
        let one = render(1), two = render(2)
        XCTAssertLessThan(abs(one[1] - one[5]), 0.002, "Engine 1 clips both patches to the same white (as shipped)")
        XCTAssertGreaterThan(abs(two[1] - two[5]), 0.01, "Engine 2 keeps highlight detail under +1 EV")
    }

    func testPinnedTuningRendersExactlyLikeTheCurrentOne() {
        var pinned = printRecipe
        pinned.freezeFilmTuning()
        XCTAssertLessThan(maxDiff(pixels(pinned), pixels(printRecipe)), 1e-4)
    }

    func testAnOlderPinnedTuningRendersAsItWas() {
        let current = pixels(printRecipe)
        var older = FilmStock.printLook
        older.exposure += 1           // "Print as it was tuned back then"
        var r = printRecipe
        r.film?.tuning = older
        let old = pixels(r)
        XCTAssertGreaterThan(maxDiff(old, current), 0.02, "The pinned tuning was ignored")
        // ...and the shared table cache didn't leak the older tuning into current renders.
        XCTAssertLessThan(maxDiff(pixels(printRecipe), current), 1e-4, "Older tuning polluted the cache")
    }

    func testPinnedTuningSurvivesSavingAndReopening() throws {
        var r = printRecipe
        var older = FilmStock.printLook
        older.exposure -= 0.5
        r.film?.tuning = older
        let reopened = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(r)))
        XCTAssertEqual(reopened.film?.tuning, older)
    }

    func testPinnedTuningFromAnOlderAppStillOpens() throws {
        var r = printRecipe
        r.freezeFilmTuning()
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as? [String: Any])
        var film = try XCTUnwrap(obj["film"] as? [String: Any])
        var tuning = try XCTUnwrap(film["tuning"] as? [String: Any])
        tuning.removeValue(forKey: "shadowTint")      // a field stocks gained later
        tuning.removeValue(forKey: "huePreserve")
        film["tuning"] = tuning
        obj["film"] = film
        let reopened = try XCTUnwrap(EditRecipe.decodeSaved(try JSONSerialization.data(withJSONObject: obj)))
        XCTAssertNotNil(reopened.film?.tuning, "An older pinned tuning made the whole edit unreadable")
        XCTAssertEqual(reopened.film?.tuning?.exposure, FilmStock.printLook.exposure)
    }

    /// Hue twists and dye saturation came after tunings were pinned. A tuning pinned before
    /// them reopens *without* them (never filled in from today's stock of the same id),
    /// so the photo renders exactly as it was made.
    func testPinnedTuningFromBeforeHueTwistsReopensWithoutThem() throws {
        let r = try XCTUnwrap(Look.named("blockbuster")).recipe
        XCTAssertNotNil(r.film?.tuning?.hueTwists, "Blockbuster should use hue twists")
        XCTAssertNotNil(r.film?.tuning?.dyeSaturation, "Blockbuster should use dye saturation")
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as? [String: Any])
        var film = try XCTUnwrap(obj["film"] as? [String: Any])
        var tuning = try XCTUnwrap(film["tuning"] as? [String: Any])
        // Hard-coded, not FilmStock.offWhenMissing: forgetting a field there must fail here.
        XCTAssertTrue(Set(FilmStock.offWhenMissing).isSuperset(of: ["hueTwists", "dyeSaturation"]))
        for key in ["hueTwists", "dyeSaturation"] { tuning.removeValue(forKey: key) }
        film["tuning"] = tuning
        obj["film"] = film
        let reopened = try XCTUnwrap(EditRecipe.decodeSaved(try JSONSerialization.data(withJSONObject: obj)))
        XCTAssertNotNil(reopened.film?.tuning, "the older tuning made the edit unreadable")
        XCTAssertNil(reopened.film?.tuning?.hueTwists, "hue twists were filled in from today's stock")
        XCTAssertNil(reopened.film?.tuning?.dyeSaturation, "dye saturation was filled in from today's stock")
        // ...while a tuning that has them keeps them through a save.
        let saved = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(r)))
        XCTAssertEqual(saved.film?.tuning, r.film?.tuning)
    }

    /// Engine 4 changes only how far Highlights and Shadows go: at 0 it renders exactly like
    /// engine 3; with them moved it goes about twice as far; engine 3 photos keep theirs.
    func testEngineFourMakesHighlightsAndShadowsGoFurther() {
        var r = printRecipe
        r.film?.engine = 4
        var engine3 = r
        engine3.film?.engine = 3
        XCTAssertLessThan(maxDiff(pixels(engine3), pixels(r)), 1e-4, "engine 4 must render like engine 3 at 0")
        func mean(_ recipe: EditRecipe) -> Float {
            let p = pixels(recipe); var sum: Float = 0
            for i in stride(from: 0, to: p.count, by: 4) { sum += 0.2126 * p[i] + 0.7152 * p[i + 1] + 0.0722 * p[i + 2] }
            return sum / Float(p.count / 4)
        }
        let base = mean(r)
        for (h, s) in [(100.0, 0.0), (-100.0, 0.0), (0.0, 100.0), (0.0, -100.0)] {
            var a = r, b = engine3
            a.highlights = h; a.shadows = s; b.highlights = h; b.shadows = s
            let four = mean(a) - base, three = mean(b) - base
            XCTAssertEqual(four.sign, three.sign, "same direction (h \(h), s \(s))")
            XCTAssertGreaterThan(abs(four), abs(three) * 1.3, "engine 4 goes further (h \(h), s \(s)): \(four) vs \(three)")
        }
    }

    /// Stronger Highlights/Shadows must never fold the tone curve back into visible halos or
    /// banding: every look's grey ramp, at the sliders' extremes, never dips by more than
    /// 0.5% (a fraction of one 8-bit step) wherever it's visible (above 1/255).
    /// Where one dye hits its floor before the others (Pastel's blue, in the deep shadows)
    /// the lift, keyed on mean density, can outpace the others for a moment: at most 0.16%
    /// there, ~1/20 of an 8-bit step, and engine 3 has the same shape, smaller.
    func testStrongToneKeepsEveryGreyRampMonotonic() {
        var worst = 1.0, worstAt = ""
        defer { print("strong tone: worst grey-ramp step ratio \(worst) (\(worstAt))") }
        for stock in FilmStock.all.values {
            for h in [-1.0, 0, 1] {
                for s in [-1.0, 0, 1] {
                    let c = FilmControls(highlights: h, shadows: s, subtractiveSaturation: true, strongTone: true)
                    var last = -1.0
                    let ramp = FilmLUT.neutralRamp(stops: (0...600).map { -8 + Double($0) * 0.025 }, stock: stock, controls: c)
                    for i in 0...600 {
                        let v = ramp[i]
                        let y = 0.2290 * v.0 + 0.6917 * v.1 + 0.0793 * v.2
                        if y > 1.0 / 255 && last > 1.0 / 255 {
                            if y / last < worst { worst = y / last; worstAt = "\(stock.id) h \(h) s \(s)" }
                            XCTAssertGreaterThanOrEqual(y, last * (1 - 0.005), "\(stock.id) h \(h) s \(s) at \(-8 + Double(i) * 0.025) stops")
                        }
                        last = y
                    }
                }
            }
        }
    }

    /// Engine 5 (Chromagraph's ranges): at every slider's default it renders exactly like
    /// engine 4; Highlights and Shadows go much further (whole regions re-exposed);
    /// Contrast goes further and turns about its Pivot, which does nothing at Contrast 0.
    func testEngineFiveReExposesRegionsAndPivotsContrast() {
        var r = printRecipe
        r.film?.engine = 5
        var engine4 = r
        engine4.film?.engine = 4
        XCTAssertLessThan(maxDiff(pixels(engine4), pixels(r)), 1e-4, "engine 5 must render like engine 4 at the defaults")
        var pivotOnly = r
        pivotOnly.contrastPivot = 5
        XCTAssertLessThan(maxDiff(pixels(pivotOnly), pixels(r)), 1e-4, "a pivot turns nothing at Contrast 0")
        func mean(_ recipe: EditRecipe) -> Float {
            let p = pixels(recipe); var sum: Float = 0
            for i in stride(from: 0, to: p.count, by: 4) { sum += 0.2126 * p[i] + 0.7152 * p[i + 1] + 0.0722 * p[i + 2] }
            return sum / Float(p.count / 4)
        }
        let base = mean(r)
        for (h, s) in [(100.0, 0.0), (-100.0, 0.0), (0.0, 100.0), (0.0, -100.0)] {
            var a = r, b = engine4
            a.highlights = h; a.shadows = s; b.highlights = h; b.shadows = s
            let five = mean(a) - base, four = mean(b) - base
            XCTAssertEqual(five.sign, four.sign, "same direction (h \(h), s \(s))")
            XCTAssertGreaterThan(abs(five), abs(four), "engine 5 goes further (h \(h), s \(s)): \(five) vs \(four)")
        }
        // Contrast about a dark pivot brightens the picture; about a bright one, darkens it.
        var low = r, high = r
        low.contrast = 100; low.contrastPivot = 5
        high.contrast = 100; high.contrastPivot = 95
        XCTAssertGreaterThan(mean(low), base)
        XCTAssertLessThan(mean(high), base)
    }

    /// Engine 5's re-exposure can't fold the tone curve: every look's grey ramp rises at
    /// every combination of Highlights, Shadows, Contrast and Pivot extremes.
    func testToneRegionsKeepEveryGreyRampMonotonic() {
        var worst = 1.0, worstAt = ""
        defer { print("tone regions: worst grey-ramp step ratio \(worst) (\(worstAt))") }
        for stock in FilmStock.all.values {
            for h in [-1.0, 0, 1] {
                for s in [-1.0, 0, 1] {
                    for (k, p) in [(0.0, 0.0), (1, -3.5), (1, 2.3), (-1, -3.5), (-1, 2.3)] {
                        let c = FilmControls(contrast: k, highlights: h, shadows: s, subtractiveSaturation: true,
                                             strongTone: true, toneRegions: true, pivot: p)
                        var last = -1.0
                        let ramp = FilmLUT.neutralRamp(stops: (0...300).map { -8 + Double($0) * 0.05 }, stock: stock, controls: c)
                        for i in 0...300 {
                            let v = ramp[i]
                            let y = 0.2290 * v.0 + 0.6917 * v.1 + 0.0793 * v.2
                            if y > 1.0 / 255 && last > 1.0 / 255 {
                                if y / last < worst { worst = y / last; worstAt = "\(stock.id) h \(h) s \(s) c \(k) p \(p)" }
                                XCTAssertGreaterThanOrEqual(y, last * (1 - 0.005), "\(stock.id) h \(h) s \(s) c \(k) p \(p)")
                            }
                            last = y
                        }
                    }
                }
            }
        }
    }

    /// Highlight Recovery on top of every combination of tone extremes still gives a rising
    /// grey ramp for every look (its shift's slope stays above −0.75).
    func testHighlightRecoveryKeepsEveryGreyRampMonotonic() {
        for stock in FilmStock.all.values {
            for h in [-1.0, 0, 1] {
                for s in [-1.0, 0, 1] {
                    for (k, p) in [(0.0, 0.0), (1, -3.5), (1, 2.3), (-1, -3.5), (-1, 2.3)] {
                        let c = FilmControls(contrast: k, highlights: h, shadows: s, subtractiveSaturation: true,
                                             strongTone: true, toneRegions: true, pivot: p, recovery: 1)
                        var last = -1.0
                        for v in FilmLUT.neutralRamp(stops: (0...300).map { -8 + Double($0) * 0.05 }, stock: stock, controls: c) {
                            let y = 0.2290 * v.0 + 0.6917 * v.1 + 0.0793 * v.2
                            XCTAssertTrue(y.isFinite)
                            if y > 1.0 / 255 && last > 1.0 / 255 {
                                XCTAssertGreaterThanOrEqual(y, last * (1 - 0.005), "\(stock.id) h \(h) s \(s) c \(k) p \(p)")
                            }
                            last = y
                        }
                    }
                }
            }
        }
    }

    /// Engines 6 and 7 only change grain (6: sized to the frame; 7: Chromagraph's, measured;
    /// GrainTests): with grain off they render exactly like engine 5, and new looks pin 7.
    func testEnginesSixAndSevenChangeOnlyGrain() {
        XCTAssertEqual(FilmRecipe.currentEngine, 7)
        let r = printRecipe
        XCTAssertEqual(r.film?.engine, 7, "new looks pin engine 7")
        for old in [5, 6] {
            var o = r
            o.film?.engine = old
            XCTAssertLessThan(maxDiff(pixels(o), pixels(r)), 1e-4, "engine 7 must render like engine \(old) without grain")
        }
        // Chromagraph's scales on the labels.
        XCTAssertEqual(Adjustment.catalog["contrast"]!.label(100), "+4.00")
        XCTAssertEqual(Adjustment.catalog["shadows"]!.label(-100), "-1.00")
        XCTAssertEqual(Adjustment.catalog["grain"]!.label(50), "1.25")
    }

    private func meanDiff(_ a: [Float], _ b: [Float]) -> Float {
        var s: Float = 0
        for i in 0..<min(a.count, b.count) { s += abs(a[i] - b[i]) }
        return s / Float(min(a.count, b.count))
    }

    /// Migration moves older edits to today's engine with sliders that match their look:
    /// exactly for contrast and grain, as closely as possible for highlights/shadows.
    func testMigrationKeepsTheLook() {
        var old = printRecipe
        old.film?.engine = 4
        old.contrast = 40
        let c = FilmMigration.migrate(old, developsFromRAW: true)
        XCTAssertTrue(c.changed)
        XCTAssertEqual(c.recipe.film?.engine, FilmRecipe.currentEngine)
        XCTAssertEqual(c.recipe.contrast, 20, accuracy: 0.01)
        XCTAssertLessThan(maxDiff(pixels(c.recipe), pixels(old)), 2e-3, "contrast migrates exactly")
        old.contrast = -30
        XCTAssertEqual(FilmMigration.migrate(old, developsFromRAW: true).recipe.contrast, -20, accuracy: 0.01)

        for (h, s) in [(0.0, 50.0), (0, -60), (50, 0), (-40, 30)] {
            var tone = printRecipe
            tone.film?.engine = 4
            tone.highlights = h; tone.shadows = s
            let m = FilmMigration.migrate(tone, developsFromRAW: true)
            var naive = tone
            naive.film?.engine = FilmRecipe.currentEngine
            let fitted = meanDiff(pixels(m.recipe), pixels(tone)), unfitted = meanDiff(pixels(naive), pixels(tone))
            XCTAssertLessThan(fitted, unfitted, "h \(h) s \(s): the fit should look closer than keeping the numbers (\(fitted) vs \(unfitted))")
            XCTAssertLessThan(m.toneError, 0.08, "h \(h) s \(s)")
        }

        // Grain: engine 7's sliders for the same strength and fineness (GrainTests renders it).
        var grain = printRecipe
        grain.film?.engine = 5
        grain.grain = 50
        let g = FilmMigration.migrate(grain, developsFromRAW: true).recipe
        let expected = FilmMigration.matchGrain(grain, from: 5, stock: FilmStock.resolved(for: grain)!)
        XCTAssertEqual(g.grain, expected.grain)
        XCTAssertEqual(g.grainSizeValue, expected.size)
        XCTAssertLessThan(g.grainSizeValue, 100, "engine 5's half-pixel grain is finer than Size 1")
        grain.film?.engine = 6
        XCTAssertEqual(FilmMigration.migrate(grain, developsFromRAW: true).recipe.grainSizeValue, 300,
                       "engine 6's coarse grain gets the largest size")

        var processed = printRecipe
        processed.film?.engine = nil
        XCTAssertFalse(FilmMigration.migrate(processed, developsFromRAW: false).changed, "a processed engine-1 photo keeps its un-render")
        XCTAssertEqual(FilmMigration.migrate(processed, developsFromRAW: true).recipe.film?.engine, FilmRecipe.currentEngine)
        XCTAssertFalse(FilmMigration.migrate(printRecipe, developsFromRAW: true).changed, "already current")

        // A Default Grade saved with older math starts new shots on today's engine.
        var settings = CameraSettings()
        settings.captureLook = Look.printID
        var grade = printRecipe
        grade.film?.engine = 4
        grade.shadows = 30
        settings.defaultGrade = grade
        XCTAssertEqual(settings.startingGrade?.film?.engine, FilmRecipe.currentEngine)
    }

    /// The editor's ranges: Exposure ±6 stops (Chromagraph's), grain up to 4× the look's, and
    /// untouched new sliders leave an edit unchanged.
    func testEditorRangesAndNewSlidersDefaultToNil() {
        let exposure = Adjustment.catalog["exposure"]!
        XCTAssertEqual(exposure.range, -300...300)
        XCTAssertEqual(exposure.label(300), "+6.0")
        XCTAssertEqual(exposure.label(-25), "-0.5")
        XCTAssertEqual(Adjustment.catalog["grain"]!.range.upperBound, 4 * FilmRecipe.defaultGrain)
        XCTAssertEqual(Adjustment.catalog["grainSize"]!.label(100), "1.00×")
        XCTAssertEqual(Adjustment.catalog["pivot"]!.label(35), "0.35")
        var r = printRecipe
        r.grainSizeValue = 100
        r.contrastPivotValue = FilmControls.defaultPivot
        XCTAssertNil(r.grainSize)
        XCTAssertNil(r.contrastPivot)
        XCTAssertEqual(r, printRecipe)
        XCTAssertEqual(FilmControls.pivotStops(FilmControls.defaultPivot), 0, accuracy: 1e-12)
        XCTAssertEqual(FilmControls.pivotStops(0), -3.5)
        XCTAssertGreaterThan(FilmControls.pivotStops(100), 2)
        // The RAW develop takes up to ±4 stops; the rest is applied after it.
        var bright = EditRecipe()
        bright.exposure = 300
        XCTAssertEqual(EditPipeline.rawExposureSplit(bright).develop, 4)
        XCTAssertEqual(EditPipeline.rawExposureSplit(bright).after, 2)
        var film = printRecipe
        film.rawFilmExposure = 1.6
        film.exposure = -300
        XCTAssertEqual(EditPipeline.rawExposureSplit(film).develop, -4)
        XCTAssertEqual(EditPipeline.rawExposureSplit(film).after, -0.4, accuracy: 1e-9)
    }

    /// Engine 3 changes only the Saturation slider: with it at 0, an engine-3 edit renders
    /// exactly like engine 2 (same un-render, same tables), and engine 2's slider keeps
    /// working as it did. Only edits from engine 3 get the subtractive slider.
    func testEngineThreeChangesOnlyTheSaturationSlider() {
        var r = printRecipe
        XCTAssertEqual(r.film?.engine, FilmRecipe.currentEngine)
        r.film?.engine = 3
        var engine2 = r
        engine2.film?.engine = 2
        XCTAssertLessThan(maxDiff(pixels(engine2), pixels(r)), 1e-4, "engine 3 must render like engine 2 at Saturation 0")
        r.saturation = 60
        engine2.saturation = 60
        XCTAssertGreaterThan(maxDiff(pixels(engine2), pixels(r)), 0.01, "engine 3's Saturation slider should differ")
        // ...and in the right direction: on a rich color, engine 3's slider is darker (dyes),
        // engine 2's brighter.
        func luminance(_ recipe: EditRecipe) -> Float {
            var rr = recipe
            rr.grain = 0
            let red = CIImage(color: CIColor(red: 0.8, green: 0.25, blue: 0.12)).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
            let out = EditPipeline.apply(rr, to: red, developedFromRAW: false)
            let rect = CGRect(x: 0, y: 0, width: 8, height: 8)
            var px = [Float](repeating: 0, count: 8 * 8 * 4)
            EditPipeline.context.render(out.cropped(to: rect), toBitmap: &px, rowBytes: 8 * 16, bounds: rect,
                                        format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2]
        }
        XCTAssertLessThan(luminance(r), luminance(engine2), "engine 3's Saturation should darken a rich red")
        var unversioned = r
        unversioned.film?.engine = nil
        var engine1 = r
        engine1.film?.engine = 1
        XCTAssertLessThan(maxDiff(pixels(engine1), pixels(unversioned)), 1e-4, "no engine must render as engine 1")
    }

    func testPickingTheLookAgainMovesToTheNewestTuning() {
        var r = printRecipe
        var older = FilmStock.printLook
        older.exposure += 1
        r.film?.tuning = older
        Look.printLook.apply(&r)
        XCTAssertEqual(r.film?.tuning, FilmStock.printLook, "Re-picking a look should pin its current tuning")
    }

    /// Picking a film look leaves the develop exposure to the photo's RAW type (settled by
    /// `withFilmDevelopExposure`): natural for its scene light and RAW type.
    func testFilmLooksLeaveTheRAWExposureToThePhoto() {
        for look in Look.all { XCTAssertNil(look.recipe.rawFilmExposure, "\(look.id)") }
        XCTAssertEqual(printRecipe.withFilmDevelopExposure(hasRAW: true, bayer: false, ev100: 10).rawFilmExposure,
                       (EditRecipe.filmRAWExposure(bayer: false, ev100: 10) * 100).rounded() / 100)
        XCTAssertEqual(printRecipe.withFilmDevelopExposure(hasRAW: true, bayer: true, ev100: 10).rawFilmExposure,
                       (EditRecipe.filmRAWExposure(bayer: true, ev100: 10) * 100).rounded() / 100)
        // A photo's value (a viewfinder match, an older pin) stays until the look is picked
        // again, which leaves it to the RAW type again.
        var older = printRecipe
        older.rawFilmExposure = 2.31
        var edited = older
        edited.resetTone()
        XCTAssertEqual(edited.rawFilmExposure, 2.31, "Resetting tone keeps the photo's develop exposure")
        Look.printLook.apply(&edited)
        XCTAssertNil(edited.rawFilmExposure)
        // Pasting a film look leaves it to the target's RAW; pasting a plain one keeps it.
        var target = EditRecipe()
        target.rawFilmExposure = 0.5
        XCTAssertNil(printRecipe.look(appliedTo: target).rawFilmExposure)
        XCTAssertEqual(EditRecipe().look(appliedTo: target).rawFilmExposure, 0.5)
    }
}
