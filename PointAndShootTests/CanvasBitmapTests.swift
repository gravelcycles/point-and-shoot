import CoreImage
import XCTest
@testable import PointAndShoot

/// The editor's zoom bitmap lives in a Metal texture (`MetalImageView.Coordinator.renderToTexture`):
/// it must come back upright, in the same place, with the same colors.
final class CanvasBitmapTests: XCTestCase {
    private func pixel(_ image: CIImage, _ x: CGFloat, _ y: CGFloat) -> [Float] {
        var px = [Float](repeating: 0, count: 4)
        EditPipeline.context.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                                    format: .RGBAf, colorSpace: EditPipeline.displayColorSpace)
        return px
    }

    func testTheBitmapIsUprightAndFaithful() throws {
        // Bright red at the top, dark blue at the bottom, offset from the origin like a crop.
        let extent = CGRect(x: 40, y: 20, width: 64, height: 48)
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 40, y: 20), "inputPoint1": CIVector(x: 40, y: 68),
            "inputColor0": CIColor(red: 0.05, green: 0.1, blue: 0.6),
            "inputColor1": CIColor(red: 0.9, green: 0.2, blue: 0.1),
        ])!.outputImage!.cropped(to: extent)
        let bitmap = try XCTUnwrap(MetalImageView.Coordinator.renderToTexture(gradient, extent: extent))
        XCTAssertEqual(bitmap.extent, extent, "same place")
        for (x, y) in [(45.0, 24.0), (70.0, 44.0), (100.0, 64.0)] {
            let a = pixel(gradient, x, y), b = pixel(bitmap, x, y)
            for c in 0..<3 { XCTAssertEqual(a[c], b[c], accuracy: 0.02, "channel \(c) at (\(x), \(y))") }
        }
        XCTAssertGreaterThan(pixel(bitmap, 70, 64)[0], pixel(bitmap, 70, 24)[0], "upright: red stays at the top")
    }

    /// Real CGImage-backed photo (4:3 landscape), like `EditSession.decodeSource` produces.
    private func makeTestPhoto(width: Int = 200, height: Int = 150) -> CIImage {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i] = UInt8((x * 220) / max(width - 1, 1) + 20)
                bytes[i + 1] = UInt8((y * 200) / max(height - 1, 1) + 30)
                bytes[i + 2] = 140
                bytes[i + 3] = 255
            }
        }
        let ctx = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: width * 4, space: srgb,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return CIImage(cgImage: ctx.makeImage()!)
    }

    private func renderRGBA8(_ image: CIImage, bounds: CGRect) -> [UInt8] {
        let w = Int(bounds.width), h = Int(bounds.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        EditPipeline.context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: bounds,
                                    format: .RGBA8, colorSpace: EditPipeline.displayColorSpace)
        return px
    }

    private func sampleRGBA8(_ px: [UInt8], width: Int, x: Int, y: Int) -> (UInt8, UInt8, UInt8, UInt8) {
        let i = (y * width + x) * 4
        return (px[i], px[i + 1], px[i + 2], px[i + 3])
    }

    /// The black letterbox/pillarbox area around the photo in `MetalImageView` must remain
    /// pure black `(0, 0, 0)` across every look and adjustment — both on live-graph frames
    /// (before the zoom bitmap renders) and when rotated in the Crop tool.
    func testCanvasLetterboxStaysPureBlackAcrossEdits() {
        let base = makeTestPhoto(width: 200, height: 150) // 4:3 landscape
        // Tall portrait canvas (300×500): photo fits at 300×225 centered vertically,
        // leaving 137 px of pure black above and below.
        let canvas = CGSize(width: 300, height: 500)
        let bounds = CGRect(origin: .zero, size: canvas)
        let borderPoints = [(10, 10), (150, 20), (290, 10), (10, 490), (150, 480), (290, 490)]

        var recipes: [(String, EditRecipe)] = []

        // 1. Every bundled film look with its default grain (and with fade/flash pushed).
        for look in Look.all where look.recipe.film != nil {
            var r = look.recipe
            if r.grain == 0 { r.grain = 30 }
            recipes.append(("film:\(look.id)", r))
        }

        // 2. Film look + Fade + Flash + Shadow tint (both without and with Glow + Straighten).
        if let golden = Look.all.first(where: { $0.recipe.film != nil }) {
            var r = golden.recipe
            r.grain = 50
            r.fade = 60
            r.film?.flash = 60
            r.gradeShadowHue = 30
            r.gradeShadowAmount = 80
            recipes.append(("film+fade+flash+tint", r))

            var withGlow = r
            withGlow.glow = 50
            withGlow.straighten = 7.5
            recipes.append(("film+fade+flash+tint+glow", withGlow))
        }

        // 3. Film look at Style Strength < 100% + Grain.
        if let firstFilm = Look.all.first(where: { $0.recipe.film != nil }) {
            var r = firstFilm.recipe
            r.film?.strength = 50
            r.grain = 40
            r.fade = 40
            recipes.append(("film+partialStrength", r))
        }

        // 4. Snapseed / ColorLUT looks (including Glow & faded LUTs) + Grain + Glow.
        for look in Look.all where look.recipe.lut != nil {
            if look.id.contains("glow") || look.id.contains("fade") || look.id.contains("kp1") || look.id.contains("vintage") {
                var r = look.recipe
                r.grain = max(r.grain, 35)
                recipes.append(("lut:\(look.id)", r))
            }
        }

        // 5. Original + Fade / Blacks / Tone Curve black lift / Color Grading / Dehaze / Glow / Plain Grain.
        var fadeOrig = EditRecipe()
        fadeOrig.fade = 80
        fadeOrig.grain = 40
        recipes.append(("orig+fade+grain", fadeOrig))

        var curveOrig = EditRecipe()
        curveOrig.pointCurveRGB = [CurvePoint(x: 0, y: 0.25), CurvePoint(x: 1, y: 1)]
        curveOrig.grain = 30
        recipes.append(("orig+curveLift+grain", curveOrig))

        var tintOrig = EditRecipe()
        tintOrig.gradeShadowHue = 210
        tintOrig.gradeShadowAmount = 100
        tintOrig.glow = 70
        recipes.append(("orig+shadowTint+glow", tintOrig))

        var dehazeOrig = EditRecipe()
        dehazeOrig.dehaze = -80
        dehazeOrig.glow = 50
        recipes.append(("orig+negDehaze+glow", dehazeOrig))

        var glowFadeOrig = EditRecipe()
        glowFadeOrig.glow = 80
        glowFadeOrig.fade = 60
        glowFadeOrig.grain = 30
        recipes.append(("orig+glow+fade+grain", glowFadeOrig))

        // 6. Active masks (linear + inverted) with red overlay (darkroom rubylith).
        var maskRecipe = Look.all.first(where: { $0.recipe.film != nil })?.recipe ?? EditRecipe()
        maskRecipe.grain = 40
        maskRecipe.fade = 40
        let linearMask = EditMask(kind: .linear, name: "Linear", linear: LinearMask())
        maskRecipe.masks = [linearMask]
        recipes.append(("mask+overlay", maskRecipe))

        var invMaskRecipe = maskRecipe
        var invMask = EditMask(kind: .linear, name: "Inverted", linear: LinearMask())
        invMask.inverted = true
        invMaskRecipe.masks = [invMask]
        recipes.append(("mask+invertedOverlay", invMaskRecipe))

        // 7. Apple Tone blend (`appleToneOff` path) under a film look with grain + fade.
        if let film = Look.all.first(where: { $0.recipe.film != nil }) {
            var r = film.recipe
            r.appleToneOn = true
            r.appleToneMix = 50
            r.grain = 40
            r.fade = 40
            recipes.append(("film+appleToneBlend", r))
        }

        var failures: [String] = []
        for (name, r) in recipes {
            let overlay = name.hasPrefix("mask+") ? r.maskList.first : nil
            let appleOff: CIImage? = name == "film+appleToneBlend" ? base : nil
            let edited = EditPipeline.apply(r, to: base, developedFromRAW: appleOff != nil,
                                            appleToneOff: appleOff, overlayMask: overlay)
            // Test normal fit-and-zoom canvas
            let out = MetalImageView.Coordinator.composed(edited, drawableSize: canvas, viewSize: canvas,
                                                          zoom: .identity, placement: nil)
            let px = renderRGBA8(out, bounds: bounds)
            for (x, y) in borderPoints {
                let (R, G, B, _) = sampleRGBA8(px, width: Int(canvas.width), x: x, y: y)
                if R != 0 || G != 0 || B != 0 {
                    failures.append("\(name) [fit] at (\(x),\(y)) = (\(R),\(G),\(B))")
                    break
                }
            }
            // Test rotated Crop tool placement
            let cropP = CropPlacement(center: CGPoint(x: 150, y: 250), angle: 0.35, sx: 180, sy: 180)
            let cropOut = MetalImageView.Coordinator.composed(edited, drawableSize: canvas, viewSize: canvas,
                                                              zoom: .identity, placement: cropP)
            let cpx = renderRGBA8(cropOut, bounds: bounds)
            for (x, y) in [(10, 10), (290, 10), (10, 490), (290, 490)] {
                let (R, G, B, _) = sampleRGBA8(cpx, width: Int(canvas.width), x: x, y: y)
                if R != 0 || G != 0 || B != 0 {
                    failures.append("\(name) [crop] at (\(x),\(y)) = (\(R),\(G),\(B))")
                    break
                }
            }
        }
        XCTAssertTrue(failures.isEmpty, "Non-black border pixels leaked:\n" + failures.joined(separator: "\n"))
    }

    /// Clipping must keep Display P3 wide-gamut pixels inside the photo untouched while
    /// keeping the letterbox area outside pure black.
    func testClipPreservesDisplayP3WideGamut() {
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let extent = CGRect(x: 20, y: 10, width: 80, height: 80)
        let pureP3Red = CIImage(color: CIColor(red: 1, green: 0, blue: 0, alpha: 1, colorSpace: p3)!).cropped(to: extent)
        let clipped = EditPipeline.clipToBounds(pureP3Red, extent)
        let canvas = CGSize(width: 200, height: 200)
        let out = MetalImageView.Coordinator.composed(clipped, drawableSize: canvas, viewSize: canvas,
                                                      zoom: .identity, placement: nil)
        let px = renderRGBA8(out, bounds: CGRect(origin: .zero, size: canvas))
        let mid = sampleRGBA8(px, width: 200, x: 100, y: 100)
        XCTAssertEqual(mid.0, 255, "Display P3 red channel stays full intensity")
        XCTAssertEqual(mid.1, 0, "Display P3 green channel stays 0")
        XCTAssertEqual(mid.2, 0, "Display P3 blue channel stays 0")
    }

    /// `RAWDevelopKey` must stay identical across Snapseed LUT switches and post-RAW slider
    /// edits so `EditSession` reuses its cached RAW develop, and change whenever any
    /// `CIRAWFilter` input changes.
    func testRAWDevelopKeyStabilityAcrossPostRAWEdits() {
        let d = RAWDefaults()
        var base = EditRecipe()
        base.rawInitialized = true
        base.rawLocalTone = 100
        base.rawBoost = 100
        base.rawNoiseReduction = 50
        let baseKey = EditPipeline.RAWDevelopKey(recipe: base, defaults: d, detail: false)

        // Switching across Snapseed LUTs and dragging post-RAW sliders keeps the same key.
        var postRAW = base
        postRAW.lut = ColorLUTRecipe(id: "snap_y01", strength: 80)
        postRAW.grain = 35
        postRAW.glow = 40
        postRAW.contrast = 25
        postRAW.brilliance = 30
        postRAW.fade = 20
        postRAW.saturation = 15
        postRAW.vibrance = 25
        postRAW.vignette = 30
        postRAW.structure = 20
        postRAW.sharpen = 30
        postRAW.dehaze = 15
        postRAW.pointCurveRGB = [CurvePoint(x: 0, y: 0.1), CurvePoint(x: 1, y: 1)]
        postRAW.straighten = 5
        XCTAssertEqual(EditPipeline.RAWDevelopKey(recipe: postRAW, defaults: d, detail: false), baseKey)

        // Switching to a different Snapseed LUT keeps the exact same key.
        var otherLUT = postRAW
        otherLUT.lut = ColorLUTRecipe(id: "snap_vintage_03", strength: 100)
        XCTAssertEqual(EditPipeline.RAWDevelopKey(recipe: otherLUT, defaults: d, detail: false), baseKey)

        // Every CIRAWFilter-affecting change invalidates the key.
        var changedExp = base; changedExp.exposure = 50
        XCTAssertNotEqual(EditPipeline.RAWDevelopKey(recipe: changedExp, defaults: d, detail: false), baseKey)

        var changedWB = base; changedWB.warmth = 10
        XCTAssertNotEqual(EditPipeline.RAWDevelopKey(recipe: changedWB, defaults: d, detail: false), baseKey)

        var changedTint = base; changedTint.tint = -8
        XCTAssertNotEqual(EditPipeline.RAWDevelopKey(recipe: changedTint, defaults: d, detail: false), baseKey)

        var changedBP = base; changedBP.rawBlackPoint = 25
        XCTAssertNotEqual(EditPipeline.RAWDevelopKey(recipe: changedBP, defaults: d, detail: false), baseKey)

        var changedNR = base; changedNR.rawNoiseReduction = 80
        XCTAssertNotEqual(EditPipeline.RAWDevelopKey(recipe: changedNR, defaults: d, detail: false), baseKey)

        var changedLTM = base; changedLTM.rawLocalTone = 50
        XCTAssertNotEqual(EditPipeline.RAWDevelopKey(recipe: changedLTM, defaults: d, detail: false), baseKey)

        var changedRawBase = postRAW; changedRawBase.lut?.rawBase = true
        XCTAssertNotEqual(EditPipeline.RAWDevelopKey(recipe: changedRawBase, defaults: d, detail: false), baseKey)

        var changedFilm = base; changedFilm.film = FilmRecipe(stock: "print")
        XCTAssertNotEqual(EditPipeline.RAWDevelopKey(recipe: changedFilm, defaults: d, detail: false), baseKey)

        XCTAssertNotEqual(EditPipeline.RAWDevelopKey(recipe: base, defaults: d, detail: true), baseKey)
    }

    /// Background 4096 px source upgrades must defer while the user is pinching or settling so
    /// `renderToTexture` never contends with `draw(in:)` mid-gesture.
    func testSourceUpgradeRasterDefersDuringPinchAndSettle() {
        XCTAssertTrue(MetalImageView.Coordinator.shouldDeferRaster(sourceUpgrade: true, activeGestures: 1, isAnimating: false))
        XCTAssertTrue(MetalImageView.Coordinator.shouldDeferRaster(sourceUpgrade: true, activeGestures: 0, isAnimating: true))
        XCTAssertFalse(MetalImageView.Coordinator.shouldDeferRaster(sourceUpgrade: true, activeGestures: 0, isAnimating: false))
        XCTAssertFalse(MetalImageView.Coordinator.shouldDeferRaster(sourceUpgrade: false, activeGestures: 1, isAnimating: false))
    }

    /// `bakeLinearTexture` (used by `EditSession` instead of unbounded `CIContext` intermediate
    /// caching) must keep exact extent, upright orientation (no vertical flip), HDR values > 1,
    /// and negative linear sRGB values (Display P3 wide gamut) intact.
    func testBakeLinearTexturePreservesOrientationHDRAndWideGamut() throws {
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let origin = CGPoint(x: 12, y: 20)
        let fullRect = CGRect(x: origin.x, y: origin.y, width: 64, height: 64)
        let topRect = CGRect(x: origin.x, y: origin.y + 32, width: 64, height: 32)
        let botRect = CGRect(x: origin.x, y: origin.y, width: 64, height: 32)

        let topHDR = CIImage(color: CIColor(red: 1.8, green: 0.2, blue: 0.1, colorSpace: linear)!).cropped(to: topRect)
        let botP3 = CIImage(color: CIColor(red: -0.15, green: 0.7, blue: 0.9, colorSpace: linear)!).cropped(to: botRect)
        let source = topHDR.composited(over: botP3).cropped(to: fullRect)

        let baked = try XCTUnwrap(EditPipeline.bakeLinearTexture(source))
        XCTAssertEqual(baked.extent, fullRect)

        func sample(_ y: CGFloat) -> [Float] {
            var px = [Float](repeating: 0, count: 4)
            EditPipeline.context.render(baked, toBitmap: &px, rowBytes: 16,
                                        bounds: CGRect(x: origin.x + 32, y: y, width: 1, height: 1),
                                        format: .RGBAf, colorSpace: linear)
            return px
        }

        let topPx = sample(origin.y + 48)
        let botPx = sample(origin.y + 16)
        XCTAssertEqual(topPx[0], 1.8, accuracy: 0.02, "Top half stays at top and preserves HDR headroom > 1.0")
        XCTAssertEqual(topPx[1], 0.2, accuracy: 0.02)
        XCTAssertEqual(botPx[0], -0.15, accuracy: 0.02, "Bottom half stays at bottom and preserves Display P3 negative sRGB")
        XCTAssertEqual(botPx[2], 0.9, accuracy: 0.02)
    }
}
