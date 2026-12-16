import CoreImage
import XCTest
@testable import PointAndShoot

final class ToneCurveAndOrderTests: XCTestCase {
    // MARK: Tone Curve Math

    func testIdentityCurveDetection() {
        XCTAssertTrue(ToneCurveMath.isIdentity(nil))
        XCTAssertTrue(ToneCurveMath.isIdentity([]))
        XCTAssertTrue(ToneCurveMath.isIdentity(ToneCurveMath.defaultPoints))
        XCTAssertFalse(ToneCurveMath.isIdentity([CurvePoint(x: 0, y: 0.1), CurvePoint(x: 1, y: 1)]))
        XCTAssertFalse(ToneCurveMath.isIdentity([.zero, CurvePoint(x: 0.5, y: 0.6), .one]))
    }

    func testFritschCarlsonSplineInterpolatesPointsWithoutOvershoot() {
        // Classic S-curve: shadows pulled down, highlights lifted up.
        let pts = [
            CurvePoint(x: 0, y: 0),
            CurvePoint(x: 0.25, y: 0.18),
            CurvePoint(x: 0.5, y: 0.5),
            CurvePoint(x: 0.75, y: 0.82),
            CurvePoint(x: 1, y: 1),
        ]
        let spline = ToneCurveMath.Spline(points: pts)
        // Passes exactly through every control point.
        for p in pts {
            XCTAssertEqual(spline.evaluate(p.x), p.y, accuracy: 1e-9)
        }
        // Strictly monotone across 0…1.
        var prev = -1.0
        for i in 0...100 {
            let y = spline.evaluate(Double(i) / 100.0)
            XCTAssertGreaterThanOrEqual(y, prev - 1e-9, "spline folded at \(i)")
            XCTAssertGreaterThanOrEqual(y, 0)
            XCTAssertLessThanOrEqual(y, 1)
            prev = y
        }
        // Flat plateau test: must never overshoot above 0.5 between (0.3, 0.5) and (0.7, 0.5).
        let flat = ToneCurveMath.Spline(points: [
            .zero, CurvePoint(x: 0.3, y: 0.5), CurvePoint(x: 0.7, y: 0.5), .one,
        ])
        for i in 30...70 {
            XCTAssertEqual(flat.evaluate(Double(i) / 100.0), 0.5, accuracy: 1e-9)
        }
    }

    func testEndpointsControlMatteFadeAndBlackWhiteClip() {
        // Lifted black point (matte fade) + lowered white point, plus x-clipped endpoints.
        let pts = [CurvePoint(x: 0.1, y: 0.15), CurvePoint(x: 0.9, y: 0.85)]
        let spline = ToneCurveMath.Spline(points: pts)
        XCTAssertEqual(spline.evaluate(0.0), 0.15, accuracy: 1e-9)
        XCTAssertEqual(spline.evaluate(0.05), 0.15, accuracy: 1e-9)
        XCTAssertEqual(spline.evaluate(0.95), 0.85, accuracy: 1e-9)
        XCTAssertEqual(spline.evaluate(1.0), 0.85, accuracy: 1e-9)
    }

    func testPointEditingOperationsKeepStrictOrder() {
        var pts = ToneCurveMath.defaultPoints
        let inserted = ToneCurveMath.insert(CurvePoint(x: 0.5, y: 0.65), into: pts)
        pts = inserted.points
        XCTAssertEqual(pts.count, 3)
        XCTAssertEqual(inserted.index, 1)

        // Trying to drag the middle point past the right endpoint clamps it cleanly inside.
        pts = ToneCurveMath.move(at: 1, to: CurvePoint(x: 0.999, y: 0.8), in: pts)
        XCTAssertLessThan(pts[1].x, pts[2].x)
        XCTAssertEqual(pts[1].y, 0.8, accuracy: 1e-9)

        // Removing the interior point leaves the endpoints.
        pts = ToneCurveMath.removeOrReset(at: 1, in: pts)
        XCTAssertEqual(pts, ToneCurveMath.defaultPoints)

        // Moving an endpoint and resetting it puts it back to (0, 0).
        pts = ToneCurveMath.move(at: 0, to: CurvePoint(x: 0.1, y: 0.2), in: pts)
        XCTAssertEqual(pts[0].y, 0.2, accuracy: 1e-9)
        pts = ToneCurveMath.removeOrReset(at: 0, in: pts)
        XCTAssertEqual(pts[0], .zero)
    }

