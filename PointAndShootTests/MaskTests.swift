import CoreImage
import XCTest
@testable import PointAndShoot

/// Unit tests for local adjustment masks: model encoding/back-compat, coordinate transforms
/// across crop/rotate/straighten/zoom, edge-aware Add/Subtract brush rasterization, and
/// pre-film/post-tone Core Image rendering.
final class MaskTests: XCTestCase {

    // MARK: - Recipe & Back-compat

    func testUntouchedRecipeSerializesNoMasksAndDecodingIsTolerant() throws {
        let fresh = EditRecipe()
        XCTAssertNil(fresh.masks)
        XCTAssertFalse(fresh.hasActiveMasks)
        XCTAssertFalse(fresh.usesMaskAssets)
        let data = try JSONEncoder().encode(fresh)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("\"masks\""), "untouched recipe must not serialize masks")

        var withMasks = Look.named("phromagraph")!.recipe
        var radial = EditMask.make(.radial, existing: [])
        radial.adjustments.exposure = -75
        radial.adjustments.warmth = 25
        radial.strokeList = [
            MaskStroke(subtract: false, size: 0.08, feather: 0.5, edgeAware: true,
                       points: [MaskPoint(x: 0.2, y: 0.3), MaskPoint(x: 0.3, y: 0.35)]),
        ]
        var linear = EditMask.make(.linear, existing: [radial])
        linear.inverted = true
        linear.adjustments.shadows = 40
        withMasks.maskList = [radial, linear]

