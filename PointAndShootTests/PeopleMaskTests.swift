import CoreImage
import XCTest
@testable import PointAndShoot

/// People and Foreground (Tone → Light; the owner: "lift the faces and maybe, the foreground
/// overall", then "the whole people in the foreground, not just the face"): the recipe fields,
/// the mask math, the masks following the photo's geometry, and the lift through the pipeline.
/// Vision runs on synthetic images only where it can; the rest uses synthetic masks.
final class PeopleMaskTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    private func flat(_ r: Double, _ g: Double, _ b: Double, _ rect: CGRect) -> CIImage {
        CIImage(color: CIColor(red: r, green: g, blue: b, colorSpace: linear)!).cropped(to: rect)
    }

    /// Linear pixel (the working space) at a point.
    private func pixel(_ image: CIImage, _ x: CGFloat, _ y: CGFloat) -> [Float] {
        var px = [Float](repeating: 0, count: 4)
        EditPipeline.context.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: nil)
        return px
    }

    private func luminance(_ px: [Float]) -> Float { 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2] }

    private func chroma(_ px: [Float]) -> Float { (px[0...2].max() ?? 0) - (px[0...2].min() ?? 0) }

    private var filmRecipe: EditRecipe {
        var r = Look.printLook.recipe
        r.grain = 0
        r.film?.halation = 0
        r.film?.engine = FilmLUT.currentEngine
        return r
    }

    /// Synthetic masks: a person filling the left half of a `w` × `h` map (row 0 the top), a
    /// face in its upper part.
    private func leftPerson(_ w: Int = 40, _ h: Int = 30) -> PeopleMask.Map {
        var matte = [Float](repeating: 0, count: w * h)
        for j in 0..<h { for i in 0..<(w / 2) { matte[j * w + i] = 1 } }
        let face = PeopleMask.Face(x: 0.15, y: 0.55, width: 0.2, height: 0.25)
        return PeopleMask.compose(person: matte, faces: [face], width: w, height: h)
    }

    // MARK: Recipe

    func testRecipeFieldsAreOffByDefaultAndOlderGradesDecode() throws {
        var r = EditRecipe()
        XCTAssertNil(r.peopleExposure); XCTAssertNil(r.foregroundExposure)
        XCTAssertFalse(r.usesPeopleMasks)
        r.peopleExposureValue = 0
        XCTAssertNil(r.peopleExposure, "0 is stored as nil")
        let json = String(decoding: try JSONEncoder().encode(EditRecipe()), as: UTF8.self)
        XCTAssertFalse(json.contains("peopleExposure") || json.contains("foregroundExposure"), "unset fields aren't stored")

        r = filmRecipe
        r.peopleExposureValue = 60
        r.foregroundExposureValue = -40
        XCTAssertTrue(r.usesPeopleMasks)
        let data = try JSONEncoder().encode(r)
        XCTAssertEqual(EditRecipe.decodeSaved(data), r, "a grade with the new keys round-trips")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["peopleExposure", "foregroundExposure"] {
            var older = object
            older.removeValue(forKey: key)
            let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONSerialization.data(withJSONObject: older)), key)
            XCTAssertNil(key == "peopleExposure" ? decoded.peopleExposure : decoded.foregroundExposure, key)
        }
        object.removeValue(forKey: "peopleExposure")
        object.removeValue(forKey: "foregroundExposure")
        let old = try XCTUnwrap(EditRecipe.decodeSaved(try JSONSerialization.data(withJSONObject: object)))
        XCTAssertFalse(old.usesPeopleMasks, "an older grade renders as before")
    }

    /// Like Sky Exposure: carried by Copy/Paste Grade and the Default Grade, cleared by a look
    /// change (and so by Apply Look).
    func testCarriedLikeTheSky() throws {
        var r = filmRecipe
        r.peopleExposureValue = 60
        r.foregroundExposureValue = 40
        r.skyExposureValue = -30
        let pasted = r.look(appliedTo: EditRecipe())
        XCTAssertEqual(pasted.peopleExposure, 60); XCTAssertEqual(pasted.foregroundExposure, 40)
        XCTAssertEqual(r.asDefaultGrade.peopleExposure, 60); XCTAssertEqual(r.asDefaultGrade.foregroundExposure, 40)
        let moved = r.withLook(try XCTUnwrap(Look.named("noir")))
        XCTAssertNil(moved.skyExposure)
        XCTAssertNil(moved.peopleExposure); XCTAssertNil(moved.foregroundExposure)
        for look in Look.all { XCTAssertFalse(look.recipe.usesPeopleMasks, look.id) }
    }

    /// Darkening keeps the develop's highlight headroom (like Sky Exposure); a lift alone
    /// develops exactly as before; Original never has headroom.
    func testHeadroomOnlyWhenDarkening() {
        var r = filmRecipe
        r.rawFilmExposure = 1.5
        r.peopleExposureValue = 60
        r.foregroundExposureValue = 40
        XCTAssertFalse(r.recoversHighlights)
        XCTAssertEqual(EditPipeline.rawExposureSplit(r).after, 0, accuracy: 1e-9)
        r.foregroundExposureValue = -40
        XCTAssertTrue(r.recoversHighlights)
        XCTAssertEqual(EditPipeline.rawExposureSplit(r).after, EditPipeline.recoveryHeadroom, accuracy: 1e-9)
        var original = EditRecipe()
        original.peopleExposureValue = -50
        XCTAssertFalse(original.recoversHighlights)
    }

    func testControlsAreInTheEditorWithHelp() {
        for id in ["peopleExposure", "foregroundExposure"] {
            let a = Adjustment.catalog[id]
            XCTAssertNotNil(a, id)
            XCTAssertEqual(a?.range, -100...100)
            XCTAssertEqual(a?.label(50), "+1.0", "\(id) reads in stops, like Sky Exposure")
            XCTAssertNotNil(EditorHelp.controls[id]?.film, id)
        }
        XCTAssertNotNil(EditorHelp.together("light", isFilm: true))
        XCTAssertNotNil(EditorHelp.together("light", isFilm: false))
        XCTAssertNil(Adjustment.catalog["subjectExposure"], "Subject stays gone")
    }

    // MARK: Mask math

    func testFaceEllipseFromAVisionBox() {
        // A box in the lower left of a 100 × 50 map (Vision: normalized, origin bottom left).
        let face = PeopleMask.Face(x: 0.1, y: 0.2, width: 0.2, height: 0.4)
        let e = PeopleMask.ellipse(for: face, width: 100, height: 50)
        XCTAssertEqual(e.cx, 20, accuracy: 1e-9)
        XCTAssertEqual(e.cy, 20 + PeopleMask.raise * 20, accuracy: 1e-9, "moved up for the forehead")
        XCTAssertEqual(e.rx, 10 * PeopleMask.growX, accuracy: 1e-9)
        XCTAssertEqual(e.ry, 10 * PeopleMask.growY, accuracy: 1e-9)
        XCTAssertEqual(PeopleMask.weight(e, x: e.cx, y: e.cy), 1)
        XCTAssertEqual(PeopleMask.weight(e, x: e.cx + e.rx * 0.5, y: e.cy), 1, "full weight inside the rim")
        XCTAssertEqual(PeopleMask.weight(e, x: e.cx + e.rx, y: e.cy), 0, accuracy: 1e-6)
        XCTAssertEqual(PeopleMask.weight(e, x: e.cx, y: e.cy + e.ry * 1.2), 0)
        // Monotone from the centre out: a feathered rim, no ring.
        var last: Float = 2
        for k in 0...40 {
            let w = PeopleMask.weight(e, x: e.cx + e.rx * Double(k) / 40, y: e.cy)
            XCTAssertLessThanOrEqual(w, last); last = w
        }
    }

    func testCombiningRules() {
        XCTAssertEqual(PeopleMask.facesWeight(person: 0, face: 1), 0, "a face never reaches past the person")
        XCTAssertEqual(PeopleMask.facesWeight(person: 1, face: 1), 1)
        XCTAssertEqual(PeopleMask.facesWeight(person: 0.5, face: 0.5), 0.25)
        // People: the whole person at the amount, the face a quarter more, nothing outside.
        XCTAssertEqual(PeopleMask.peopleStops(1, person: 1, face: 0), 1)
        XCTAssertEqual(PeopleMask.peopleStops(1, person: 1, face: 1), 1 + PeopleMask.faceExtra)
        XCTAssertEqual(PeopleMask.peopleStops(-1, person: 0, face: 0), 0)
        XCTAssertLessThanOrEqual(PeopleMask.faceExtra, 0.5, "a face is never much brighter than its body")
        // Foreground: all but the sky, and people even against it.
        XCTAssertEqual(PeopleMask.foregroundWeight(sky: 0, person: 0), 1)
        XCTAssertEqual(PeopleMask.foregroundWeight(sky: 1, person: 0), 0)
        XCTAssertEqual(PeopleMask.foregroundWeight(sky: 1, person: 0.8), 0.8, accuracy: 1e-6)
        XCTAssertEqual(PeopleMask.foregroundWeight(sky: 0.3, person: 0.2), 0.7, accuracy: 1e-6)
        // Colour with the lift, never with darkening.
        XCTAssertEqual(PeopleMask.liftSaturation(stops: 1), PeopleMask.saturationPerStop, accuracy: 1e-12)
        XCTAssertEqual(PeopleMask.liftSaturation(stops: -1), 0)
        XCTAssertEqual(PeopleMask.liftSaturation(stops: 0), 0)
        // The saturation matrix keeps luminance and greys, and spreads colour.
        let m = PeopleMask.saturationMatrix(0.3)
        func apply(_ c: [Double]) -> [Double] { m.map { $0[0] * c[0] + $0[1] * c[1] + $0[2] * c[2] } }
        func y(_ c: [Double]) -> Double { 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] }
        let red = [0.6, 0.2, 0.1], out = apply(red)
        XCTAssertEqual(y(out), y(red), accuracy: 1e-12)
        XCTAssertGreaterThan(out[0] - out[2], (red[0] - red[2]) * 1.29)
        for (a, b) in zip(apply([0.4, 0.4, 0.4]), [0.4, 0.4, 0.4]) { XCTAssertEqual(a, b, accuracy: 1e-12) }
    }

    /// The lift is shaped by brightness: nothing near black, all of it from about 3 stops under
    /// grey (so a beard or a jacket's shadows stay deep), rising monotonically between; on
    /// Original's lifts it fades out again toward white.
    func testLiftWeightKeepsTheDarkestPartsDeep() {
        func w(_ stops: Double, hold: Bool = false) -> Double {
            PeopleMask.liftWeight(luminance: PeopleMask.taperGrey * pow(2, stops), holdHighlights: hold)
        }
        XCTAssertEqual(PeopleMask.liftWeight(luminance: 0, holdHighlights: false), 0)
        XCTAssertEqual(PeopleMask.liftWeight(luminance: -0.1, holdHighlights: false), 0)
        XCTAssertEqual(w(PeopleMask.taperFromStops), 0, accuracy: 1e-12)
        XCTAssertEqual(w(PeopleMask.taperFullStops), 1, accuracy: 1e-12)
        XCTAssertEqual(w(0), 1, "grey and skin get the whole lift")
        XCTAssertEqual(w(3), 1, "under a film look the film's shoulder holds the highlights")
        XCTAssertGreaterThan(w(-5), 0.2); XCTAssertLessThan(w(-5), 0.6)
        var last = -1.0
        for k in 0...120 {
            let v = w(-9 + Double(k) / 10)
            XCTAssertGreaterThanOrEqual(v, last - 1e-12); last = v
        }
        // Original's lifts: the same in the shadows and midtones, fading out to white.
        XCTAssertEqual(w(-5, hold: true), w(-5), accuracy: 1e-12)
        XCTAssertEqual(w(0, hold: true), 1, accuracy: 1e-3)
        XCTAssertLessThan(w(2, hold: true), 0.5)
        XCTAssertEqual(PeopleMask.liftWeight(luminance: 1, holdHighlights: true), 0, accuracy: 1e-9)
    }

    /// The GPU weight matches `liftWeight` on a ramp of greys, with and without the highlight
    /// hold. (A CIToneCurve smoothstep was ~0.15 off here: it works on sRGB-encoded values.)
    func testGPUWeightMatchesTheReference() {
        let stops = stride(from: -9.0, through: 2.4, by: 0.6).map { $0 }
        for hold in [false, true] {
            for st in stops {
                let y = PeopleMask.taperGrey * pow(2, st)
                let img = flat(y, y, y, CGRect(x: 0, y: 0, width: 4, height: 4))
                let gpu = pixel(PeopleMask.weight(img, holdHighlights: hold), 1, 1)
                XCTAssertEqual(Double(gpu[0]), PeopleMask.liftWeight(luminance: y, holdHighlights: hold), accuracy: 0.03,
                               "\(st) stops, hold \(hold)")
                XCTAssertEqual(gpu[3], 1, accuracy: 1e-4)
            }
        }
    }

    /// Through the pipeline: a near-black jacket in the person's mask barely moves, the skin-
    /// toned midtones get the whole stop.
    func testDeepShadowsInsideThePersonStayDeep() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 300)
        let dark = PeopleMask.taperGrey * pow(2, -7.5)
        let img = flat(dark, dark, dark, CGRect(x: 0, y: 0, width: 400, height: 150))
            .composited(over: flat(0.2, 0.14, 0.1, rect))
        var up = EditRecipe()
        up.peopleExposureValue = 50
        let images = PeopleMask.images(leftPerson())
        let a = EditPipeline.apply(EditRecipe(), to: img, developedFromRAW: false)
        let b = EditPipeline.apply(up, to: img, developedFromRAW: false, people: images)
        XCTAssertEqual(luminance(pixel(b, 60, 40)), luminance(pixel(a, 60, 40)), accuracy: Float(dark) * 0.2, "the black jacket stays black")
        XCTAssertEqual(luminance(pixel(b, 20, 220)) / luminance(pixel(a, 20, 220)), 2, accuracy: 0.05, "the midtones get the stop")
    }

    /// The guided filter fits a coarse matte to the photo: Vision's edge 4 px out into a bright
    /// sky comes back toward the dark person's real edge; flat areas stay as they were.
    func testGuidedFilterFollowsThePhotosEdge() {
        let w = 60, h = 20
        var guide = [Float](repeating: 0.9, count: w * h), matte = [Float](repeating: 0, count: w * h)
        for j in 0..<h { for i in 0..<w {
            if i < 30 { guide[j * w + i] = 0.2 }
            if i < 34 { matte[j * w + i] = 1 }
        } }
        let q = PeopleMask.guidedFilter(guide: guide, input: matte, width: w, height: h, radius: 5, eps: 1e-3)
        let row = 10 * w
        XCTAssertEqual(q[row + 10], 1, accuracy: 1e-3, "inside the person")
        XCTAssertEqual(q[row + 55], 0, accuracy: 1e-3, "far out in the sky")
        XCTAssertLessThan(q[row + 31], 0.8, "the coarse edge is pulled back to the photo's")
        XCTAssertLessThan(q[row + 31], q[row + 29] - 0.2, "with a step where the photo has one")
        XCTAssertTrue(q.allSatisfy { $0 >= 0 && $0 <= 1 })
        // The box mean is a plain average, edges clamped.
        let ramp = (0..<(5 * 4)).map { Float($0 % 5) }
        let m = PeopleMask.boxMean(ramp, width: 5, height: 4, radius: 1)
        XCTAssertEqual(m[1 * 5 + 2], 2, accuracy: 1e-6)
        XCTAssertEqual(m[0], 0.5, accuracy: 1e-6)
        XCTAssertEqual(PeopleMask.dilate([0, 0, 1, 0, 0], width: 5, height: 1, radius: 1), [0, 1, 1, 1, 0])
    }

    /// People's mask fades out around the person (the light falloff): full on the person,
    /// at most `glowWeight` just outside, gone far away; Foreground's matte has no falloff.
    func testPeopleMaskFadesOutAroundThePerson() {
        let w = 200, h = 100
        var matte = [Float](repeating: 0, count: w * h)
        for j in 0..<h { for i in 0..<100 { matte[j * w + i] = 1 } }
        let map = PeopleMask.compose(person: matte, faces: [], width: w, height: h)
        let row = 50 * w
        XCTAssertEqual(map.people[row + 50], 1, accuracy: 1e-3)
        let near = map.people[row + 104], far = map.people[row + 190]
        XCTAssertGreaterThan(near, 0.1, "the lift fades out past the silhouette")
        XCTAssertLessThanOrEqual(near, PeopleMask.glowWeight + 1e-3)
        XCTAssertLessThan(far, 0.01)
        XCTAssertLessThan(map.person[row + 104], 0.01, "Foreground's matte stops at the person")
        var last: Float = 2
        for i in 100..<200 { XCTAssertLessThanOrEqual(map.people[row + i], last + 1e-4); last = map.people[row + i] }
    }

    /// The faces mask stays inside the person; the matte is feathered (soft, never a step); the
    /// file round-trips and a replaced original invalidates it.
    func testComposeAndCache() {
        let w = 40, h = 30
        let map = leftPerson(w, h)
        XCTAssertEqual(map.faceCount, 1)
        XCTAssertEqual(map.coverage, 0.5, accuracy: 0.01)
        // The face's centre: x = 0.25 · 40 = 10; y up ≈ (0.675 + 0.03) · 30 → row ≈ 9.
        XCTAssertGreaterThan(map.faces[9 * w + 10], 0.9, "the face")
        XCTAssertLessThan(map.faces[27 * w + 10], 0.05, "the body below the face isn't face")
        XCTAssertEqual(map.faces[9 * w + 35], 0, accuracy: 1e-3, "nothing outside the person")
        XCTAssertEqual(map.person[15 * w + 5], 1, accuracy: 1e-3)
        XCTAssertEqual(map.person[15 * w + 35], 0, accuracy: 1e-3)
        let edge = map.person[15 * w + 19], beyond = map.person[15 * w + 20]
        XCTAssertTrue(edge > 0.5 && edge < 1 && beyond > 0 && beyond < 0.5, "feathered at the silhouette: \(edge), \(beyond)")
        XCTAssertEqual(PeopleMask.mapSize(width: 4032, height: 3024).width, PeopleMask.longSide)
        let stamp = AppleToneMap.FileStamp(size: 123, date: 456.5)
        let data = PeopleMask.encode(map, stamp: stamp)
        let back = PeopleMask.decode(data, stamp: stamp)
        XCTAssertEqual(back?.width, w); XCTAssertEqual(back?.faceCount, 1)
        XCTAssertLessThan(zip(back?.person ?? [], map.person).map { abs($0 - $1) }.max() ?? 1, 0.003)
        XCTAssertLessThan(zip(back?.people ?? [], map.people).map { abs($0 - $1) }.max() ?? 1, 0.003)
        XCTAssertLessThan(zip(back?.faces ?? [], map.faces).map { abs($0 - $1) }.max() ?? 1, 0.003)
        XCTAssertNil(PeopleMask.decode(data, stamp: AppleToneMap.FileStamp(size: 124, date: 456.5)))
        XCTAssertNil(PeopleMask.decode(Data(data.prefix(20)), stamp: stamp))
    }

    // MARK: Apple's mattes (a ProRAW's SubIFDs)

    private let portraitName = "urn:com:apple:photo:2018:aux:portraiteffectsmatte"
    private let skyName = "urn:com:apple:photo:2020:aux:semanticskymatte"

    /// The SubIFDs are found by SemanticName, with their strips; IFD0's orientation is read;
    /// a DNG without them has none.
    func testFindsAppleMattesBySemanticName() {
        let a = Data([1, 2, 3, 4, 5]), b = Data([9, 8, 7]), c = Data([42, 43, 44])
        let tiff = TestDNG.withSemanticImages([
            (name: portraitName, width: 4, height: 2, rowsPerStrip: 1, strips: [a, b]),
            (name: skyName, width: 4, height: 2, rowsPerStrip: 2, strips: [c]),
        ], orientation: 6)
        let portrait = DNGPatcher.semanticImage(named: portraitName, in: tiff)
        XCTAssertEqual(portrait?.width, 4); XCTAssertEqual(portrait?.height, 2)
        XCTAssertEqual(portrait?.rowsPerStrip, 1); XCTAssertEqual(portrait?.compression, 34892)
        XCTAssertEqual(portrait?.pieces, [a, b])
        XCTAssertNil(portrait?.tileWidth)
        XCTAssertEqual(DNGPatcher.semanticImage(named: skyName, in: tiff)?.pieces, [c])
        XCTAssertNil(DNGPatcher.semanticImage(named: "urn:com:apple:photo:2019:aux:semanticskinmatte", in: tiff))
        XCTAssertEqual(DNGPatcher.semanticImages(in: tiff).count, 2)
        XCTAssertEqual(DNGPatcher.orientation(in: tiff), 6)
        XCTAssertTrue(DNGPatcher.semanticImages(in: TestDNG.make()).isEmpty, "a Bayer-style DNG has no mattes")
        XCTAssertEqual(DNGPatcher.orientation(in: TestDNG.make(orientation: 3)), 3)
        XCTAssertTrue(DNGPatcher.semanticImages(in: Data([1, 2, 3])).isEmpty)
    }

    private func jpeg(_ v: Double, width: Int, height: Int) throws -> Data {
        let img = CIImage(color: CIColor(red: v, green: v, blue: v)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(EditPipeline.context.jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
    }

    /// A matte stored as two JPEG strips (white on top, black below) decodes in place, and the
    /// DNG's orientation turns it like the develop (6: the top ends up on the right).
    func testDecodesAMatteFromItsStripsAndOrientsIt() throws {
        let strips = [try jpeg(1, width: 16, height: 8), try jpeg(0, width: 16, height: 8)]
        for orientation: UInt16 in [1, 6] {
            let tiff = TestDNG.withSemanticImages([(name: portraitName, width: 16, height: 16, rowsPerStrip: 8, strips: strips)],
                                                  orientation: orientation)
            let found = try XCTUnwrap(PeopleMask.appleMatte(.person, in: tiff), "orientation \(orientation)")
            XCTAssertTrue(["ImageIO", "DNG SubIFD"].contains(found.source), found.source)
            let m = found.image
            XCTAssertEqual(m.extent, CGRect(x: 0, y: 0, width: 16, height: 16))
            if orientation == 1 {
                XCTAssertGreaterThan(pixel(m, 8, 13)[0], 0.9, "the top strip is at the top")
                XCTAssertLessThan(pixel(m, 8, 2)[0], 0.1)
            } else {
                XCTAssertGreaterThan(pixel(m, 13, 8)[0], 0.9, "orientation 6: the stored top is on the right")
                XCTAssertLessThan(pixel(m, 2, 8)[0], 0.1)
            }
        }
        XCTAssertNil(PeopleMask.appleMatte(.sky, in: TestDNG.make()), "no matte, no mask")
    }

    /// With Apple's mattes the masks come from them (no Vision): people from the portrait matte,
    /// faces from skin × people, and the sky matte kept for Foreground.
    func testBuildUsesApplesMattes() throws {
        let rect = CGRect(x: 0, y: 0, width: 320, height: 240)
        let img = flat(0.3, 0.3, 0.3, rect)
        func half(_ left: Bool, top: Bool = false) -> CIImage {
            let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1))
            let r = top ? CGRect(x: 0, y: 60, width: 160, height: 60) : CGRect(x: left ? 0 : 80, y: 0, width: 80, height: 120)
            return white.cropped(to: r).composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)))
                .cropped(to: CGRect(x: 0, y: 0, width: 160, height: 120))
        }
        let built = try XCTUnwrap(PeopleMask.build(from: img, mattes: [.person: half(true), .skin: half(true), .sky: half(false, top: true)]))
        XCTAssertTrue(built.sources.contains("people from Apple's portrait matte"), built.sources)
        XCTAssertTrue(built.sources.contains("faces from Apple's skin matte"), built.sources)
        XCTAssertTrue(built.sources.contains("sky from Apple's sky matte"), built.sources)
        let map = built.map
        let w = map.width
        XCTAssertEqual(map.width, PeopleMask.longSide)
        XCTAssertGreaterThan(map.person[(map.height / 2) * w + w / 8], 0.9, "the portrait matte's person")
        XCTAssertLessThan(map.person[(map.height / 2) * w + w * 7 / 8], 0.05)
        XCTAssertGreaterThan(map.faces[(map.height / 2) * w + w / 8], 0.9, "skin × people")
        let sky = try XCTUnwrap(map.sky)
        XCTAssertGreaterThan(sky[(map.height / 8) * w + w / 2], 0.9, "the sky matte, top")
        XCTAssertLessThan(sky[(map.height * 7 / 8) * w + w / 2], 0.05)
        let st = AppleToneMap.FileStamp(size: 9, date: 1)
        XCTAssertEqual(PeopleMask.decode(PeopleMask.encode(map, stamp: st), stamp: st)?.sky?.count, sky.count)
    }

    /// Foreground uses the photo's own sky matte when it has one: on a flat grey picture (where
    /// the colour-based sky finds nothing) the matte's sky stays and the rest lifts.
    func testForegroundUsesTheOwnSkyMatte() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 300)
        let img = flat(0.1, 0.1, 0.1, rect)
        var skyRows = [Float](repeating: 0, count: 40 * 30)
        for j in 0..<10 { for i in 0..<40 { skyRows[j * 40 + i] = 1 } }   // the top third
        var map = leftPerson()
        map.sky = skyRows
        let images = PeopleMask.images(map)
        var up = EditRecipe()
        up.foregroundExposureValue = 50
        let a = EditPipeline.apply(EditRecipe(), to: img, developedFromRAW: false)
        let b = EditPipeline.apply(up, to: img, developedFromRAW: false, people: images)
        XCTAssertEqual(luminance(pixel(b, 300, 280)), luminance(pixel(a, 300, 280)), accuracy: 0.005, "the matte's sky stays")
        XCTAssertGreaterThan(luminance(pixel(b, 300, 40)), luminance(pixel(a, 300, 40)) * 1.5, "the rest lifts")
    }

    // MARK: On the GPU

    /// The masks follow the photo: a person on the left of the develop is on the right after a
    /// half turn or a flip, and a crop to the left half is all person.
    func testMasksFollowRotationFlipAndCrop() {
        let images = PeopleMask.images(leftPerson())
        let base = CGRect(x: 0, y: 0, width: 400, height: 300)
        func sample(_ r: EditRecipe, applyCrop: Bool = true) -> (left: Float, right: Float) {
            let m = PeopleMask.framed(images.person, base: base, recipe: r, applyCrop: applyCrop)
            let e = m.extent
            return (pixel(m, e.minX + e.width * 0.1, e.midY)[0], pixel(m, e.minX + e.width * 0.9, e.midY)[0])
        }
        let plain = sample(EditRecipe())
        XCTAssertGreaterThan(plain.left, 0.95); XCTAssertLessThan(plain.right, 0.05)
        var turned = EditRecipe()
        turned.quarterTurns = 2
        let t = sample(turned)
        XCTAssertLessThan(t.left, 0.05); XCTAssertGreaterThan(t.right, 0.95)
        var flipped = EditRecipe()
        flipped.flipped = true
        let f = sample(flipped)
        XCTAssertLessThan(f.left, 0.05); XCTAssertGreaterThan(f.right, 0.95)
        var quarter = EditRecipe()
        quarter.quarterTurns = 1
        XCTAssertEqual(PeopleMask.framed(images.person, base: base, recipe: quarter, applyCrop: true).extent.size,
                       CGSize(width: 300, height: 400), "a quarter turn swaps the frame, like the photo's")
        var cropped = EditRecipe()
        cropped.crop = CGRect(x: 0, y: 0, width: 0.4, height: 1)
        let c = sample(cropped)
        XCTAssertGreaterThan(c.left, 0.95); XCTAssertGreaterThan(c.right, 0.95)
        XCTAssertLessThan(sample(cropped, applyCrop: false).right, 0.05, "the crop tool's uncropped view")
    }

    /// People through the whole edit, on Original and a film look: the person comes up and gets
    /// a little more colour, the background stays, darkening adds no colour, and without masks
    /// (not built yet) or in the live viewfinder nothing changes.
    func testPeopleLiftThroughThePipeline() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 300)
        let img = flat(0.10, 0.06, 0.04, rect)
        let images = PeopleMask.images(leftPerson())
        for start in [EditRecipe(), filmRecipe] {
            let name = start.film == nil ? "Original" : "film"
            func out(_ r: EditRecipe, _ people: PeopleMask.Images?, live: Bool = false) -> CIImage {
                EditPipeline.apply(r, to: img, developedFromRAW: false, animateGrain: live, people: people)
            }
            var up = start
            up.peopleExposureValue = 50
            let a = out(start, images), b = out(up, images)
            let body = (x: CGFloat(60), y: CGFloat(40)), bg = (x: CGFloat(340), y: CGFloat(150))
            XCTAssertGreaterThan(luminance(pixel(b, body.x, body.y)), luminance(pixel(a, body.x, body.y)) * 1.3, "\(name): the body comes up")
            XCTAssertEqual(luminance(pixel(b, bg.x, bg.y)), luminance(pixel(a, bg.x, bg.y)), accuracy: 0.003, "\(name): the background stays")
            if start.film == nil {
                // Exactly a stop on Original's linear light, with more colour about the same luminance.
                let pa = pixel(a, body.x, body.y), pb = pixel(b, body.x, body.y)
                XCTAssertEqual(luminance(pb) / luminance(pa), 2, accuracy: 0.05)
                XCTAssertGreaterThan(chroma(pb) / luminance(pb), chroma(pa) / luminance(pa) * 1.1, "more colour with the lift")
                var down = start
                down.peopleExposureValue = -50
                let pd = pixel(out(down, images), body.x, body.y)
                XCTAssertEqual(chroma(pd) / luminance(pd), chroma(pa) / luminance(pa), accuracy: 0.02, "darkening adds no colour")
            }
            XCTAssertEqual(luminance(pixel(out(up, nil), body.x, body.y)), luminance(pixel(a, body.x, body.y)),
                           accuracy: 1e-4, "\(name): no masks yet, no lift")
            XCTAssertEqual(luminance(pixel(out(up, images, live: true), body.x, body.y)), luminance(pixel(out(start, images, live: true), body.x, body.y)),
                           accuracy: 1e-4, "\(name): never in the live viewfinder")
        }
    }

    /// Foreground: a pale sky over dark ground; the ground comes up, the sky stays, on Original
    /// and under a film look (where it uses the film's own sky, like Sky Exposure).
    func testForegroundLiftsAllButTheSky() {
        // The colours `testFilmSkyExposureActsBeforeTheFilm` uses (sRGB).
        let sky = CIImage(color: CIColor(red: 0.8, green: 0.86, blue: 0.95)).cropped(to: CGRect(x: 0, y: 75, width: 200, height: 75))
        let ground = CIImage(color: CIColor(red: 0.12, green: 0.1, blue: 0.08)).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 75))
        let img = sky.composited(over: ground)
        for start in [EditRecipe(), filmRecipe] {
            let name = start.film == nil ? "Original" : "film"
            var up = start
            up.foregroundExposureValue = 100
            let a = EditPipeline.apply(start, to: img, developedFromRAW: false)
            let b = EditPipeline.apply(up, to: img, developedFromRAW: false)
            XCTAssertGreaterThan(luminance(pixel(b, 100, 10)), luminance(pixel(a, 100, 10)) * 1.3, "\(name): the ground comes up")
            let skyBefore = luminance(pixel(a, 100, 140))
            XCTAssertEqual(luminance(pixel(b, 100, 140)), skyBefore, accuracy: skyBefore * 0.05, "\(name): the sky stays")
        }
    }

    /// Vision on a picture with nobody in it: no faces, (almost) no person. Skipped where
    /// Vision's person segmentation doesn't run (it fails in some simulators).
    func testVisionFindsNobodyInAnEmptyPicture() throws {
        let img = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0, y: 480),
            "inputColor0": CIColor(red: 0.2, green: 0.3, blue: 0.2),
            "inputColor1": CIColor(red: 0.6, green: 0.75, blue: 0.95),
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 640, height: 480))
        guard let built = PeopleMask.build(from: img, log: "test") else {
            throw XCTSkip("Vision's person segmentation doesn't run here (the Diagnostics log has the error)")
        }
        let map = built.map
        XCTAssertTrue(built.sources.contains("people from Vision"), built.sources)
        XCTAssertNil(map.sky, "no sky matte without Apple's")
        XCTAssertEqual(map.width, PeopleMask.longSide)
        XCTAssertEqual(map.height, 384)
        XCTAssertEqual(map.faceCount, 0)
        XCTAssertLessThan(map.coverage, 0.1)
    }
}
