import CoreImage
import XCTest
@testable import PointAndShoot

final class LensBlurTests: XCTestCase {
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    func testApertureLabelFormatting() {
        XCTAssertEqual(LensBlur.apertureLabel(0), "Off")
        XCTAssertEqual(LensBlur.apertureLabel(0.2), "Off")
        XCTAssertEqual(LensBlur.apertureLabel(100), "f/1.4")
        XCTAssertEqual(LensBlur.apertureLabel(1), "f/16")
        XCTAssertEqual(LensBlur.apertureLabel(50), "f/4.7")
    }

    func testCircleOfConfusionSharpAtFocalPlaneAndBlurredAway() {
        let w = 100, h = 10
        // Horizontal ramp from far (0.0) at x=0 to near (1.0) at x=99.
        var depth = [Float](repeating: 0, count: w * h)
        var subject = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let d = Float(x) / Float(w - 1)
                depth[y * w + x] = d
                if x >= 60 && x <= 75 { subject[y * w + x] = 1.0 }
            }
        }

        let narrow = LensBlur.circleOfConfusion(depth: depth, width: w, height: h,
                                                focalDepth: 0.70, range: 10, subjectProtect: subject)
        let wide = LensBlur.circleOfConfusion(depth: depth, width: w, height: h,
                                              focalDepth: 0.70, range: 85, subjectProtect: subject)
        // Focal plane is razor sharp.
        XCTAssertEqual(narrow[5 * w + 70], 0, accuracy: 1e-5)
        // Far background reaches strong bokeh.
        XCTAssertGreaterThan(narrow[5 * w + 5], 0.90)
        // Wide Focus Range keeps more of the mid-distance sharp than narrow range.
        XCTAssertLessThan(wide[5 * w + 50], narrow[5 * w + 50] - 0.15)

        // Tapping the far background (focalDepth = 0.05) blurs the foreground subject cleanly.
        let bgFocus = LensBlur.circleOfConfusion(depth: depth, width: w, height: h,
                                                 focalDepth: 0.05, range: 20, subjectProtect: subject)
        XCTAssertEqual(bgFocus[5 * w + 5], 0, accuracy: 1e-5)
        XCTAssertGreaterThan(bgFocus[5 * w + 70], 0.85)
    }

    func testAutoFocalDepthAndSampleDepth() {
        let w = 64, h = 64
        let n = w * h
        var depth = [Float](repeating: 0.15, count: n)
        var subject = [Float](repeating: 0, count: n)
        var guideLuma = [Float](repeating: 0.3, count: n)
        var guideRGB = [Float](repeating: 0, count: n * 3)
        for i in 0..<n {
            guideRGB[3 * i] = 0.2; guideRGB[3 * i + 1] = 0.5; guideRGB[3 * i + 2] = 0.7
        }
        for y in 20..<44 {
            for x in 20..<44 {
                let idx = y * w + x
                depth[idx] = 0.82
                subject[idx] = 1.0
                guideLuma[idx] = 0.8
                guideRGB[3 * idx] = 0.85; guideRGB[3 * idx + 1] = 0.25; guideRGB[3 * idx + 2] = 0.15
            }
        }
        let assets = MaskEngine.Assets(
            width: w, height: h,
            guideLuma: guideLuma,
            guideRGB: guideRGB,
            appleSky: nil,
            skyFallback: [Float](repeating: 0, count: n),
            people: nil,
            subject: subject,
            depth: depth,
            depthSource: "Depth Anything V2",
            hasSemantic: true
        )

        let auto = LensBlur.autoFocalDepth(assets: assets)
        XCTAssertEqual(auto, 82, accuracy: 3.0)

        let nearSample = LensBlur.sampleDepth(at: MaskPoint(x: 0.5, y: 0.5), in: assets)
        let farSample = LensBlur.sampleDepth(at: MaskPoint(x: 0.08, y: 0.08), in: assets)
        XCTAssertEqual(nearSample ?? -1, 82, accuracy: 2.0)
        XCTAssertEqual(farSample ?? -1, 15, accuracy: 2.0)
    }

    func testLensBlurHasZeroSubjectHaloBleed() {
        let side = 256
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

        // High-contrast green background + bright red sharp subject square in the center.
        let bg = CIImage(color: CIColor(red: 0.05, green: 0.35, blue: 0.08, colorSpace: linear)!).cropped(to: rect)
        let subjectRect = CGRect(x: 80, y: 80, width: 96, height: 96)
        let subj = CIImage(color: CIColor(red: 0.95, green: 0.02, blue: 0.02, colorSpace: linear)!).cropped(to: subjectRect)
        let scene = subj.composited(over: bg).cropped(to: rect)

        // Blur map: 1.0 (full blur) on background, 0.0 (razor sharp) on subject.
        let white = CIImage(color: .white).cropped(to: rect)
        let black = CIImage(color: .black).cropped(to: subjectRect)
        let blurMap = black.composited(over: white).cropped(to: rect)

        let out = LensBlur.apply(scene, blurMap: blurMap, amount: 0.85, unit: 1.0)
        var px = [Float](repeating: 0, count: side * side * 4)
        EditPipeline.context.render(out, toBitmap: &px, rowBytes: side * 16, bounds: rect,
                                    format: .RGBAf, colorSpace: linear)

        func pixel(_ x: Int, _ y: Int) -> (r: Float, g: Float, b: Float) {
            let i = (y * side + x) * 4
            return (px[i], px[i + 1], px[i + 2])
        }

        // Inside the sharp red subject: untouched bright red.
        let inside = pixel(128, 128)
        XCTAssertEqual(inside.r, 0.95, accuracy: 0.02)
        XCTAssertEqual(inside.g, 0.02, accuracy: 0.02)

        // 3 pixels OUTSIDE the bright red subject: must have ZERO red halo bleed!
        let outside = pixel(77, 128)
        XCTAssertEqual(outside.r, 0.05, accuracy: 0.02, "Bright red subject must not bleed halo into blurred green background")
        XCTAssertEqual(outside.g, 0.35, accuracy: 0.02)
    }

    func testFocusBlurAndMaskBlurDecodeTolerantlyAndRender() throws {
        // Older saved recipe without focus/mask blur fields decodes cleanly with off defaults.
        let legacyRecipe = try XCTUnwrap(EditRecipe.decodeSaved(Data("{}".utf8)))
        XCTAssertEqual(legacyRecipe.focusBlurValue, 0)
        XCTAssertNil(legacyRecipe.focusBlur)
        XCTAssertFalse(legacyRecipe.usesMaskAssets)

        // Focus Blur round-trip & usesMaskAssets.
        var r = EditRecipe()
        r.focusBlurValue = 65
        r.focusDepthValue = 72
        r.focusRangeValue = 22
        r.focusPoint = MaskPoint(x: 0.45, y: 0.55)
        XCTAssertTrue(r.usesMaskAssets)
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(r)))
        XCTAssertEqual(decoded.focusBlurValue, 65)
        XCTAssertEqual(decoded.focusDepthValue, 72)
        XCTAssertEqual(decoded.focusRangeValue, 22)
        XCTAssertEqual(decoded.focusPoint, MaskPoint(x: 0.45, y: 0.55))

        // Switching looks preserves Focus Blur (scene depth belongs to the photo).
        if let phromagraph = Look.named("phromagraph") {
            let switched = r.withLook(phromagraph)
            XCTAssertEqual(switched.focusBlurValue, 65)
            XCTAssertEqual(switched.focusPoint, MaskPoint(x: 0.45, y: 0.55))
        }

        // Per-mask Blur round-trip & rendering through EditPipeline.
        var mask = EditMask.make(.radial, existing: [])
        mask.inverted = true
        mask.adjustments.blurValue = 75
        XCTAssertFalse(mask.adjustments.isIdentity)
        XCTAssertTrue(mask.adjustments.hasPostFilmChanges)
        var mr = EditRecipe()
        mr.maskList = [mask]
        let mDecoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(mr)))
        XCTAssertEqual(mDecoded.maskList.first?.adjustments.blurValue, 75)

        // Render a checkerboard with Focus Blur & Mask Blur — both must visibly soften outer edges.
        let side = 160
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let checker = CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputColor0": CIColor(red: 0.1, green: 0.1, blue: 0.1),
            "inputColor1": CIColor(red: 0.9, green: 0.9, blue: 0.9),
            "inputWidth": 8.0,
        ])!.outputImage!.cropped(to: rect)

        func edgeStd(_ img: CIImage) -> Double {
            var buf = [Float](repeating: 0, count: side * side * 4)
            EditPipeline.context.render(img, toBitmap: &buf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
            var vals: [Double] = []
            for y in 4..<28 {
                for x in 4..<28 {
                    vals.append(Double(buf[(y * side + x) * 4 + 1]))
                }
            }
            let mean = vals.reduce(0, +) / Double(vals.count)
            return (vals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(vals.count)).squareRoot()
        }

        let sharpStd = edgeStd(EditPipeline.apply(EditRecipe(), to: checker, developedFromRAW: false))
        let focusStd = edgeStd(EditPipeline.apply(r, to: checker, developedFromRAW: false))
        let maskBlurStd = edgeStd(EditPipeline.apply(mr, to: checker, developedFromRAW: false))

        XCTAssertLessThan(focusStd, sharpStd * 0.55, "Texture -> Focus visibly blurs outer corners")
        XCTAssertLessThan(maskBlurStd, sharpStd * 0.55, "Mask -> Detail -> Blur visibly blurs masked corners")
    }

    func testFillDepthHolesRepairsNaNAndZeroOcclusionGaps() {
        // 4x3 disparity map with NaN, Inf, 0, and negative occlusion holes.
        let raw: [Float] = [
            0.20, .nan, 0.0, 0.80,
            .nan, .nan, .nan, .nan,
            -0.5, 0.40, .infinity, 0.90,
        ]
        let filled = PeopleMask.fillDepthHoles(raw, width: 4, height: 3)
        XCTAssertEqual(filled.count, raw.count)
        XCTAssertTrue(filled.allSatisfy { $0.isFinite && $0 > 0 }, "Every hole must be repaired to a positive finite disparity")
        // Valid samples stay exact.
        XCTAssertEqual(filled[0], 0.20, accuracy: 1e-6)
        XCTAssertEqual(filled[3], 0.80, accuracy: 1e-6)
        XCTAssertEqual(filled[9], 0.40, accuracy: 1e-6)
        XCTAssertEqual(filled[11], 0.90, accuracy: 1e-6)
        // Middle all-hole row gets filled vertically from neighboring rows.
        XCTAssertGreaterThan(filled[4], 0.15)
        XCTAssertGreaterThan(filled[7], 0.70)
    }

    func testDepthSourcePreferenceAndIPhoneSourceLabel() {
        let suite = UserDefaults(suiteName: "LensBlurTests.\(UUID().uuidString)")!
        defer { suite.removePersistentDomain(forName: suite.description) }

        var opts = MaskEngineOptions.load(suite)
        XCTAssertEqual(opts.depthPreference, .auto, "Auto prefers embedded iPhone depth maps by default")

        for pref in DepthSourcePreference.allCases {
            opts.depthPreference = pref
            opts.save(suite)
            XCTAssertEqual(MaskEngineOptions.load(suite).depthPreference, pref)
        }

        let assets = MaskEngine.Assets(
            width: 4, height: 4,
            guideLuma: [Float](repeating: 0.5, count: 16),
            guideRGB: [Float](repeating: 0.5, count: 48),
            appleSky: nil,
            skyFallback: [Float](repeating: 0, count: 16),
            people: nil, subject: nil,
            depth: [Float](repeating: 0.5, count: 16),
            depthSource: "iPhone Disparity",
            hasEmbeddedDepth: true,
            hasSemantic: true
        )
        let label = LensBlur.activeSourceLabel(recipe: EditRecipe(), assets: assets)
        XCTAssertEqual(label.label, "iPhone Disparity")
        XCTAssertTrue(label.isML, "iPhone Disparity chip should be highlighted as a real depth source")
    }
}