        let encoded = try JSONEncoder().encode(withMasks)
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(encoded))
        XCTAssertEqual(decoded, withMasks)
        XCTAssertTrue(decoded.hasActiveMasks)
        XCTAssertTrue(decoded.usesMaskAssets)

        // Default grade strips photo-specific masks; pasting a grade keeps target's masks;
        // switching looks on the same photo keeps the photo's masks.
        XCTAssertNil(withMasks.asDefaultGrade.masks)
        let target = EditRecipe()
        XCTAssertNil(withMasks.look(appliedTo: target).masks)
        let switched = withMasks.withLook(Look.named("golden200")!)
        XCTAssertEqual(switched.masks, withMasks.masks)
    }

    func testDarkeningMaskTriggersFilmHighlightHeadroom() {
        var r = Look.named("phromagraph")!.recipe
        r.rawFilmExposure = 1.6
        XCTAssertFalse(r.recoversHighlights)
        XCTAssertEqual(EditPipeline.rawExposureSplit(r).after, 0, accuracy: 1e-9)

        var sky = EditMask.make(.sky, existing: [])
        sky.adjustments.exposure = -50
        r.maskList = [sky]
        XCTAssertTrue(r.recoversHighlights)
        XCTAssertEqual(EditPipeline.rawExposureSplit(r).after, EditPipeline.recoveryHeadroom, accuracy: 1e-9)

        // Disabled mask does not request headroom.
        r.maskList[0].enabled = false
        XCTAssertFalse(r.recoversHighlights)
    }

    // MARK: - Coordinate Math

    func testCoordinateTransformsRoundTripAcrossGeometry() {
        let points = [
            MaskPoint(x: 0.2, y: 0.25),
            MaskPoint(x: 0.5, y: 0.5),
            MaskPoint(x: 0.82, y: 0.73),
        ]
        for aspect in [4.0 / 3.0, 3.0 / 4.0, 16.0 / 9.0] {
            for turns in 0..<4 {
                for flipped in [false, true] {
                    for straighten in [0.0, 7.5, -12.0] {
                        var r = EditRecipe()
                        r.quarterTurns = turns
                        r.flipped = flipped
                        r.straighten = straighten
                        r.crop = CGRect(x: 0.12, y: 0.08, width: 0.72, height: 0.80)
                        for p in points {
                            let framed = MaskCoordinates.baseToFramed(p, recipe: r, baseAspect: aspect)
                            let back = MaskCoordinates.framedToBase(framed, recipe: r, baseAspect: aspect)
                            XCTAssertEqual(back.x, p.x, accuracy: 1e-6, "aspect=\(aspect) turns=\(turns) flip=\(flipped) rot=\(straighten)")
                            XCTAssertEqual(back.y, p.y, accuracy: 1e-6, "aspect=\(aspect) turns=\(turns) flip=\(flipped) rot=\(straighten)")
                        }
                    }
                }
            }
        }

        // View ↔ Framed round-trip with zoom and pan.
        let viewSize = CGSize(width: 390, height: 520)
        let zoom = ZoomState(scale: 2.5, offset: CGSize(width: -42, height: 28))
        for p in points {
            let v = MaskCoordinates.framedToView(p, viewSize: viewSize, framedAspect: 0.75, zoom: zoom)
            let back = try! XCTUnwrap(MaskCoordinates.viewToFramed(v, viewSize: viewSize, framedAspect: 0.75, zoom: zoom))
            XCTAssertEqual(back.x, p.x, accuracy: 1e-6)
            XCTAssertEqual(back.y, p.y, accuracy: 1e-6)
        }
    }

    // MARK: - Analytical Masks & Edge-Aware Brush

    private func splitAssets(width: Int = 128, height: Int = 96) -> MaskEngine.Assets {
        // Left half bright white (0.95), right half dark navy (0.05, 0.08, 0.15) with a crisp vertical edge at x = 0.5.
        let n = width * height
        var rgb = [Float](repeating: 0, count: n * 3)
        var luma = [Float](repeating: 0, count: n)
        for j in 0..<height {
            for i in 0..<width {
                let idx = j * width + i
                let bright = i < width / 2
                let r: Float = bright ? 0.95 : 0.05
                let g: Float = bright ? 0.95 : 0.08
                let b: Float = bright ? 0.95 : 0.15
                rgb[3 * idx] = r; rgb[3 * idx + 1] = g; rgb[3 * idx + 2] = b
                luma[idx] = 0.2126 * r + 0.7152 * g + 0.0722 * b
            }
        }
        return MaskEngine.Assets(width: width, height: height, guideLuma: luma, guideRGB: rgb,
                                 appleSky: nil, skyFallback: [Float](repeating: 0, count: n),
                                 people: nil, subject: nil, hasSemantic: true)
    }

    func testLinearAndRadialGradientRasterization() {
        let assets = splitAssets(width: 100, height: 100)
        var linear = EditMask.make(.linear, existing: [])
        linear.linear = LinearMask(start: MaskPoint(x: 0.5, y: 0.2), end: MaskPoint(x: 0.5, y: 0.8))
        let lv = MaskEngine.rasterize(linear, assets: assets)
        XCTAssertEqual(lv[5 * 100 + 50], 1, accuracy: 0.01, "above start is 1")
        XCTAssertEqual(lv[50 * 100 + 50], 0.5, accuracy: 0.05, "midpoint is ~0.5")
        XCTAssertEqual(lv[95 * 100 + 50], 0, accuracy: 0.01, "below end is 0")

        linear.inverted = true
        let inv = MaskEngine.rasterize(linear, assets: assets)
        XCTAssertEqual(inv[5 * 100 + 50], 0, accuracy: 0.01)
        XCTAssertEqual(inv[95 * 100 + 50], 1, accuracy: 0.01)

        var radial = EditMask.make(.radial, existing: [])
        radial.radial = RadialMask(center: MaskPoint(x: 0.5, y: 0.5), radiusX: 0.25, radiusY: 0.25, feather: 50)
        let rv = MaskEngine.rasterize(radial, assets: assets)
        XCTAssertEqual(rv[50 * 100 + 50], 1, accuracy: 0.01, "center is 1")
        XCTAssertEqual(rv[2 * 100 + 2], 0, accuracy: 0.01, "corner is 0")
    }

    func testEdgeAwareBrushHugsRealEdgesAndSubtractErases() {
        let w = 128, h = 96
        let assets = splitAssets(width: w, height: h)

        // Stroke centered at x = 0.45 (just left of the x = 0.5 edge) with diameter 0.24 (radius 0.12),
        // so geometrically it extends from x = 0.33 to x = 0.57 — well across the edge!
        let strokePoints = [MaskPoint(x: 0.45, y: 0.30), MaskPoint(x: 0.45, y: 0.70)]

        var edgeMask = EditMask.make(.brush, existing: [])
        edgeMask.feather = 0
        edgeMask.strokeList = [MaskStroke(subtract: false, size: 0.24, feather: 0.3, edgeAware: true, points: strokePoints)]
        let edgeVals = MaskEngine.rasterize(edgeMask, assets: assets)

        var plainMask = EditMask.make(.brush, existing: [])
        plainMask.feather = 0
        plainMask.strokeList = [MaskStroke(subtract: false, size: 0.24, feather: 0.3, edgeAware: false, points: strokePoints)]
        let plainVals = MaskEngine.rasterize(plainMask, assets: assets)

        let row = h / 2
        let leftSide = Int(0.45 * Double(w))    // bright side (inside stroke)
        let rightSide = Int(0.54 * Double(w))   // dark side (across the edge, inside brush radius)

        XCTAssertGreaterThan(edgeVals[row * w + leftSide], 0.75, "edge-aware stroke fills its own side")
        XCTAssertLessThan(edgeVals[row * w + rightSide], 0.15, "edge-aware stroke stops at the sharp contrast edge")
        XCTAssertGreaterThan(plainVals[row * w + rightSide], 0.45, "non-edge-aware brush crosses freely")

        // Subtract stroke erases cleanly back toward 0.
        edgeMask.strokeList.append(MaskStroke(subtract: true, size: 0.24, feather: 0.2, edgeAware: false, points: strokePoints))
        let erased = MaskEngine.rasterize(edgeMask, assets: assets)
        XCTAssertLessThan(erased[row * w + leftSide], 0.08, "subtract stroke should erase painted area")
    }

    // MARK: - End-to-End Pipeline Rendering

    private func sampleLuma(_ image: CIImage, at x: CGFloat, y: CGFloat) -> Float {
        var px = [Float](repeating: 0, count: 4)
        EditPipeline.context.render(image, toBitmap: &px, rowBytes: 16,
                                    bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2]
    }

    private func sampleRGB(_ image: CIImage, at x: CGFloat, y: CGFloat) -> (Float, Float, Float) {
        var px = [Float](repeating: 0, count: 4)
        EditPipeline.context.render(image, toBitmap: &px, rowBytes: 16,
                                    bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return (px[0], px[1], px[2])
    }

    func testMaskedExposureAndWarmthApplyLocallyOnOriginalAndFilm() {
        let bounds = CGRect(x: 0, y: 0, width: 120, height: 120)
        let img = CIImage(color: CIColor(red: 0.45, green: 0.45, blue: 0.45)).cropped(to: bounds)
        let assets = try! XCTUnwrap(MaskEngine.quickAssets(from: img))

        // Linear mask covering only the top half (y_topLeft 0…0.35 -> CI y 78…120).
        var topMask = EditMask.make(.linear, existing: [])
        topMask.linear = LinearMask(start: MaskPoint(x: 0.5, y: 0.25), end: MaskPoint(x: 0.5, y: 0.55))

        for start in [EditRecipe(), Look.named("phromagraph")!.recipe] {
            var baseRecipe = start
            baseRecipe.grain = 0
            let baseImg = EditPipeline.apply(baseRecipe, to: img, developedFromRAW: false)
            let baseTop = sampleLuma(baseImg, at: 60, y: 105)
            let baseBot = sampleLuma(baseImg, at: 60, y: 15)

            // Untouched mask = zero diff.
            var untouched = baseRecipe
            untouched.maskList = [topMask]
            let untouchedImg = EditPipeline.apply(untouched, to: img, developedFromRAW: false, maskAssets: assets)
            XCTAssertEqual(sampleLuma(untouchedImg, at: 60, y: 105), baseTop, accuracy: 1e-4)

            // Darken top half by -1.5 EV.
            var dark = baseRecipe
            var m = topMask
            m.adjustments.exposure = -75
            dark.maskList = [m]
            let darkImg = EditPipeline.apply(dark, to: img, developedFromRAW: false, maskAssets: assets)
            XCTAssertLessThan(sampleLuma(darkImg, at: 60, y: 105), baseTop - 0.10, "top half should darken")
            XCTAssertEqual(sampleLuma(darkImg, at: 60, y: 15), baseBot, accuracy: 0.01, "bottom half stays untouched")

            // Disabled mask = zero diff even with strong adjustment.
            var disabled = dark
            disabled.maskList[0].enabled = false
            let disabledImg = EditPipeline.apply(disabled, to: img, developedFromRAW: false, maskAssets: assets)
            XCTAssertEqual(sampleLuma(disabledImg, at: 60, y: 105), baseTop, accuracy: 1e-4)

            // Warmth shifts red > blue only in the masked half.
            var warm = baseRecipe
            var wm = topMask
            wm.adjustments.warmth = 80
            warm.maskList = [wm]
            let warmImg = EditPipeline.apply(warm, to: img, developedFromRAW: false, maskAssets: assets)
            let wt = sampleRGB(warmImg, at: 60, y: 105)
            let wb = sampleRGB(warmImg, at: 60, y: 15)
            XCTAssertGreaterThan(wt.0 - wt.2, wb.0 - wb.2 + 0.05, "masked top half should warm up")
        }

        // Overlay tints only the masked region red.
        let withOverlay = EditPipeline.apply(EditRecipe(), to: img, developedFromRAW: false,
                                             maskAssets: assets, overlayMask: topMask)
        let topRGB = sampleRGB(withOverlay, at: 60, y: 105)
        let botRGB = sampleRGB(withOverlay, at: 60, y: 15)
        XCTAssertGreaterThan(topRGB.0 - topRGB.2, 0.25, "overlay tints masked half red")
        XCTAssertEqual(botRGB.0, botRGB.2, accuracy: 0.01, "unmasked half has no red tint")
    }

    func testSmartSelectConnectedAndMatchSimilar() {
        // Synthetic 120×90 scene with three distinct bands:
        // Left third (x < 40): bright cream wall (0.90, 0.88, 0.82)
        // Middle third (40 <= x < 80): dark road (0.12, 0.14, 0.18)
        // Right third (x >= 80): same bright cream wall (0.90, 0.88, 0.82) — disconnected from left!
        let w = 120, h = 90, n = w * h
        var rgb = [Float](repeating: 0, count: n * 3)
        var luma = [Float](repeating: 0, count: n)
        for j in 0..<h {
            for i in 0..<w {
                let idx = j * w + i
                let wall = i < 40 || i >= 80
                let r: Float = wall ? 0.90 : 0.12
                let g: Float = wall ? 0.88 : 0.14
                let b: Float = wall ? 0.82 : 0.18
                rgb[3 * idx] = r; rgb[3 * idx + 1] = g; rgb[3 * idx + 2] = b
                luma[idx] = 0.2126 * r + 0.7152 * g + 0.0722 * b
            }
        }
        let assets = MaskEngine.Assets(width: w, height: h, guideLuma: luma, guideRGB: rgb,
                                       appleSky: nil, skyFallback: [Float](repeating: 0, count: n),
                                       people: nil, subject: nil, hasSemantic: true)
        let row = h / 2

        // 1. Connected tap on left wall selects left wall ONLY, stopping at the dark road.
        var connected = EditMask.make(.select, existing: [])
        connected.feather = 0
        connected.regionList = [MaskRegionTap(points: [MaskPoint(x: 0.15, y: 0.5)], subtract: false, tolerance: 50, matchSimilar: false)]
        let cv = MaskEngine.rasterize(connected, assets: assets)
        XCTAssertGreaterThan(cv[row * w + 20], 0.85, "left wall selected")
        XCTAssertLessThan(cv[row * w + 60], 0.08, "dark road rejected")
        XCTAssertLessThan(cv[row * w + 100], 0.08, "disconnected right wall stays unselected in connected mode")

        // 2. Match Similar on left wall selects BOTH left and right cream walls while rejecting the dark road.
        var similar = connected
        similar.regionList[0].matchSimilar = true
        let sv = MaskEngine.rasterize(similar, assets: assets)
        XCTAssertGreaterThan(sv[row * w + 20], 0.85, "left wall selected")
        XCTAssertLessThan(sv[row * w + 60], 0.08, "dark road rejected")
        XCTAssertGreaterThan(sv[row * w + 100], 0.85, "matching right wall selected in All Similar mode")
    }

    func testPerMaskBlackPointAndToneCurveRenderLocally() throws {
        let bounds = CGRect(x: 0, y: 0, width: 120, height: 120)
        // Mid-dark tone so Black Point and Tone Curve both have clear room to move.
        let img = CIImage(color: CIColor(red: 0.22, green: 0.22, blue: 0.22)).cropped(to: bounds)
        let assets = try XCTUnwrap(MaskEngine.quickAssets(from: img))

        var topMask = EditMask.make(.linear, existing: [])
        topMask.linear = LinearMask(start: MaskPoint(x: 0.5, y: 0.25), end: MaskPoint(x: 0.5, y: 0.55))

        for start in [EditRecipe(), Look.named("phromagraph")!.recipe] {
            var baseRecipe = start
            baseRecipe.grain = 0
            let baseImg = EditPipeline.apply(baseRecipe, to: img, developedFromRAW: false)
            let baseTop = sampleLuma(baseImg, at: 60, y: 105)
            let baseBot = sampleLuma(baseImg, at: 60, y: 15)

            // Per-mask Black Point +80 deepens top half while leaving bottom untouched.
            var bpRecipe = baseRecipe
            var bpMask = topMask
            bpMask.adjustments.blackPointValue = 80
            bpRecipe.maskList = [bpMask]
            let bpImg = EditPipeline.apply(bpRecipe, to: img, developedFromRAW: false, maskAssets: assets)
            XCTAssertLessThan(sampleLuma(bpImg, at: 60, y: 105), baseTop - 0.03, "masked Black Point should deepen shadows")
            XCTAssertEqual(sampleLuma(bpImg, at: 60, y: 15), baseBot, accuracy: 0.01, "unmasked bottom stays untouched")

            // Per-mask RGB Tone Curve lifts midtones only inside the masked top half.
            var curveRecipe = baseRecipe
            var curveMask = topMask
            curveMask.adjustments.setPointCurve([
                CurvePoint(x: 0, y: 0), CurvePoint(x: 0.45, y: 0.72), CurvePoint(x: 1, y: 1)
            ], for: .rgb)
            curveRecipe.maskList = [curveMask]
            XCTAssertTrue(curveMask.adjustments.hasAnyCurve)
            let curveImg = EditPipeline.apply(curveRecipe, to: img, developedFromRAW: false, maskAssets: assets)
            XCTAssertGreaterThan(sampleLuma(curveImg, at: 60, y: 105), baseTop + 0.08, "masked Tone Curve should lift top half")
            XCTAssertEqual(sampleLuma(curveImg, at: 60, y: 15), baseBot, accuracy: 0.01, "unmasked bottom stays untouched")

            // Round-trip encoding of Black Point + Curve + Smart Select region.
            let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(curveRecipe)))
            XCTAssertEqual(decoded, curveRecipe)
        }
    }

    func testSmartShapeSnapTightensOversizedBoxAndGrowsUndersizedBox() throws {
        // Synthetic 120×120 image: bright square object in the center [30..90, 30..90] on dark background.
        let w = 120, h = 120, n = w * h
        var rgb = [Float](repeating: 0, count: n * 3)
        var luma = [Float](repeating: 0, count: n)
        for j in 0..<h {
            for i in 0..<w {
                let idx = j * w + i
                let obj = i >= 30 && i < 90 && j >= 30 && j < 90
                let v: Float = obj ? 0.90 : 0.12
                rgb[3 * idx] = v; rgb[3 * idx + 1] = v; rgb[3 * idx + 2] = v
                luma[idx] = v
            }
        }
        let assets = MaskEngine.Assets(width: w, height: h, guideLuma: luma, guideRGB: rgb,
                                       appleSky: nil, skyFallback: [Float](repeating: 0, count: n),
                                       people: nil, subject: nil, hasSemantic: true)

        // 1. Oversized box [10..110, 10..110] spilling onto dark background -> tightens inward to [30..90]!
        var tightMask = EditMask.make(.select, existing: [])
        tightMask.feather = 0
        tightMask.shapeList = [MaskShapeSnap(form: .box, points: [MaskPoint(x: 0.08, y: 0.08), MaskPoint(x: 0.92, y: 0.92)], expand: 0)]
        let tv = MaskEngine.rasterize(tightMask, assets: assets)
        XCTAssertGreaterThan(tv[60 * w + 60], 0.85, "center of bright object selected")
        XCTAssertLessThan(tv[18 * w + 18], 0.15, "dark corner inside oversized box carved away")

        // 2. Undersized small box [48..72, 48..72] strictly inside bright object -> grows outward to [30..90]!
        var growMask = EditMask.make(.select, existing: [])
        growMask.feather = 0
        growMask.shapeList = [MaskShapeSnap(form: .box, points: [MaskPoint(x: 0.40, y: 0.40), MaskPoint(x: 0.60, y: 0.60)], expand: 0)]
        let gv = MaskEngine.rasterize(growMask, assets: assets)
        XCTAssertGreaterThan(gv[35 * w + 35], 0.75, "undersized box grows outward to cover bright object corners")
        XCTAssertLessThan(gv[15 * w + 15], 0.15, "stops cleanly at dark background edge")

        // 3. Freehand lasso triangle inside object grows/snaps to object and round-trips through JSON.
        var lassoMask = EditMask.make(.select, existing: [])
        lassoMask.feather = 0
        lassoMask.shapeList = [MaskShapeSnap(form: .lasso, points: [
            MaskPoint(x: 0.50, y: 0.35), MaskPoint(x: 0.65, y: 0.65), MaskPoint(x: 0.35, y: 0.65)
        ], expand: 0)]
        let lv = MaskEngine.rasterize(lassoMask, assets: assets)
        XCTAssertGreaterThan(lv[60 * w + 60], 0.85)
        XCTAssertLessThan(lv[10 * w + 10], 0.15)

        var r = EditRecipe()
        r.maskList = [tightMask, lassoMask]
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(r)))
        XCTAssertEqual(decoded, r)
    }

    func testDepthMaskForegroundGuardAndEngineOptions() throws {
        // 1. DepthMask selects near band [far…near] with smooth falloff.
        let band = DepthMask(far: 45, near: 85, falloff: 15)
        XCTAssertEqual(band.weight(at: 0.10), 0, accuracy: 1e-4)
        XCTAssertGreaterThan(band.weight(at: 0.37), 0.1)
        XCTAssertLessThan(band.weight(at: 0.37), 0.9)
        XCTAssertEqual(band.weight(at: 0.65), 1, accuracy: 1e-4)
        XCTAssertEqual(band.weight(at: 1.00), 0, accuracy: 1e-4)

        // DepthMask with near == 100 keeps closest pixels at full weight 1.0.
        let nearOnly = DepthMask(far: 50, near: 100, falloff: 15)
        XCTAssertEqual(nearOnly.weight(at: 1.0), 1, accuracy: 1e-4)
        XCTAssertEqual(nearOnly.weight(at: 0.0), 0, accuracy: 1e-4)

        // 2. Foreground mask guards against landscape Vision subjects covering >85% of the frame.
        let w = 40, h = 40, n = w * h
        var sky = [Float](repeating: 0, count: n)
        for j in 0..<(h / 2) {
            for i in 0..<w { sky[j * w + i] = 1 }
        }
        let oversizedSubject = [Float](repeating: 0.95, count: n) // >85% landscape bug
        let assets = MaskEngine.Assets(
            width: w, height: h,
            guideLuma: [Float](repeating: 0.5, count: n),
            guideRGB: [Float](repeating: 0.5, count: n * 3),
            appleSky: sky, skyFallback: sky, people: nil, subject: oversizedSubject,
            depth: (0..<n).map { Float($0 / w) / Float(h - 1) },
            depthSource: "Synthetic", hasSemantic: true
        )
        let fg = MaskEngine.foregroundChannel(assets: assets)
        XCTAssertLessThan(fg[5 * w + 20], 0.1, "oversized subject (>85%) must not bleed Foreground into sky")
        XCTAssertGreaterThan(fg[35 * w + 20], 0.9, "non-sky foreground stays selected")

        // Depth mask rasterization uses assets.depth and round-trips through EditRecipe JSON.
        var depthMask = EditMask.make(.depth, existing: [])
        depthMask.feather = 0
        depthMask.depth = DepthMask(far: 60, near: 100, falloff: 10)
        let dv = MaskEngine.rasterize(depthMask, assets: assets)
        XCTAssertLessThan(dv[5 * w + 20], 0.05, "far top pixels excluded")
        XCTAssertGreaterThan(dv[35 * w + 20], 0.95, "near bottom pixels selected")

        // 3. Depth-edge cliff fused into SmartFeatures separates identical-RGB surfaces!
        var flatRGB = [Float](repeating: 0.88, count: n * 3)
        var flatLuma = [Float](repeating: 0.88, count: n)
        var stepDepth = [Float](repeating: 0, count: n)
        for j in (h / 2)..<h {
            for i in 0..<w { stepDepth[j * w + i] = 0.85 }
        }
        let depthOnlyAssets = MaskEngine.Assets(
            width: w, height: h, guideLuma: flatLuma, guideRGB: flatRGB,
            appleSky: nil, skyFallback: [Float](repeating: 0, count: n),
            people: nil, subject: nil, depth: stepDepth, depthSource: "Synthetic", hasSemantic: true
        )
        var tapMask = EditMask.make(.select, existing: [])
        tapMask.feather = 0
        tapMask.regionList = [MaskRegionTap(points: [MaskPoint(x: 0.5, y: 0.75)], tolerance: 45)]
        var classicOnly = MaskEngineOptions()
        classicOnly.selectBackend = .classic
        let tv = MaskEngine.rasterize(tapMask, assets: depthOnlyAssets, refineEdges: false, options: classicOnly)
        XCTAssertGreaterThan(tv[32 * w + 20], 0.85, "front wall selected")
        XCTAssertLessThan(tv[6 * w + 20], 0.15, "identical-color sky blocked by depth cliff barrier")

        // 4. GPU CIEdgePreserveUpsampleFilter runs cleanly on higher-res guide image.
        let guide = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 240, height: 240))
        let smallMask = MaskEngine.greyImage(dv, width: w, height: h)
        let upsampled = MaskEngine.framedMask(smallMask, guide: guide, base: guide.extent,
                                              recipe: EditRecipe(), applyCrop: false, edgePreserve: true)
        XCTAssertEqual(upsampled.extent, guide.extent)
        XCTAssertGreaterThan(sampleLuma(upsampled, at: 120, y: 20), 0.85, "upsampled bottom near band preserved")
        XCTAssertLessThan(sampleLuma(upsampled, at: 120, y: 220), 0.15, "upsampled top far band preserved")

        // 5. MaskEngineOptions round-trip in isolated UserDefaults + EditRecipe back-compat.
        let suite = try XCTUnwrap(UserDefaults(suiteName: "MaskTests.\(UUID().uuidString)"))
        var opts = MaskEngineOptions()
        opts.selectBackend = .vision
        opts.samEnabled = false
        opts.depthMLEnabled = false
        opts.gpuEdgeUpsample = false
        opts.visionInstances = false
        opts.save(suite)
        XCTAssertEqual(MaskEngineOptions.load(suite), opts)

        var r = EditRecipe()
        r.maskList = [depthMask, EditMask.make(.foreground, existing: [depthMask])]
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(r)))
        XCTAssertEqual(decoded, r)

        // 6. Non-blocking SAM2 predict returns nil immediately when un-encoded (never stalls main thread),
        // and MLMaskRuntime.unloadAll safely clears state.
        let dummy = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        let session = SAM2Session(sourceImage: dummy)
        XCTAssertFalse(session.isEncoded)
        let t0 = Date()
        let nonBlocking = session.predict(prompts: [(MaskPoint(x: 0.5, y: 0.5), 1)], expand: 0,
                                          width: 64, height: 64, allowBlockingEncode: false)
        XCTAssertNil(nonBlocking, "un-encoded SAM2Session must not block when allowBlockingEncode is false")
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.1)
        MLMaskRuntime.unloadAll(reason: "unit test")
        XCTAssertFalse(MLMaskRuntime.isAnyModelLoaded)
    }
}
