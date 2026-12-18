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

    /// A mask saved without a field a later version adds (here: every field but the kind, the
    /// name and one slider) still loads, and so does the rest of the recipe. A mask of a kind
    /// this version doesn't know is left out on its own. The mask array used to bypass the
    /// tolerant decoding, so one missing mask key reset every slider of the photo.
    func testMasksMissingKeysOrUnknownKindsNeverLoseTheRecipe() throws {
        var recipe = EditRecipe()
        recipe.exposure = 30
        var sky = EditMask.make(.radial, existing: [])
        sky.adjustments.exposure = -40
        recipe.maskList = [sky]
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe)) as? [String: Any])
        json["masks"] = [
            ["kind": "radial", "name": "Old", "adjustments": ["exposure": -40]],
            ["kind": "someFutureKind", "name": "New"],
        ]
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(JSONSerialization.data(withJSONObject: json)))
        XCTAssertEqual(decoded.exposure, 30, "the rest of the recipe survives")
        XCTAssertEqual(decoded.maskList.count, 1, "the unknown kind is left out alone")
        let mask = try XCTUnwrap(decoded.maskList.first)
        XCTAssertEqual(mask.kind, .radial)
        XCTAssertEqual(mask.adjustments.exposure, -40)
        XCTAssertEqual(mask.adjustments.shadows, 0)
        XCTAssertTrue(mask.enabled)
        XCTAssertNotNil(mask.radial, "a radial mask gets its default shape")
    }

    /// Model downloads come from a pinned commit and every file is checked against its
    /// SHA-256 before CoreML compiles it: each file the downloader fetches has a hash.
    func testEveryModelFileIsPinnedAndHashed() throws {
        for id in MLModelID.allCases {
            XCTAssertEqual(id.revision.count, 40, "\(id) pins a full commit id, not a branch")
            for pkg in id.packageNames {
                for sub in MLModelID.packageSubpaths {
                    let hash = try XCTUnwrap(MLModelID.sha256["\(pkg).mlpackage/\(sub)"], "\(pkg)/\(sub) has no hash")
                    XCTAssertEqual(hash.count, 64)
                }
            }
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sha-\(UUID().uuidString)")
        try Data("abc".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(MLModelID.sha256Hex(of: file), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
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
        XCTAssertFalse(session.isReady)
        let t0 = Date()
        let nonBlocking = session.predict(prompts: [(MaskPoint(x: 0.5, y: 0.5), 1)], expand: 0,
                                          width: 64, height: 64, allowBlockingEncode: false)
        XCTAssertNil(nonBlocking, "un-encoded SAM2Session must not block when allowBlockingEncode is false")
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.1)
        MLMaskRuntime.unloadAll(reason: "unit test")
        XCTAssertFalse(MLMaskRuntime.isAnyModelLoaded)
        XCTAssertFalse(MLMaskRuntime.isSAMDecoderWarmed)
    }

    func testRGBGuidedFilterAndBimodalDepthForegroundWithSky() {
        // 1. RGB Guided Filter snaps cleanly across equal-luminance color transitions
        //    (e.g. blue pool water vs warm tan stone of identical brightness).
        let w = 64, h = 64, n = w * h
        var rgb = [Float](repeating: 0, count: n * 3)
        var rough = [Float](repeating: 0, count: n)
        for j in 0..<h {
            for i in 0..<w {
                let idx = j * w + i
                if i < w / 2 {
                    // Blue (exact Rec.709 luma = 0.3600)
                    rgb[3 * idx] = 0.10; rgb[3 * idx + 1] = 0.3827; rgb[3 * idx + 2] = 0.90
                } else {
                    // Warm stone (exact Rec.709 luma = 0.3600)
                    rgb[3 * idx] = 0.56; rgb[3 * idx + 1] = 0.3268; rgb[3 * idx + 2] = 0.10
                }
                // Deliberately blurry ramp centered symmetrically on the x = w/2 edge
                rough[idx] = min(max((Float(i) + 0.5 - Float(w / 2) + 4.0) / 8.0, 0), 1)
            }
        }
        var luma = [Float](repeating: 0, count: n)
        for i in 0..<n {
            luma[i] = Float(0.2126) * rgb[3 * i] + Float(0.7152) * rgb[3 * i + 1] + Float(0.0722) * rgb[3 * i + 2]
        }
        let lumaOnly = PeopleMask.guidedFilter(guide: luma, input: rough, width: w, height: h, radius: 6, eps: 2e-4)
        let snapped = MaskEngine.rgbGuidedFilter(guideRGB: rgb, input: rough, width: w, height: h, radius: 6, eps: 2e-4)
        let leftIdx = 32 * w + (w / 2 - 1)
        let rightIdx = 32 * w + (w / 2)
        XCTAssertLessThan(snapped[leftIdx], 0.20, "RGB guided filter snaps left equal-luma color edge sharply toward 0")
        XCTAssertGreaterThan(snapped[rightIdx], 0.80, "RGB guided filter snaps right equal-luma color edge sharply toward 1")
        XCTAssertLessThan(snapped[leftIdx], lumaOnly[leftIdx] - 0.15, "RGB guided filter beats luma-only on equal-luma color edge")
        XCTAssertGreaterThan(snapped[rightIdx], lumaOnly[rightIdx] + 0.15, "RGB guided filter beats luma-only on equal-luma color edge")

        // 2. Bimodal Depth Foreground isolates the close foreground plane (e.g. stone railing)
        //    EVEN when sky is present at the top of the frame (never hijacked by 1 - sky).
        var sky = [Float](repeating: 0, count: n)
        var depth = [Float](repeating: 0.10, count: n)
        for j in 0..<12 { for i in 0..<w { sky[j * w + i] = 1; depth[j * w + i] = 0.05 } }
        for j in 48..<h { for i in 0..<w { depth[j * w + i] = 0.90 } } // bottom 25% railing
        var sceneRGB = [Float](repeating: 0.5, count: n * 3)
        for j in 48..<h {
            for i in 0..<w {
                let idx = j * w + i
                sceneRGB[3 * idx] = 0.8; sceneRGB[3 * idx + 1] = 0.7; sceneRGB[3 * idx + 2] = 0.5
            }
        }
        let assets = MaskEngine.Assets(
            width: w, height: h,
            guideLuma: [Float](repeating: 0.5, count: n),
            guideRGB: sceneRGB,
            appleSky: sky, skyFallback: sky,
            people: nil, subject: nil,
            depth: depth, depthSource: "Depth Anything V2", hasSemantic: true
        )
        var noSAM = MaskEngineOptions()
        noSAM.samEnabled = false
        let fg = MaskEngine.foregroundChannel(assets: assets, options: noSAM)
        XCTAssertLessThan(fg[4 * w + 32], 0.05, "sky excluded")
        XCTAssertLessThan(fg[30 * w + 32], 0.10, "midground building/pool excluded (not 1 - sky!)")
        XCTAssertGreaterThan(fg[56 * w + 32], 0.90, "close foreground railing selected cleanly")

        // 3. Edge-snapped masks default to 0 feather for crisp boundaries.
        for kind in [MaskKind.select, .sky, .subject, .people, .foreground, .background, .depth] {
            XCTAssertEqual(kind.defaultFeather, 0, "\(kind) must default to 0 feather")
        }
    }

    func testForegroundRangeTightensExpandsRoundTripsAndFastRGBGuidedFilter() throws {
        // 1. Fast 2x RGB Guided Filter (max(w, h) >= 256 && radius >= 3) preserves crisp full-res
        //    equal-luminance color edges while running 4x fewer boxMean passes.
        let fw = 256, fh = 128, fn = fw * fh
        var fastRGB = [Float](repeating: 0, count: fn * 3)
        var fastRough = [Float](repeating: 0, count: fn)
        for j in 0..<fh {
            for i in 0..<fw {
                let idx = j * fw + i
                if i < fw / 2 {
                    fastRGB[3 * idx] = 0.10; fastRGB[3 * idx + 1] = 0.3827; fastRGB[3 * idx + 2] = 0.90
                } else {
                    fastRGB[3 * idx] = 0.56; fastRGB[3 * idx + 1] = 0.3268; fastRGB[3 * idx + 2] = 0.10
                }
                fastRough[idx] = min(max((Float(i) + 0.5 - Float(fw / 2) + 4.0) / 8.0, 0), 1)
            }
        }
        let fastSnapped = MaskEngine.rgbGuidedFilter(guideRGB: fastRGB, input: fastRough, width: fw, height: fh, radius: 6, eps: 2e-4)
        XCTAssertLessThan(fastSnapped[64 * fw + (fw / 2 - 1)], 0.20, "Fast 2x RGB guided filter snaps left edge sharply")
        XCTAssertGreaterThan(fastSnapped[64 * fw + (fw / 2)], 0.80, "Fast 2x RGB guided filter snaps right edge sharply")

        // 2. Bimodal depth scene with 4 distinct depth tiers:
        //    sky (0.04), far/midground (0.35), medium-near railing (0.72), very-close ledge (0.96).
        let w = 64, h = 64, n = w * h
        var depth = [Float](repeating: 0.35, count: n)
        var sceneRGB = [Float](repeating: 0.4, count: n * 3)
        for j in 0..<h {
            for i in 0..<w {
                let idx = j * w + i
                if j < 12 {
                    depth[idx] = 0.04
                    sceneRGB[3 * idx] = 0.45; sceneRGB[3 * idx + 1] = 0.65; sceneRGB[3 * idx + 2] = 0.95
                } else if j < 40 {
                    depth[idx] = 0.35
                    sceneRGB[3 * idx] = 0.25; sceneRGB[3 * idx + 1] = 0.45; sceneRGB[3 * idx + 2] = 0.55
                } else if j < 52 {
                    depth[idx] = 0.72
                    sceneRGB[3 * idx] = 0.72; sceneRGB[3 * idx + 1] = 0.65; sceneRGB[3 * idx + 2] = 0.52
                } else {
                    depth[idx] = 0.96
                    sceneRGB[3 * idx] = 0.88; sceneRGB[3 * idx + 1] = 0.80; sceneRGB[3 * idx + 2] = 0.65
                }
            }
        }
        let bimodalAssets = MaskEngine.Assets(
            width: w, height: h,
            guideLuma: [Float](repeating: 0.5, count: n),
            guideRGB: sceneRGB,
            appleSky: nil, skyFallback: [Float](repeating: 0, count: n),
            people: nil, subject: nil,
            depth: depth, depthSource: "Depth Anything V2", hasSemantic: true
        )
        var noSAM = MaskEngineOptions()
        noSAM.samEnabled = false

        let autoFG = MaskEngine.foregroundChannel(assets: bimodalAssets, range: 50, options: noSAM)
        let tightFG = MaskEngine.foregroundChannel(assets: bimodalAssets, range: 15, options: noSAM)
        let wideFG = MaskEngine.foregroundChannel(assets: bimodalAssets, range: 85, options: noSAM)

        // Auto selects both near tiers (0.72 & 0.96) and rejects midground (0.35) & sky (0.04).
        XCTAssertGreaterThan(autoFG[58 * w + 32], 0.90, "Auto selects closest ledge")
        XCTAssertGreaterThan(autoFG[46 * w + 32], 0.85, "Auto selects near railing")
        XCTAssertLessThan(autoFG[26 * w + 32], 0.10, "Auto excludes midground")
        XCTAssertLessThan(autoFG[4 * w + 32], 0.05, "Auto excludes sky")

        // Tighter range (15) keeps only closest ledge (0.96) and drops the mid-near railing (0.72).
        XCTAssertGreaterThan(tightFG[58 * w + 32], 0.90, "Tight range keeps closest ledge")
        XCTAssertLessThan(tightFG[46 * w + 32], 0.15, "Tight range excludes farther railing tier")

        // Wider range (85) expands into midground (0.35) while still excluding sky (0.04).
        XCTAssertGreaterThan(wideFG[26 * w + 32], 0.85, "Wide range expands into midground")
        XCTAssertLessThan(wideFG[4 * w + 32], 0.10, "Wide range still excludes sky")

        // Repeating the same call hits opCache and returns identical values.
        let cachedAuto = MaskEngine.foregroundChannel(assets: bimodalAssets, range: 50, options: noSAM)
        XCTAssertEqual(cachedAuto, autoFG)

        // 3. Non-bimodal smooth depth ramp still responds cleanly when Range moves away from 50.
        var rampDepth = [Float](repeating: 0, count: n)
        for j in 0..<h {
            let d = Float(j) / Float(h - 1)
            for i in 0..<w { rampDepth[j * w + i] = d }
        }
        let rampAssets = MaskEngine.Assets(
            width: w, height: h,
            guideLuma: rampDepth,
            guideRGB: rampDepth.flatMap { [$0, $0, $0] },
            appleSky: nil, skyFallback: [Float](repeating: 0, count: n),
            people: nil, subject: nil,
            depth: rampDepth, depthSource: "Depth Anything V2", hasSemantic: true
        )
        let rampTight = MaskEngine.foregroundChannel(assets: rampAssets, range: 25, options: noSAM)
        let rampWide = MaskEngine.foregroundChannel(assets: rampAssets, range: 75, options: noSAM)
        XCTAssertLessThan(rampTight[32 * w + 32], 0.10, "Range 25 excludes midpoint (depth 0.5)")
        XCTAssertGreaterThan(rampWide[32 * w + 32], 0.90, "Range 75 includes midpoint (depth 0.5)")

        // 4. EditMask.foregroundRange updates ShapeKey, clears to nil at 50, and round-trips through JSON.
        var fgMask = EditMask.make(.foreground, existing: [])
        XCTAssertNil(fgMask.foregroundRange)
        XCTAssertEqual(fgMask.foregroundRangeValue, 50)
        let keyAuto = fgMask.shapeKey

        fgMask.foregroundRangeValue = 72
        XCTAssertEqual(fgMask.foregroundRange, 72)
        XCTAssertNotEqual(fgMask.shapeKey, keyAuto, "changing foregroundRange must invalidate ShapeKey")

        var recipe = EditRecipe()
        recipe.maskList = [fgMask]
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(recipe)))
        XCTAssertEqual(decoded.maskList.first?.foregroundRange, 72)

        fgMask.foregroundRangeValue = 50
        XCTAssertNil(fgMask.foregroundRange, "setting foregroundRangeValue back to 50 resets to nil (Auto)")

        // 5. cachedFramedMask bakes & reuses GPU edge-preserved masks across Pre-Film/Post-Tone/Overlay,
        //    and handleMemoryWarning preserves opCache without breaking rasterization.
        let guide = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 320))
        let fm1 = MaskEngine.cachedFramedMask(for: fgMask, assets: bimodalAssets, guide: guide,
                                              cacheID: "test-shot", base: guide.extent,
                                              recipe: EditRecipe(), applyCrop: false, edgePreserve: true)
        let fm2 = MaskEngine.cachedFramedMask(for: fgMask, assets: bimodalAssets, guide: guide,
                                              cacheID: "test-shot", base: guide.extent,
                                              recipe: EditRecipe(), applyCrop: false, edgePreserve: true)
        XCTAssertEqual(fm1.extent, guide.extent)
        XCTAssertEqual(fm2.extent, guide.extent)
        XCTAssertGreaterThan(sampleLuma(fm2, at: 160, y: 30), 0.85, "cached framed mask preserves near bottom foreground")
        XCTAssertLessThan(sampleLuma(fm2, at: 160, y: 290), 0.15, "cached framed mask excludes top sky")
        MaskEngine.handleMemoryWarning()
        XCTAssertEqual(MaskEngine.foregroundChannel(assets: bimodalAssets, range: 50, options: noSAM), autoFG)

        // 6. quickAssets(from:cacheID:) caches per shot+size so slider moves never re-render 512 px guide on main.
        let qa1 = try XCTUnwrap(MaskEngine.quickAssets(from: guide, cacheID: "quick-test"))
        let qa2 = try XCTUnwrap(MaskEngine.quickAssets(from: guide, cacheID: "quick-test"))
        XCTAssertEqual(qa1.id, qa2.id, "quickAssets must return cached instance for identical cacheID + size")
    }
}