    func testPointCurveRendersRGBAndPerChannel() {
        let img = CIImage(color: CIColor(red: 0.35, green: 0.35, blue: 0.35))
            .cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        func sample(_ r: EditRecipe) -> (Float, Float, Float) {
            let out = EditPipeline.apply(r, to: img, developedFromRAW: false)
            var px = [Float](repeating: 0, count: 4)
            EditPipeline.context.render(out, toBitmap: &px, rowBytes: 16,
                                        bounds: CGRect(x: 8, y: 8, width: 1, height: 1),
                                        format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return (px[0], px[1], px[2])
        }

        let base = sample(EditRecipe())
        var liftedRGB = EditRecipe()
        liftedRGB.setPointCurve([.zero, CurvePoint(x: 0.5, y: 0.75), .one], for: .rgb)
        let rgb = sample(liftedRGB)
        XCTAssertGreaterThan(rgb.0, base.0 + 0.1)
        XCTAssertGreaterThan(rgb.1, base.1 + 0.1)
        XCTAssertGreaterThan(rgb.2, base.2 + 0.1)

        var redOnly = EditRecipe()
        redOnly.setPointCurve([.zero, CurvePoint(x: 0.5, y: 0.8), .one], for: .red)
        let rOut = sample(redOnly)
        XCTAssertGreaterThan(rOut.0, base.0 + 0.1)
        XCTAssertEqual(rOut.1, base.1, accuracy: 0.02, "green should stay untouched by Red curve")
        XCTAssertEqual(rOut.2, base.2, accuracy: 0.02, "blue should stay untouched by Red curve")
    }

    // MARK: Histogram & Clipping

    func testHistogramComputesTruePerPixelLuminanceAndClipping() {
        // Pure saturated red (255, 0, 0): true luma is ~54/255 (bin ~13 of 64), NOT split into bin 0 and bin 63.
        let count = 100
        var redPixels = [UInt8](repeating: 0, count: count * 4)
        for i in 0..<count {
            redPixels[i * 4] = 255
            redPixels[i * 4 + 3] = 255
        }
        let h = redPixels.withUnsafeBufferPointer { Histogram.compute(rgba: $0, pixels: count, bins: 64) }
        XCTAssertEqual(h.red.last ?? 0, 1.0, accuracy: 1e-4)
        XCTAssertEqual(h.green.first ?? 0, 1.0, accuracy: 1e-4)
        XCTAssertEqual(h.blue.first ?? 0, 1.0, accuracy: 1e-4)
        // Luma peak must be around bin 13 (0.2126 * 63 ≈ 13.4), with 0 at bin 0 and bin 63!
        XCTAssertEqual(h.luma.first ?? 1, 0, accuracy: 1e-4, "luma must not average R/G/B bin counts")
        XCTAssertEqual(h.luma.last ?? 1, 0, accuracy: 1e-4)
        XCTAssertGreaterThan(h.luma[13] + h.luma[14], 0.95)
        // Red highlights clipped; green and blue shadows clipped.
        XCTAssertTrue(h.highlightClip.red)
        XCTAssertFalse(h.highlightClip.green)
        XCTAssertFalse(h.highlightClip.blue)
        XCTAssertFalse(h.shadowClip.red)
        XCTAssertTrue(h.shadowClip.green)
        XCTAssertTrue(h.shadowClip.blue)

        // Neutral mid-grey (128, 128, 128): zero clipping on either end.
        let grey = [UInt8](repeating: 128, count: count * 4)
        let hg = grey.withUnsafeBufferPointer { Histogram.compute(rgba: $0, pixels: count, bins: 64) }
        XCTAssertFalse(hg.shadowClip.any)
        XCTAssertFalse(hg.highlightClip.any)
        XCTAssertEqual(hg.shadowClippedFraction, 0)
        XCTAssertEqual(hg.highlightClippedFraction, 0)
    }

    // MARK: Experimental Edit Order

    func testEditOrderBeforeAndAfterFilterDifferAndRoundTrip() throws {
        let img = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 64, y: 48),
            "inputColor0": CIColor(red: 0.08, green: 0.06, blue: 0.1),
            "inputColor1": CIColor(red: 0.9, green: 0.72, blue: 0.55),
        ])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))

        func render(_ r: EditRecipe) -> [Float] {
            var copy = r
            copy.grain = 0
            let out = EditPipeline.apply(copy, to: img, developedFromRAW: false)
            var buf = [Float](repeating: 0, count: 64 * 48 * 4)
            EditPipeline.context.render(out, toBitmap: &buf, rowBytes: 64 * 16,
                                        bounds: CGRect(x: 0, y: 0, width: 64, height: 48),
                                        format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return buf
        }

        var base = Look.named("phromagraph")!.recipe
        base.exposure = 60
        base.contrast = 45
        base.saturation = 40
        base.setPointCurve([.zero, CurvePoint(x: 0.4, y: 0.65), .one], for: .rgb)

        var before = base; before.editOrder = .beforeFilter
        var after = base; after.editOrder = .afterFilter

        let pBefore = render(before)
        let pAfter = render(after)
        let diff = zip(pBefore, pAfter).reduce(Float(0)) { max($0, abs($1.0 - $1.1)) }
        XCTAssertGreaterThan(diff, 0.03, "Edit → Look and Look → Edit should produce distinct results")

        // Look → Edit keeps user exposure out of the RAW develop split.
        after.rawFilmExposure = 1.5
        before.rawFilmExposure = 1.5
        XCTAssertEqual(EditPipeline.rawExposureSplit(after).develop, 1.5, accuracy: 1e-9)
        XCTAssertEqual(EditPipeline.rawExposureSplit(before).develop, 1.5 + 60.0 / 50.0, accuracy: 1e-9)

        // Round-trip & backward compatibility.
        let encoded = try JSONEncoder().encode(before)
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(encoded))
        XCTAssertEqual(decoded.editOrder, .beforeFilter)
        XCTAssertEqual(decoded.pointCurveRGB, before.pointCurveRGB)
    }

    // MARK: Async Delete

    @MainActor
    func testAsyncTrashRemovesImmediatelyCompletesAndSerializesUndo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("async-del-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ShotStore(root: root)
        await store.load()

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let data = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }.jpegData(compressionQuality: 0.85)!

        let a = try await store.add(original: data, fileExtension: "jpg", kind: .processed,
                                    capturePreview: nil, recipe: EditRecipe(), captured: Date().addingTimeInterval(-10))
        let b = try await store.add(original: data, fileExtension: "jpg", kind: .processed,
                                    capturePreview: nil, recipe: EditRecipe(), captured: Date())

        let deletedDone = expectation(description: "async trash completed")
        store.moveToTrashAsync([a.id]) {
            deletedDone.fulfill()
        }
        // Removed from the roll immediately before disk work finishes.
        XCTAssertEqual(store.shots.map(\.id), [b.id])
        XCTAssertEqual(store.trash.map(\.id), [a.id])
        await fulfillment(of: [deletedDone], timeout: 5)

        // Disk reflects the trash state.
        let reopened1 = ShotStore(root: root)
        await reopened1.load()
        XCTAssertEqual(reopened1.shots.map(\.id), [b.id])
        XCTAssertEqual(reopened1.trash.map(\.id), [a.id])

        // Async restore right after async trash never races.
        let restoredDone = expectation(description: "async restore completed")
        store.restoreAsync([a.id]) {
            restoredDone.fulfill()
        }
        XCTAssertEqual(store.shots.map(\.id), [b.id, a.id])
        await fulfillment(of: [restoredDone], timeout: 5)

        let reopened2 = ShotStore(root: root)
        await reopened2.load()
        XCTAssertEqual(reopened2.shots.map(\.id), [b.id, a.id])
        XCTAssertTrue(reopened2.trash.isEmpty)
    }

    // MARK: Studio Option B + Grade Cube Fast Path + New Looks

    func testGradeCubeFastPathMatchesFullCalculation() {
        var r = EditRecipe()
        r.setPointCurve([.zero, CurvePoint(x: 0.3, y: 0.45), CurvePoint(x: 0.75, y: 0.85), .one], for: .rgb)
        r.setPointCurve([.zero, CurvePoint(x: 0.5, y: 0.58), .one], for: .red)
        r.setPointCurve([.zero, CurvePoint(x: 0.5, y: 0.44), .one], for: .blue)
        let fast = ExtraGrades.gradeCube(r.gradeParams)
        var slowRecipe = r
        slowRecipe.gradeShadowAmount = 0.0001
        let slow = ExtraGrades.gradeCube(slowRecipe.gradeParams)
        XCTAssertEqual(fast.count, slow.count)
        let fFloats = fast.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let sFloats = slow.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        var maxDiff: Float = 0
        for i in fFloats.indices {
            maxDiff = max(maxDiff, abs(fFloats[i] - sFloats[i]))
        }
        XCTAssertLessThan(maxDiff, 1e-4, "fast path diverged from full tint path: \(maxDiff)")
    }

    func testStudioOptionBToolAndSubTabLayout() {
        XCTAssertEqual(EditorTool.allCases, [.looks, .tone, .color, .texture, .crop])
        let essential = EditorView.toneSubTabs(isFilm: true, hasRAW: true, hidden: [], advanced: false).map(\.id)
        XCTAssertTrue(essential.contains("exposure"))
        XCTAssertTrue(essential.contains("toneCurve"))
        XCTAssertTrue(essential.contains("light"))
        XCTAssertTrue(essential.contains("sky"))
        XCTAssertFalse(essential.contains("whitesBlacks"))
        XCTAssertFalse(essential.contains("fade"))
        XCTAssertFalse(essential.contains("process"))

        let advanced = EditorView.toneSubTabs(isFilm: true, hasRAW: true, hidden: [], advanced: true).map(\.id)
        XCTAssertTrue(advanced.contains("whitesBlacks"))
        XCTAssertTrue(advanced.contains("fade"))
        XCTAssertTrue(advanced.contains("process"))
    }

    func testNewRestrainedLooksExistAndRender() throws {
        for id in ["studio160", "vision250", "classic400"] {
            let look = try XCTUnwrap(Look.named(id), "missing look \(id)")
            XCTAssertEqual(look.set, .stocks)
            XCTAssertEqual(look.recipe.film?.stock, id)
            XCTAssertNotNil(FilmStock.all[id])
        }
        XCTAssertTrue(Look.named("classic400")!.recipe.mono)
        XCTAssertFalse(Look.named("studio160")!.recipe.mono)
        XCTAssertFalse(Look.named("vision250")!.recipe.mono)
    }
}
