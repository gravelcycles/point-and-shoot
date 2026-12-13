import CoreImage
import ImageIO
import XCTest
@testable import PointAndShoot

/// The Film tool (printer lights, push/pull, flashing, silver, grain colour, halation size
/// and colour) and the extras for every look (colour grading, tone curve, dehaze, masks).
final class ExtraControlsTests: XCTestCase {
    private var printRecipe: EditRecipe { Look.printLook.recipe }

    private func image() -> CIImage {
        CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 64, y: 48),
            "inputColor0": CIColor(red: 0.05, green: 0.05, blue: 0.08),
            "inputColor1": CIColor(red: 0.95, green: 0.8, blue: 0.6),
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
    }

    private func pixels(_ recipe: EditRecipe) -> [Float] {
        var r = recipe
        r.grain = 0
        let out = EditPipeline.apply(r, to: image(), developedFromRAW: false)
        let rect = CGRect(x: 0, y: 0, width: 64, height: 48)
        var buf = [Float](repeating: 0, count: 64 * 48 * 4)
        EditPipeline.context.render(out.cropped(to: rect), toBitmap: &buf, rowBytes: 64 * 16, bounds: rect,
                                    format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return buf
    }

    private func maxDiff(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { max($0, abs($1.0 - $1.1)) }
    }

    /// Untouched, none of the new controls changes anything: their fields stay nil and the
    /// film's controls are the plain ones.
    func testEveryNewControlIsOffByDefault() {
        let r = printRecipe
        for a in Adjustment.filmTool + Adjustment.extras {
            var moved = r
            moved[keyPath: a.keyPath] = EditRecipe()[keyPath: a.keyPath]
            XCTAssertEqual(moved, r, "\(a.id): setting its default changed the edit")
        }
        var c = r.filmControls
        c.pivot = 0
        XCTAssertEqual(c.printerR, 0); XCTAssertEqual(c.push, 0); XCTAssertEqual(c.flash, 0); XCTAssertEqual(c.silver, 0)
        XCTAssertTrue(r.gradeParams.isIdentity)
        let data = try! JSONEncoder().encode(EditRecipe())
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("dehaze") || json.contains("gradeShadowHue") || json.contains("localTone")
                       || json.contains("appleTone"), "unset extras must not be stored")
    }

    /// Local Tone on two big flat halves: far from the edge, the dark half comes up and the
    /// bright half goes down by the reference gain (so CIGammaAdjust's negative power and the
    /// area average do what the formula says), every pixel stays finite and opaque, and the
    /// dark half's gain at full strength is capped.
    func testLocalToneDodgesAndBurns() {
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let w: CGFloat = 1000, h: CGFloat = 400
        let d = 0.02, b = 0.8
        func flat(_ v: Double, _ rect: CGRect) -> CIImage {
            CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: linear)!).cropped(to: rect)
        }
        let img = flat(b, CGRect(x: w / 2, y: 0, width: w / 2, height: h))
            .composited(over: flat(d, CGRect(x: 0, y: 0, width: w / 2, height: h)))
        func at(_ out: CIImage, _ x: CGFloat) -> [Float] {
            var px = [Float](repeating: 0, count: 4)
            EditPipeline.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: h / 2, width: 1, height: 1),
                                        format: .RGBAf, colorSpace: nil)
            return px
        }
        let p = ExtraGrades.localTonePower
        let average = pow((pow(d, p) + pow(b, p)) / 2, 1 / p)
        for amount in [0.5, 1.0] {
            let out = ExtraGrades.localTone(img, amount: amount, sceneLinear: true, unit: w / 1000)
            XCTAssertEqual(out.extent, img.extent)
            let dark = at(out, 250), bright = at(out, 750)
            let gd = ExtraGrades.localToneGain(region: d, average: average, amount: amount, sceneLinear: true)
            let gb = ExtraGrades.localToneGain(region: b, average: average, amount: amount, sceneLinear: true)
            XCTAssertGreaterThan(gd, 1.5); XCTAssertLessThan(gb, 0.8)
            XCTAssertEqual(Double(dark[0]) / d, gd, accuracy: gd * 0.04, "dark half at \(amount)")
            XCTAssertEqual(Double(bright[0]) / b, gb, accuracy: gb * 0.04, "bright half at \(amount)")
            XCTAssertEqual(dark[3], 1, accuracy: 1e-4); XCTAssertEqual(bright[3], 1, accuracy: 1e-4)
            for x in stride(from: CGFloat(0), to: w, by: 25) {
                XCTAssertTrue(at(out, x).allSatisfy(\.isFinite), "finite at \(x)")
            }
        }
        XCTAssertEqual(ExtraGrades.localToneGain(region: 1e-6, average: 1, amount: 1, sceneLinear: true),
                       pow(2, ExtraGrades.localToneLimit), accuracy: 1e-9)
        XCTAssertLessThan(ExtraGrades.localToneGain(region: d, average: average, amount: 1, sceneLinear: false),
                          ExtraGrades.localToneGain(region: d, average: average, amount: 1, sceneLinear: true))
        // Through the whole edit, on a film look and on Original: older grades that used it
        // still render with it (its slider left the editor in 2026-12).
        for start in [EditRecipe(), printRecipe] {
            var r = start
            r.localTone = 80
            XCTAssertGreaterThan(maxDiff(pixels(r), pixels(start)), 0.01)
        }
        // No slider any more: like Subject, a look change clears it, and a look never sets it.
        var r = EditRecipe()
        r.localTone = 60
        for look in Look.all { XCTAssertNil(r.withLook(look).localTone, look.id) }
        for look in Look.all { XCTAssertNil(look.recipe.localTone, look.id) }
    }

    /// Highlight Recovery (the owner: "the sky oftentimes goes white"): off by default; on,
    /// the bright end of the grey scale comes down and spreads out (clouds 3–4 stops over grey
    /// get more levels between them) while grey and the shadows stay; the RAW develop keeps
    /// headroom; and it renders. (Measured, encoded luminance 3 → 6 stops over grey: Punch
    /// 0.96–0.99 → 0.81–0.91, Phromagraph 0.86–0.94 → 0.69–0.80.)
    func testHighlightRecovery() {
        XCTAssertEqual(printRecipe.filmControls.recovery, 0)
        var r = printRecipe
        r.highlightRecoveryValue = 100
        XCTAssertEqual(r.filmControls.recovery, 1)
        XCTAssertTrue(r.filmControls.shiftsExposure)
        let c = r.filmControls
        XCTAssertGreaterThan(c.exposureShift(-1) - FilmControls(toneRegions: true).exposureShift(-1), -0.02)
        XCTAssertEqual(FilmControls(recovery: 1).exposureShift(4), -0.75 * (3 + 0.5 * log1p(exp(-6))), accuracy: 1e-9)
        XCTAssertTrue(FilmControls(recovery: 1).exposureShift(1e6).isFinite)
        func encoded(_ v: (Double, Double, Double)) -> Double {
            let y = 0.2290 * v.0 + 0.6917 * v.1 + 0.0793 * v.2
            return y <= 0.0031308 ? 12.92 * y : 1.055 * pow(y, 1 / 2.4) - 0.055
        }
        for id in ["punch", "phromagraph", "print"] {
            let stock = FilmStock.named(id)
            let base = FilmControls(subtractiveSaturation: true, strongTone: true, toneRegions: true)
            var on = base
            on.recovery = 1
            // 3 and 6 stops over grey: the range a bright cloudy sky spans.
            let off = FilmLUT.neutralRamp(stops: [-1, 0, 3, 6], stock: stock, controls: base).map(encoded)
            let rec = FilmLUT.neutralRamp(stops: [-1, 0, 3, 6], stock: stock, controls: on).map(encoded)
            XCTAssertEqual(rec[0], off[0], accuracy: 0.01, "\(id): shadows stay")
            XCTAssertEqual(rec[1], off[1], accuracy: 0.02, "\(id): grey stays")
            XCTAssertLessThan(rec[3], off[3] - 0.05, "\(id): a bright sky comes down from white")
            XCTAssertGreaterThan(rec[3] - rec[2], (off[3] - off[2]) * 1.2, "\(id): clouds get more levels")
        }
        // The plain RAW develop keeps headroom (applied after it instead); Apple Tone doesn't.
        r.film?.engine = FilmLUT.currentEngine
        r.rawFilmExposure = 1.5
        r.exposure = 0
        let split = EditPipeline.rawExposureSplit(r)
        XCTAssertEqual(split.develop, 1.5 - EditPipeline.recoveryHeadroom, accuracy: 1e-9)
        XCTAssertEqual(split.develop + split.after, 1.5, accuracy: 1e-9)
        var apple = r
        apple.appleToneValue = true
        XCTAssertEqual(EditPipeline.rawExposureSplit(apple).after, 0, accuracy: 1e-9)
        // Sky Exposure alone keeps the headroom too: a clipped sky darkened is only grey.
        var skyOnly = r
        skyOnly.highlightRecoveryValue = 0
        skyOnly.skyExposureValue = -50
        XCTAssertEqual(EditPipeline.rawExposureSplit(skyOnly).after, EditPipeline.recoveryHeadroom, accuracy: 1e-9)
        skyOnly.skyExposureValue = 0
        XCTAssertEqual(EditPipeline.rawExposureSplit(skyOnly).after, 0, accuracy: 1e-9, "nothing on: as before")
        var original = EditRecipe()
        original.highlightRecoveryValue = 100
        XCTAssertFalse(original.recoversHighlights)
        XCTAssertEqual(EditPipeline.rawExposureSplit(original).after, 0, accuracy: 1e-9)
        // Through the whole edit: the bright end of the test gradient comes down.
        var start = printRecipe
        start.grain = 0
        var moved = start
        moved.highlightRecoveryValue = 100
        func brightest(_ px: [Float]) -> Float { stride(from: 1, to: px.count, by: 4).map { px[$0] }.max() ?? 0 }
        XCTAssertLessThan(brightest(pixels(moved)), brightest(pixels(start)) - 0.01, "the brightest corner prints darker")
    }

    /// Under a film look Sky Exposure acts before the film (a graduated ND): a bright, pale
    /// sky at the top darkens through the film, the dark ground below stays.
    func testFilmSkyExposureActsBeforeTheFilm() {
        let sky = CIImage(color: CIColor(red: 0.8, green: 0.86, blue: 0.95)).cropped(to: CGRect(x: 0, y: 75, width: 200, height: 75))
        let ground = CIImage(color: CIColor(red: 0.12, green: 0.1, blue: 0.08)).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 75))
        let img = sky.composited(over: ground)
        func at(_ r: EditRecipe, _ y: CGFloat) -> Float {
            let out = EditPipeline.apply(r, to: img, developedFromRAW: false)
            var px = [Float](repeating: 0, count: 4)
            EditPipeline.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 100, y: y, width: 1, height: 1),
                                        format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2]
        }
        var start = printRecipe
        start.grain = 0
        var darker = start
        darker.skyExposureValue = -100
        XCTAssertLessThan(at(darker, 140), at(start, 140) - 0.05, "the sky darkens")
        XCTAssertEqual(at(darker, 10), at(start, 10), accuracy: 0.01, "the ground stays")
    }

    /// Apple Tone: a film look's RAW develops with Apple's rendering at the viewfinder's
    /// brightness instead of the film's develop exposure, it survives picking another look,
    /// and older edits (and Original) are untouched.
    func testAppleToneDevelop() {
        var r = printRecipe
        r.film?.engine = FilmLUT.currentEngine
        r.rawFilmExposure = 1.5
        r.exposure = 25
        XCTAssertFalse(r.printsAppleRender)
        XCTAssertEqual(EditPipeline.rawExposureSplit(r).develop, 2.0, accuracy: 1e-9)
        r.appleToneValue = true
        XCTAssertTrue(r.printsAppleRender)
        XCTAssertEqual(EditPipeline.rawExposureSplit(r).develop, 0.5, accuracy: 1e-9, "no film develop exposure")
        // Without EXIF the scene counts as EV 10, where the viewfinder sits a touch under Apple.
        XCTAssertEqual(EditPipeline.appleToneExposure(properties: nil), ViewfinderMatch.correction(ev100: 10), accuracy: 1e-9)
        XCTAssertLessThan(EditPipeline.appleToneExposure(properties: nil), 0)
        let exif: [AnyHashable: Any] = [kCGImagePropertyExifDictionary as String: [
            kCGImagePropertyExifISOSpeedRatings as String: [50.0],
            kCGImagePropertyExifExposureTime as String: 1.0 / 4000,
            kCGImagePropertyExifFNumber as String: 1.6,
        ] as [String: Any]]
        let ev = EditPipeline.ev100(properties: exif)!
        XCTAssertEqual(ev, log2(1.6 * 1.6 * 4000) + 1, accuracy: 1e-9)
        XCTAssertEqual(EditPipeline.appleToneExposure(properties: exif), ViewfinderMatch.correction(ev100: ev), accuracy: 1e-9)
        XCTAssertLessThan(EditPipeline.appleToneExposure(properties: exif), EditRecipe.naturalBias, "a bright day comes down")
        // Kept when the look changes, like the RAW develop's settings.
        let other = Look.all.first { $0.recipe.film != nil && $0.id != r.look }!
        XCTAssertEqual(r.withLook(other).appleTone, true)
        // Engine 1 (its un-render never saw a RAW) and Original ignore it.
        var old = r
        old.film?.engine = 1
        XCTAssertFalse(old.printsAppleRender)
        var original = EditRecipe()
        original.appleToneValue = true
        XCTAssertFalse(original.printsAppleRender)
        // Older edits decode with it off.
        let decoded = EditRecipe.decodeSaved(try! JSONEncoder().encode(printRecipe))
        XCTAssertNil(decoded?.appleTone); XCTAssertNil(decoded?.localTone)
    }

    /// Each film control moves the neutral scale the way it should.
    func testFilmToolDirections() {
        let stock = FilmStock.printLook
        func grey(_ c: FilmControls, _ stops: Double = 0) -> (Double, Double, Double) {
            FilmLUT.neutralResponse(stops: stops, stock: stock, controls: c)
        }
        let base = grey(FilmControls())
        var warm = FilmControls()
        (warm.printerR, warm.printerG, warm.printerB) = FilmControls.printerLights(warm: 1, magenta: 0)
        let w = grey(warm)
        XCTAssertGreaterThan(w.0 / w.2, base.0 / base.2 * 1.2, "warm printer lights should warm grey")
        var push = FilmControls()
        push.push = 2
        XCTAssertEqual(grey(push).1, base.1, accuracy: 1e-9, "push keeps grey")
        XCTAssertGreaterThan(grey(push, 2).1, grey(FilmControls(), 2).1, "push spreads the highlights")
        XCTAssertLessThan(grey(push, -2).1, grey(FilmControls(), -2).1, "...and deepens the shadows")
        var flash = FilmControls()
        flash.flash = 0.08
        XCTAssertGreaterThan(grey(flash, -4).1, grey(FilmControls(), -4).1 * 1.5, "flashing lifts the shadows")
        var silver = FilmControls()
        silver.silver = 1
        let red = FilmLUT.negativeDensity((0.5, 0.12, 0.06), stock: stock)
        let a = FilmLUT.display(negative: red, stock: stock), b = FilmLUT.display(negative: red, stock: stock, controls: silver)
        XCTAssertLessThan(b.0 / max(b.1, 1e-6), a.0 / max(a.1, 1e-6), "silver retention drains colour")
    }

    /// The film controls reach the render, and the print cube matches the reference math.
    func testFilmToolRendersAndMatchesTheReference() {
        var r = printRecipe
        let base = pixels(r)
        let cases: [(WritableKeyPath<EditRecipe, Double>, Double)] = [
            (\.filmPrinterWarm, 80), (\.filmPush, 80), (\.filmFlash, 100), (\.filmSilver, 100)]
        for (path, v) in cases {
            var m = r
            m[keyPath: path] = v
            XCTAssertGreaterThan(maxDiff(pixels(m), base), 0.01, "\(path) changed nothing")
        }
        r.filmSilver = 60; r.filmPush = 50; r.filmFlash = 40; r.filmPrinterMagenta = -30
        let c = r.filmControls
        let stock = FilmStock.printLook
        let cube = FilmLUT.printCube(stock: stock, controls: c)
        let n = FilmLUT.printDimension
        for (ri, gi, bi) in [(10, 20, 30), (24, 24, 24), (40, 9, 25)] {
            let step = FilmLUT.densityScale / Double(n - 1)
            let ref = FilmLUT.display(negative: (Double(ri) * step, Double(gi) * step, Double(bi) * step), stock: stock, controls: c)
            let o = ((bi * n + gi) * n + ri) * 4
            XCTAssertEqual(Double(cube[o + 1]), FilmMath.encodeSRGB(ref.1), accuracy: 2e-3, "print cube vs reference at \(ri),\(gi),\(bi)")
        }
    }

    func testGrainAndHalationShapes() {
        XCTAssertEqual(FilmPipeline.grainChroma(0.15, color: 0), 0.15)
        XCTAssertEqual(FilmPipeline.grainChroma(0.15, color: -1), 0)
        XCTAssertEqual(FilmPipeline.grainChroma(0.15, color: 1), 0.8, accuracy: 1e-12)
        let h = [0.15, 0.04, 0.005]
        XCTAssertEqual(FilmPipeline.halationStrengths(h, amount: 1, color: 0), h)
        let red = FilmPipeline.halationStrengths(h, amount: 1, color: -1)
        XCTAssertEqual(red[1], 0); XCTAssertEqual(red[2], 0)
        let white = FilmPipeline.halationStrengths(h, amount: 1, color: 1)
        XCTAssertEqual(white[1], 0.09, accuracy: 1e-12)
    }

    /// The parametric curve keeps black and white, stays monotone, and each region moves its
    /// part of the scale; tints are luminance-neutral.
    func testCurveAndTints() {
        for p in [[1.0, 1, 1, 1], [-1, -1, -1, -1], [1, -1, 1, -1]] {
            XCTAssertEqual(ExtraGrades.curve(0, p), 0)
            XCTAssertEqual(ExtraGrades.curve(1, p), 1)
        }
        XCTAssertGreaterThan(ExtraGrades.curve(0.85, [1, 0, 0, 0]), 0.85)
        XCTAssertLessThan(ExtraGrades.curve(0.15, [0, 0, 0, -1]), 0.15)
        XCTAssertEqual(ExtraGrades.curve(0.15, [1, 0, 0, 0]), 0.15, accuracy: 0.01, "Highlights barely touch the shadows")
        for hue in stride(from: 0.0, to: 360, by: 30) {
            let t = ExtraGrades.tint(hue: hue)
            XCTAssertEqual(0.2126 * t.0 + 0.7152 * t.1 + 0.0722 * t.2, 0, accuracy: 1e-9)
        }
        let cube = ExtraGrades.gradeCube(.init(curve: [0.5, -0.5, 0.5, -0.5], tints: [210, 1, 30, 0, 45, 1]))
        XCTAssertEqual(cube.count, ExtraGrades.cubeSize * ExtraGrades.cubeSize * ExtraGrades.cubeSize * 4 * 4)
    }

    /// Every extra reaches the render on any look, and the masks never fail the render
    /// (Vision may find no subject in the simulator: then it's a no-op).
    func testExtrasRender() {
        for start in [EditRecipe(), printRecipe] {
            let base = pixels(start)
            let cases: [(WritableKeyPath<EditRecipe, Double>, Double)] = [
                (\.gradeShadowAmountValue, 100), (\.gradeHighlightAmountValue, 100),
                (\.curveLightsValue, 100), (\.dehazeValue, 100), (\.dehazeValue, -100)]
            for (path, v) in cases {
                var m = start
                m[keyPath: path] = v
                XCTAssertGreaterThan(maxDiff(pixels(m), base), 0.005, "\(path) = \(v) changed nothing")
            }
            // The Subject sliders left the editor, but grades that used them still render so.
            var subject = start
            subject.subjectExposureValue = 100
            XCTAssertEqual(pixels(subject).count, base.count)
        }
    }

    /// The sky mask finds a bright blue top and ignores a warm wall below it.
    func testSkyMaskFindsTheSky() {
        let sky = CIImage(color: CIColor(red: 0.45, green: 0.62, blue: 0.9)).cropped(to: CGRect(x: 0, y: 24, width: 64, height: 24))
        let wall = CIImage(color: CIColor(red: 0.8, green: 0.5, blue: 0.3)).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 24))
        let img = sky.composited(over: wall)
        let mask = ExtraGrades.skyMask(img, unit: 0.064)
        func mean(_ rect: CGRect) -> Float {
            var px = [Float](repeating: 0, count: Int(rect.width * rect.height) * 4)
            EditPipeline.context.render(mask, toBitmap: &px, rowBytes: Int(rect.width) * 16, bounds: rect,
                                        format: .RGBAf, colorSpace: nil)
            return stride(from: 0, to: px.count, by: 4).reduce(0) { $0 + px[$1] } / Float(px.count / 4)
        }
        XCTAssertGreaterThan(mean(CGRect(x: 0, y: 40, width: 64, height: 8)), 0.4, "the sky at the top")
        XCTAssertLessThan(mean(CGRect(x: 0, y: 0, width: 64, height: 12)), 0.1, "not the warm wall")
    }

    /// The colour mixer visibly changes its colour family, on a saturated and on a muted
    /// colour, with and without a film look (the owner saw no difference on device).
    func testMixerChangesItsColours() {
        func render(_ r: EditRecipe, _ c: CIColor) -> [Float] {
            let img = CIImage(color: c).cropped(to: CGRect(x: 0, y: 0, width: 8, height: 8))
            let out = EditPipeline.apply(r, to: img, developedFromRAW: false)
            var px = [Float](repeating: 0, count: 8 * 8 * 4)
            EditPipeline.context.render(out.cropped(to: img.extent), toBitmap: &px, rowBytes: 8 * 16, bounds: img.extent,
                                        format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return Array(px[0..<3])
        }
        for start in [EditRecipe(), printRecipe] {
            var start = start
            start.grain = 0
            for (colour, band) in [(CIColor(red: 0.8, green: 0.2, blue: 0.1), ColorBand.red),
                                   (CIColor(red: 0.62, green: 0.55, blue: 0.48), .orange)] {
                let base = render(start, colour)
                for k in 0..<3 {
                    var r = start
                    r.mixerValues[band.rawValue * 3 + k] = 100
                    let moved = render(r, colour)
                    let d = zip(moved, base).map { abs($0 - $1) }.max() ?? 0
                    XCTAssertGreaterThan(d, 0.02, "\(band) channel \(k) on \(start.look ?? "original"): \(base) → \(moved)")
                }
            }
        }
    }

    /// Every slider and toggle has an ⓘ explanation (the colour mixer's per-band sliders are
    /// covered by the band picker's).
    /// The owner: "it should be Apple tone on off and then a slider for it ... like the old
    /// control. The old control used to work, the new control does not." The switch puts a
    /// film look on Apple's own rendering (the classic path); Amount is its local tone mapping.
    func testAppleToneSwitchAndAmount() {
        var film = Look.all.first { $0.id == "phromagraph" }!.recipe
        XCTAssertFalse(film.appleToneOn)
        film.appleToneOn = true
        XCTAssertTrue(film.printsAppleRender, "on prints Apple's rendering")
        XCTAssertFalse(film.usesAppleToneMap)
        XCTAssertEqual(film.appleToneAmount, 100, "on starts at all of Apple Tone")
        XCTAssertFalse(film.blendsAppleTone)
        let localTone = film.rawLocalTone
        film.appleToneAmount = 40
        XCTAssertEqual(film.appleToneMix, 40, "Amount blends off → on under a film look")
        XCTAssertEqual(film.rawLocalTone, localTone, "it no longer moves Apple's local tone mapping")
        XCTAssertTrue(film.printsAppleRender)
        XCTAssertTrue(film.blendsAppleTone)
        XCTAssertFalse(film.withoutAppleTone.printsAppleRender)
        XCTAssertNil(film.withoutAppleTone.appleToneMix)
        film.appleToneAmount = 100
        XCTAssertNil(film.appleToneMix, "100 is stored as nil: a classic edit")
        film.appleToneAmount = 30
        film.appleToneOn = false
        XCTAssertFalse(film.printsAppleRender)
        XCTAssertFalse(film.appleToneOn)
        XCTAssertNil(film.appleToneMix, "off forgets the Amount; on starts at 100 again")

        // A gain-map edit (the strength) reads as on, at its strength; moving Amount moves it
        // to the switch's render.
        var mapped = Look.all.first { $0.id == "phromagraph" }!.recipe
        mapped.appleToneStrength = 70
        XCTAssertTrue(mapped.appleToneOn)
        XCTAssertEqual(mapped.appleToneAmount, 70)
        XCTAssertTrue(mapped.usesAppleToneMap, "it renders as before until touched")
        mapped.appleToneAmount = 60
        XCTAssertNil(mapped.appleToneStrength)
        XCTAssertTrue(mapped.printsAppleRender)
        XCTAssertEqual(mapped.appleToneMix, 60)

        // Original: Apple's local tone mapping in the develop.
        var original = EditRecipe()
        original.rawLocalTone = 80
        XCTAssertTrue(original.appleToneOn)
        original.appleToneOn = false
        XCTAssertEqual(original.rawLocalTone, 0)
        XCTAssertFalse(original.appleToneOn)
        XCTAssertFalse(original.printsAppleRender, "Original never prints through the film")
        original.appleToneAmount = 35
        XCTAssertEqual(original.rawLocalTone, 35, "Original's Amount is Apple's local tone mapping")
        XCTAssertNil(original.appleToneMix)
        XCTAssertFalse(original.blendsAppleTone)
    }

    /// Apple Tone's Amount under a film look runs from the photo with Apple Tone off (0) to on
    /// (100): the finished renders, blended (the owner: the slider "doesn't go b/w before apple
    /// tone and after apple tone"). Two flat stand-ins for the two develops (the simulator
    /// decodes no RAW).
    func testAppleToneAmountBlendsOffAndOn() throws {
        var r = Look.all.first { $0.id == "phromagraph" }!.recipe
        r.appleToneOn = true
        let rect = CGRect(x: 0, y: 0, width: 64, height: 64)
        let offBase = CIImage(color: CIColor(red: 0.05, green: 0.05, blue: 0.05)).cropped(to: rect)
        let onBase = CIImage(color: CIColor(red: 0.6, green: 0.6, blue: 0.6)).cropped(to: rect)
        func luma(_ image: CIImage) -> Double {
            var px = [Float](repeating: 0, count: 4)
            let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
            EditPipeline.context.render(avg, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                        format: .RGBAf, colorSpace: nil)
            return Double(px[0] + px[1] + px[2]) / 3
        }
        let off = luma(EditPipeline.apply(r.withoutAppleTone, to: offBase, developedFromRAW: true))
        let on = luma(EditPipeline.apply(r, to: onBase, developedFromRAW: true))
        XCTAssertGreaterThan(on - off, 0.1, "the stand-ins differ")
        // At 100 the off develop isn't used at all: the classic render.
        XCTAssertEqual(luma(EditPipeline.apply(r, to: onBase, developedFromRAW: true, appleToneOff: offBase)), on, accuracy: 1e-4)
        for amount in [0.0, 25, 50, 75] {
            r.appleToneAmount = amount
            let blended = luma(EditPipeline.apply(r, to: onBase, developedFromRAW: true, appleToneOff: offBase))
            XCTAssertEqual(blended, off + (on - off) * amount / 100, accuracy: 0.01, "Amount \(amount)")
        }
    }

    func testEveryControlIsExplained() {
        let all = Adjustment.tune + Adjustment.details + Adjustment.filmDetails + Adjustment.raw
            + Adjustment.filmTool + Adjustment.extras
        for a in all {
            XCTAssertNotNil(EditorHelp.controls[a.id], "\(a.id) has no ⓘ text")
        }
        for id in ["mono", "pixelGrain", "mixerBands", "mixerChannel", "appleTone", "appleToneOn", "appleToneAmount",
                   "highlightRecovery"] {
            XCTAssertNotNil(EditorHelp.controls[id], id)
        }
        // Apple Tone reads differently on film looks (a gain map) and Original (Apple's own).
        XCTAssertNotNil(EditorHelp.controls["appleTone"]?.film)
        for tab in ["contrast", "shadowHighlight", "grain", "printer", "process", "silver", "curveLights", "sky", "local", "recovery"] {
            XCTAssertNotNil(EditorHelp.together(tab, isFilm: true), tab)
        }
        XCTAssertNotNil(EditorHelp.together("local", isFilm: false))
        // Local Tone and Tone → RAW (Apple Local Tone, Film Contrast) left the editor
        // (2026-12, "remove our own local tone ... and remove the other RAW feature"): no
        // slider, no text. Their recipe fields still decode and render.
        for id in ["localTone", "rawLTM", "rawBoost"] {
            XCTAssertNil(Adjustment.catalog[id], id)
            XCTAssertNil(EditorHelp.controls[id], id)
        }
        XCTAssertNil(EditorHelp.together("raw", isFilm: true))
        // The Subject mask left the editor ("remove tone->subject"): no slider, no text.
        for id in ["subjectExposure", "subjectSaturation"] {
            XCTAssertNil(Adjustment.catalog[id], id)
            XCTAssertNil(EditorHelp.controls[id], id)
        }
        XCTAssertNil(EditorHelp.together("subject", isFilm: false))
        // Short and for a photographer: no entry runs past three sentences' worth.
        for (id, entry) in EditorHelp.controls {
            for text in [entry.text, entry.film].compactMap({ $0 }) {
                XCTAssertLessThan(text.count, 420, "\(id): keep it to one to three sentences")
                XCTAssertFalse(text.contains("Subject") || text.contains("Print mode"), id)
            }
        }
    }

    func testEditorExtrasStorage() {
        XCTAssertEqual(EditorExtra.hidden(""), [])
        let stored = EditorExtra.store([.masks, .printer])
        XCTAssertEqual(stored, "masks,printer")
        XCTAssertEqual(EditorExtra.hidden(stored), [.masks, .printer])
        XCTAssertEqual(EditorExtra.hidden("masks,unknown"), [.masks])
        XCTAssertEqual(EditorExtra.allCases.filter(\.isFilm).count, 4)
    }
}
