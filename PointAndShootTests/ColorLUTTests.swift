import CoreImage
import XCTest
@testable import PointAndShoot

final class ColorLUTTests: XCTestCase {
    private let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private func renderPatch(r: CGFloat, g: CGFloat, b: CGFloat, recipe: EditRecipe) -> [Float] {
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        // CIImage(color: CIColor(..., colorSpace: sRGB)) already carries sRGB into Core Image's
        // linear working space; matching again would apply sRGB->linear twice.
        let src = CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1, colorSpace: sRGB)!)
            .cropped(to: rect)
        let out = EditPipeline.apply(recipe, to: src, developedFromRAW: false)
        var buf = [Float](repeating: 0, count: 16 * 16 * 4)
        EditPipeline.context.render(out, toBitmap: &buf, rowBytes: 16 * 16, bounds: rect,
                                    format: .RGBAf, colorSpace: sRGB)
        return [buf[0], buf[1], buf[2]]
    }

    func testPackRoundTripAndPipelineBlending() throws {
        // Build a synthetic 2x2x2 "swap R and B" LUT in CIColorCube order (b outer, g mid, r inner)
        let n = 2
        var rgb = Data()
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    rgb.append(UInt8(b * 255))
                    rgb.append(UInt8(g * 255))
                    rgb.append(UInt8(r * 255))
                }
            }
        }
        ColorLUTLibrary.register(id: "test_swap_rb", dimension: n, rgbBytes: rgb)

        // Strength 0 = exact identity
        var r0 = EditRecipe()
        r0.lut = ColorLUTRecipe(id: "test_swap_rb", strength: 0)
        let p0 = renderPatch(r: 0.8, g: 0.3, b: 0.2, recipe: r0)
        XCTAssertEqual(p0[0], 0.8, accuracy: 0.01)
        XCTAssertEqual(p0[1], 0.3, accuracy: 0.01)
        XCTAssertEqual(p0[2], 0.2, accuracy: 0.01)

        // Strength 100 = exact R<->B swap
        var r100 = EditRecipe()
        r100.lut = ColorLUTRecipe(id: "test_swap_rb", strength: 100)
        let p100 = renderPatch(r: 0.8, g: 0.3, b: 0.2, recipe: r100)
        XCTAssertEqual(p100[0], 0.2, accuracy: 0.01)
        XCTAssertEqual(p100[1], 0.3, accuracy: 0.01)
        XCTAssertEqual(p100[2], 0.8, accuracy: 0.01)

        // Strength 50 = exact 50/50 linear sRGB blend
        var r50 = EditRecipe()
        r50.lut = ColorLUTRecipe(id: "test_swap_rb", strength: 50)
        let p50 = renderPatch(r: 0.8, g: 0.3, b: 0.2, recipe: r50)
        XCTAssertEqual(p50[0], 0.5, accuracy: 0.015)
        XCTAssertEqual(p50[1], 0.3, accuracy: 0.015)
        XCTAssertEqual(p50[2], 0.5, accuracy: 0.015)
    }

    func testBundledSnapseedPackCoversEveryLUTLook() throws {
        let lutLooks = Look.all.filter { $0.recipe.lut != nil }
        XCTAssertGreaterThanOrEqual(lutLooks.count, 91, "All 91 Snapseed film styles and looks should be bundled")
        for look in lutLooks {
            let lut = try XCTUnwrap(look.recipe.lut)
            let entry = ColorLUTLibrary.entry(for: lut.id)
            XCTAssertNotNil(entry, "Missing bundled LUT data for look '\(look.id)' (lut id '\(lut.id)')")
            XCTAssertEqual(entry?.dimension, 17, "Expected 17^3 cube for \(lut.id)")
        }
        // Spot-check that KP1 renders visibly different from identity and round-trips through JSON
        let kp1 = try XCTUnwrap(Look.named("snap_kp1"))
        let base = renderPatch(r: 0.65, g: 0.48, b: 0.36, recipe: EditRecipe())
        var rec = kp1.recipe
        rec.grain = 0
        let graded = renderPatch(r: 0.65, g: 0.48, b: 0.36, recipe: rec)
        let diff = abs(base[0] - graded[0]) + abs(base[1] - graded[1]) + abs(base[2] - graded[2])
        XCTAssertGreaterThan(diff, 0.01, "KP1 LUT should visibly grade skin tone")

        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(rec)))
        XCTAssertEqual(decoded.lut, rec.lut)
        XCTAssertNil(EditRecipe().lut)
    }

    func testStartingGradeKeepsGrainForSnapseedLUTLooks() {
        var s = CameraSettings()
        s.captureLook = "snap_kp1"
        let g = s.startingGrade
        XCTAssertNotNil(g?.lut)
        XCTAssertGreaterThan(g?.grain ?? 0, 0, "Snapseed film LUT look should keep its grain")
        XCTAssertGreaterThan(g?.grainTextureValue ?? 0, 0, "Snapseed film LUT look should keep its grain texture")
    }

    /// Universal Style Strength works on physical FilmModel looks too: 100 matches untouched,
    /// 0 matches the neutral display original while keeping grain independent, and 50 is the
    /// perceptual sRGB midpoint.
    func testFilmModelStyleStrengthAndGrainIndependence() throws {
        let look = try XCTUnwrap(Look.named("portrait400"))
        var r100 = look.recipe; r100.grain = 0; r100.lookStrengthValue = 100
        var r50  = look.recipe; r50.grain = 0;  r50.lookStrengthValue = 50
        var r0   = look.recipe; r0.grain = 0;   r0.lookStrengthValue = 0

        let orig = renderPatch(r: 0.65, g: 0.45, b: 0.35, recipe: EditRecipe())
        let p0   = renderPatch(r: 0.65, g: 0.45, b: 0.35, recipe: r0)
        let p50  = renderPatch(r: 0.65, g: 0.45, b: 0.35, recipe: r50)
        let p100 = renderPatch(r: 0.65, g: 0.45, b: 0.35, recipe: r100)

        for ch in 0..<3 {
            XCTAssertEqual(p0[ch], orig[ch], accuracy: 0.015, "Film strength=0 should return to original")
            XCTAssertEqual(p50[ch], 0.5 * (p0[ch] + p100[ch]), accuracy: 0.02, "Film strength=50 should be sRGB midpoint")
        }
        // Grain stays active even when Style Strength = 0%
        var r0Grain = look.recipe; r0Grain.grain = 50; r0Grain.lookStrengthValue = 0
        let rect = CGRect(x: 0, y: 0, width: 128, height: 128)
        let src = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1, colorSpace: sRGB)!).cropped(to: rect)
        let out = EditPipeline.apply(r0Grain, to: src, developedFromRAW: false)
        var buf = [Float](repeating: 0, count: 128 * 128 * 4)
        EditPipeline.context.render(out, toBitmap: &buf, rowBytes: 128 * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
        let gVals = stride(from: 1, to: buf.count, by: 4).map { Double(buf[$0]) }
        let mean = gVals.reduce(0, +) / Double(gVals.count)
        let sd = (gVals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(gVals.count)).squareRoot()
        let expectedGrain = FilmStock.named("portrait400").grainDensity * FilmGrain.outputGain
        XCTAssertEqual(sd, expectedGrain, accuracy: expectedGrain * 0.25, "Grain should stay active at its exact stock strength even at Style Strength = 0%")

        // Tolerant JSON round-trip for FilmRecipe.strength
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(r50)))
        XCTAssertEqual(decoded.lookStrengthValue, 50)
        XCTAssertNil(r100.film?.strength, "100% stores as nil for back-compat")
    }

    /// On RAW photos (`developedFromRAW: true` with `filmNeutral`), Style Strength on film
    /// looks (Phromagraph, Punch, Noir, Golden 200) must blend cleanly between the real
    /// Original RAW develop (`0%`) and the full film look (`100%`), clearing look-owned B&W
    /// and vignette/structure at `0%` while keeping `RAWDevelopKey` stable across drags.
    func testFilmStrengthBlendsToRealOriginalRAWAnchor() throws {
        let rect = CGRect(x: 0, y: 0, width: 32, height: 32)
        // Distinct scene-linear RAW base vs Apple-rendered Original neutral develop.
        let filmBase = CIImage(color: CIColor(red: 0.22, green: 0.14, blue: 0.08, alpha: 1,
                                              colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)!)
            .cropped(to: rect)
        let originalRAW = CIImage(color: CIColor(red: 0.72, green: 0.42, blue: 0.28, alpha: 1, colorSpace: sRGB)!)
            .cropped(to: rect)

        func sample(_ image: CIImage) -> [Float] {
            var px = [Float](repeating: 0, count: 4)
            EditPipeline.context.render(image, toBitmap: &px, rowBytes: 16,
                                        bounds: CGRect(x: 16, y: 16, width: 1, height: 1),
                                        format: .RGBAf, colorSpace: sRGB)
            return px
        }

        let origPx = sample(EditPipeline.apply(EditRecipe(), to: originalRAW, developedFromRAW: true))

        for lookID in ["phromagraph", "punch", "noir", "golden200"] {
            let look = try XCTUnwrap(Look.named(lookID))
            var baseRecipe = EditRecipe()
            baseRecipe.rawInitialized = true
            baseRecipe.rawLocalTone = 100
            baseRecipe.rawBoost = 100
            baseRecipe = baseRecipe.withLook(look)
            baseRecipe.grain = 0

            var r100 = baseRecipe; r100.lookStrengthValue = 100
            var r50  = baseRecipe; r50.lookStrengthValue = 50
            var r0   = baseRecipe; r0.lookStrengthValue = 0

            let p100 = sample(EditPipeline.apply(r100, to: filmBase, developedFromRAW: true, filmNeutral: originalRAW))
            let p50  = sample(EditPipeline.apply(r50,  to: filmBase, developedFromRAW: true, filmNeutral: originalRAW))
            let p0   = sample(EditPipeline.apply(r0,   to: filmBase, developedFromRAW: true, filmNeutral: originalRAW))

            // 0% must match Original RAW (including Noir restoring full color!)
            for ch in 0..<3 {
                XCTAssertEqual(p0[ch], origPx[ch], accuracy: 0.01, "\(lookID) strength=0 ch \(ch) should match Original RAW")
                XCTAssertEqual(p50[ch], 0.5 * (p0[ch] + p100[ch]), accuracy: 0.015, "\(lookID) strength=50 ch \(ch) should be sRGB midpoint")
            }
            // Verify the look visibly changed from Original so the blend is non-trivial.
            let diff = abs(p100[0] - p0[0]) + abs(p100[1] - p0[1]) + abs(p100[2] - p0[2])
            XCTAssertGreaterThan(diff, 0.05, "\(lookID) 0% vs 100% must differ visibly")

            // Dragging Strength across 90 -> 50 -> 0 keeps the exact same RAWDevelopKey (no CIRAWFilter re-run).
            let d = RAWDefaults()
            var r90 = baseRecipe; r90.lookStrengthValue = 90
            let k100 = EditPipeline.RAWDevelopKey(recipe: r100, defaults: d, detail: false)
            let k90  = EditPipeline.RAWDevelopKey(recipe: r90,  defaults: d, detail: false)
            let k50  = EditPipeline.RAWDevelopKey(recipe: r50,  defaults: d, detail: false)
            let k0   = EditPipeline.RAWDevelopKey(recipe: r0,   defaults: d, detail: false)
            XCTAssertNotEqual(k100, k90, "\(lookID): leaving 100% requests neutral RAW develop")
            XCTAssertEqual(k90, k50, "\(lookID): dragging strength keeps RAWDevelopKey cached")
            XCTAssertEqual(k50, k0,  "\(lookID): reaching 0% keeps RAWDevelopKey cached")
        }
    }

    /// SnapseedGrain matches Snapseed 4.2.6's measured 4-axis grain laws: linear Grain
    /// amplitude, exact band-pass Laplacian-of-Gaussian autocorrelation at Texture 0,
    /// Gaussian low-pass restoration with Texture, Grain Blur pre-grain edge softening,
    /// strictly monochrome output, symmetric highlight/shadow envelope, and seamless tiling.
    func testSnapseedGrainMatchesMeasuredLaws() {
        let side = 256
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1, colorSpace: sRGB)!).cropped(to: rect)
        let unit: CGFloat = 2.0

        func measure(grain: Double, sizeSlider: Double, texture: Double, blur: Double,
                     u: CGFloat = unit) -> (std: Double, lag1: Double, lag3: Double) {
            let out = EditPipeline.addSnapseedGrain(grey, grain: grain, sizeSlider: sizeSlider,
                                                    texture: texture, blur: blur, unit: u)
            var buf = [Float](repeating: 0, count: side * side * 4)
            EditPipeline.context.render(out, toBitmap: &buf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
            let g = (0..<(side * side)).map { Double(buf[$0 * 4 + 1]) }
            let m = g.reduce(0, +) / Double(g.count)
            let v = g.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(g.count)
            func lag(_ k: Int) -> Double {
                var cov = 0.0
                for y in 0..<side {
                    let row = y * side
                    for x in 0..<(side - k) { cov += (g[row + x] - m) * (g[row + x + k] - m) }
                }
                cov /= Double(side * (side - k))
                return v > 1e-10 ? cov / v : 0
            }
            return (v.squareRoot(), lag(1), lag(3))
        }

        // 1. Linear amplitude scaling with Grain (25 -> 75 = 3x) at Snapseed Size 25 (slider 94)
        let g25 = measure(grain: 25, sizeSlider: 94, texture: 0, blur: 0)
        let g75 = measure(grain: 75, sizeSlider: 94, texture: 0, blur: 0)
        let exp25 = SnapseedGrain.targetStd(grain: 25, sizeNorm: SnapseedGrain.sizeNorm(grainSizeSlider: 94), texture: 0)
        XCTAssertEqual(g25.std, exp25, accuracy: exp25 * 0.12, "Grain 25 hits measured Snapseed std")
        XCTAssertEqual(g75.std / max(g25.std, 1e-6), 3.0, accuracy: 0.15, "Grain scales linearly with slider")

        // 2. Band-pass Laplacian-of-Gaussian autocorrelation signature at Texture = 0
        //    (Snapseed 4.2.6 probe_2000: Size 0 -> lag1 ≈ -0.25; Size 25 -> lag1 ≈ +0.51, lag3 ≈ -0.15)
        let s0   = measure(grain: 50, sizeSlider: 25,  texture: 0, blur: 0)
        let s25  = measure(grain: 50, sizeSlider: 94,  texture: 0, blur: 0)
        let s100 = measure(grain: 50, sizeSlider: 300, texture: 0, blur: 0)
        XCTAssertLessThan(s0.lag1, -0.15, "Size 0 / Texture 0 must be crisp zero-DC high-pass (negative lag-1)")
        XCTAssertEqual(s25.lag1, 0.51, accuracy: 0.08, "Size 25 / Texture 0 matches Snapseed lag-1")
        XCTAssertLessThan(s25.lag3, -0.08, "Size 25 / Texture 0 preserves Snapseed's negative band-pass ring")
        XCTAssertGreaterThan(s100.lag1, s0.lag1 + 0.9, "Larger Grain Size increases spatial correlation")

        // 3. Resolution upsampling keeps targetStd consistent at 48 MP (unit = 7.0)
        let hiRes = measure(grain: 50, sizeSlider: 94, texture: 0, blur: 0, u: 7.0)
        let exp50 = SnapseedGrain.targetStd(grain: 50, sizeNorm: SnapseedGrain.sizeNorm(grainSizeSlider: 94), texture: 0)
        XCTAssertEqual(hiRes.std, exp50, accuracy: exp50 * 0.15, "Bilinear upsampling preserves targetStd at 48 MP")

        // 4. Texture restores low-frequency Gaussian clumping while tracking targetStd
        let t0   = measure(grain: 75, sizeSlider: 162, texture: 0, blur: 0)
        let t100 = measure(grain: 75, sizeSlider: 162, texture: 1, blur: 0)
        XCTAssertGreaterThan(t100.lag1, t0.lag1 + 0.08, "Grain Texture increases spatial clumping")
        XCTAssertGreaterThan(t100.lag3, t0.lag3 + 0.30, "Grain Texture removes band-pass negative ring")
        let expT100 = SnapseedGrain.targetStd(grain: 75, sizeNorm: SnapseedGrain.sizeNorm(grainSizeSlider: 162), texture: 1)
        XCTAssertEqual(t100.std, expT100, accuracy: expT100 * 0.15, "Grain Texture matches target std")

        // 5. Grain Blur softens a sharp step edge before grain
        let left = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1, colorSpace: sRGB)!)
            .cropped(to: CGRect(x: 0, y: 0, width: side / 2, height: side))
        let right = CIImage(color: CIColor(red: 0.8, green: 0.8, blue: 0.8, alpha: 1, colorSpace: sRGB)!)
            .cropped(to: CGRect(x: side / 2, y: 0, width: side / 2, height: side))
        let edge = right.composited(over: left).cropped(to: rect)
        func edgeJump(_ blur: Double) -> Double {
            let out = EditPipeline.addSnapseedGrain(edge, grain: 50, sizeSlider: 162, texture: 0, blur: blur, unit: 4.0)
            var buf = [Float](repeating: 0, count: side * side * 4)
            EditPipeline.context.render(out, toBitmap: &buf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
            let mid = side / 2
            var sum = 0.0
            for y in 32..<(side - 32) {
                sum += abs(Double(buf[(y * side + mid + 1) * 4 + 1] - buf[(y * side + mid - 2) * 4 + 1]))
            }
            return sum / Double(side - 64)
        }
        XCTAssertLessThan(edgeJump(100), edgeJump(0) * 0.65, "Grain Blur softens underlying sharp edges")

        // 6. Snapseed 4.2.6 grain is strictly monochrome on both color and B&W photos.
        for mono in [false, true] {
            let out = EditPipeline.addSnapseedGrain(grey, grain: 75, sizeSlider: 200, texture: 0, blur: 0,
                                                    monochrome: mono, unit: unit)
            var buf = [Float](repeating: 0, count: side * side * 4)
            EditPipeline.context.render(out, toBitmap: &buf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
            let maxRG = (0..<(side * side)).map { abs(Double(buf[$0 * 4] - buf[$0 * 4 + 1])) }.max() ?? 0
            XCTAssertLessThan(maxRG, 1e-4, "Snapseed grain must be strictly monochrome (mono=\(mono))")
        }

        // 7. World-space tiled renders match full-frame renders bit-for-bit across tile seams.
        let fullOut = EditPipeline.addSnapseedGrain(grey, grain: 50, sizeSlider: 149, texture: 0.5, blur: 0, unit: 6.0)
        var fullBuf = [Float](repeating: 0, count: side * side * 4)
        EditPipeline.context.render(fullOut, toBitmap: &fullBuf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
        let tileRect = CGRect(x: 96, y: 80, width: 128, height: 128)
        var tileBuf = [Float](repeating: 0, count: 128 * 128 * 4)
        EditPipeline.context.render(fullOut, toBitmap: &tileBuf, rowBytes: 128 * 16, bounds: tileRect, format: .RGBAf, colorSpace: sRGB)
        var worstSeam: Float = 0
        for y in 0..<128 {
            for x in 0..<128 {
                let fi = ((y + 80) * side + (x + 96)) * 4 + 1
                let ti = (y * 128 + x) * 4 + 1
                worstSeam = max(worstSeam, abs(fullBuf[fi] - tileBuf[ti]))
            }
        }
        XCTAssertLessThan(worstSeam, 1e-4, "Tiled 48 MP renders must match full-frame grain seamlessly")

        // 8. Pre-LUT emulsion grain order: matte LUTs (snap_x04) naturally compress grain
        //    amplitude relative to punchier LUTs (snap_x01) at identical grain settings.
        let bright = CIImage(color: CIColor(red: 0.72, green: 0.72, blue: 0.72, alpha: 1, colorSpace: sRGB)!).cropped(to: rect)
        func recipeStd(_ lookID: String) -> Double {
            let look = Look.named(lookID)!
            let out = EditPipeline.apply(look.recipe, to: bright, developedFromRAW: false)
            var buf = [Float](repeating: 0, count: side * side * 4)
            EditPipeline.context.render(out, toBitmap: &buf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
            let g = (0..<(side * side)).map { Double(buf[$0 * 4 + 1]) }
            let m = g.reduce(0, +) / Double(g.count)
            return (g.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(g.count)).squareRoot()
        }
        XCTAssertLessThan(recipeStd("snap_x04"), recipeStd("snap_x01") * 0.85,
                          "Matte snap_x04 LUT naturally softens pre-LUT emulsion grain vs punchier snap_x01")
    }

    /// Grain Style toggle (Snapseed vs Chromagraph) and Pixel Size Grain work across Original,
    /// Snapseed LUT, and Film looks, with clean JSON round-trips and expected spatial behavior.
    func testGrainStyleToggleAndPixelSizeGrainAcrossLooks() throws {
        let side = 256
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1, colorSpace: sRGB)!).cropped(to: rect)

        func measureLag(_ r: EditRecipe) -> (std: Double, lag1: Double, lag3: Double) {
            let out = EditPipeline.apply(r, to: grey, developedFromRAW: false)
            var buf = [Float](repeating: 0, count: side * side * 4)
            EditPipeline.context.render(out, toBitmap: &buf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
            let g = (0..<(side * side)).map { Double(buf[$0 * 4 + 1]) }
            let m = g.reduce(0, +) / Double(g.count)
            let v = g.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(g.count)
            func lag(_ k: Int) -> Double {
                var cov = 0.0
                for y in 0..<side {
                    let row = y * side
                    for x in 0..<(side - k) { cov += (g[row + x] - m) * (g[row + x + k] - m) }
                }
                cov /= Double(side * (side - k))
                return v > 1e-10 ? cov / v : 0
            }
            return (v.squareRoot(), lag(1), lag(3))
        }

        // Defaults: Original & Film default to Chromagraph; Snapseed LUT defaults to Snapseed.
        var orig = EditRecipe()
        XCTAssertEqual(orig.effectiveGrainStyle, .chromagraph)
        var x01 = try XCTUnwrap(Look.named("snap_x01")).recipe
        XCTAssertEqual(x01.effectiveGrainStyle, .snapseed)
        let film = try XCTUnwrap(Look.named("phromagraph")).recipe
        XCTAssertEqual(film.effectiveGrainStyle, .chromagraph)

        // Switching Snapseed X01 to Chromagraph replaces band-pass negative lag3 with positive Gaussian lag.
        x01.grain = 60
        let x01Snap = measureLag(x01)
        x01.effectiveGrainStyle = .chromagraph
        let x01Chroma = measureLag(x01)
        XCTAssertLessThan(x01Snap.lag3, -0.05, "Snapseed style has negative band-pass ring")
        XCTAssertGreaterThan(x01Chroma.lag3, -0.03, "Chromagraph style uses positive Gaussian kernel")

        // Switching Original to Snapseed produces Snapseed's band-pass signature.
        orig.grain = 60; orig.grainSize = 94; orig.effectiveGrainStyle = .snapseed
        let origSnap = measureLag(orig)
        XCTAssertLessThan(origSnap.lag3, -0.05, "Original + Snapseed grain style renders Snapseed band-pass grain")

        // Pixel Size Grain forces 1-pixel uncorrelated grain (lag1 ≈ 0) on Snapseed, Original, and Film.
        for base in [orig, x01, film] {
            var r = base
            r.grain = 60
            r.grainSize = 250
            r.pixelGrainValue = true
            let m = measureLag(r)
            XCTAssertGreaterThan(m.std, 0.01, "Pixel Size Grain produces visible grain")
            XCTAssertEqual(m.lag1, 0, accuracy: 0.05, "Pixel Size Grain is 1-pixel uncorrelated regardless of Size")
        }

        // JSON round-trip and default nil compaction.
        var encoded = x01
        encoded.effectiveGrainStyle = .chromagraph
        encoded.pixelGrainValue = true
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(encoded)))
        XCTAssertEqual(decoded.effectiveGrainStyle, .chromagraph)
        XCTAssertTrue(decoded.pixelGrainValue)
        encoded.effectiveGrainStyle = .snapseed
        encoded.pixelGrainValue = false
        XCTAssertNil(encoded.grainStyle)
        XCTAssertNil(encoded.pixelGrain)
    }

    /// Snapseed RAW Base is OFF by default (so all Snapseed styles start from clean Apple/iPhone
    /// RAW colors with Snapseed's RAW auto-interpretation normalized out), and turning the
    /// optional toggle on applies the bundled `snap_raw_base` normalization LUT cleanly.
    func testSnapseedRawBaseToggleIsOffByDefaultAndRenders() throws {
        XCTAssertNotNil(ColorLUTLibrary.entry(for: "snap_raw_base"), "snap_raw_base LUT should be bundled")
        let kp1 = try XCTUnwrap(Look.named("snap_kp1"))
        var rOff = kp1.recipe; rOff.grain = 0
        XCTAssertFalse(rOff.lutSnapseedRawBase, "Snapseed RAW Base should be OFF by default")
        XCTAssertNil(rOff.lut?.rawBase)

        var rOn = rOff
        rOn.lutSnapseedRawBase = true
        XCTAssertEqual(rOn.lut?.rawBase, true)
        let pOff = renderPatch(r: 0.25, g: 0.25, b: 0.25, recipe: rOff)
        let pOn  = renderPatch(r: 0.25, g: 0.25, b: 0.25, recipe: rOn)
        let diff = abs(pOff[0] - pOn[0]) + abs(pOff[1] - pOn[1]) + abs(pOff[2] - pOn[2])
        XCTAssertGreaterThan(diff, 0.015, "Toggling Snapseed RAW Base should visibly apply the RAW base normalization")

        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(rOn)))
        XCTAssertTrue(decoded.lutSnapseedRawBase)
        rOn.lutSnapseedRawBase = false
        XCTAssertNil(rOn.lut?.rawBase, "OFF stores as nil for back-compat")
    }

    /// Optical Glow / Bloom (Texture -> Glow) and all 15 Snapseed Looks (including Faded Glow,
    /// Golden Glow, Vintage Glow, Venice '76, Cinematic Film, Bright, Portrait, Smooth).
    func testOpticalGlowAndAll15SnapseedLooks() throws {
        XCTAssertEqual(LookSet.snapseedLooks.looks.count, 15)
        let fadedGlow = try XCTUnwrap(Look.named("snap_look_faded_glow"))
        XCTAssertEqual(fadedGlow.name, "Faded Glow")
        XCTAssertEqual(fadedGlow.recipe.glowValue, 39)
        XCTAssertEqual(fadedGlow.recipe.glowWarmthValue, -20)
        XCTAssertEqual(fadedGlow.recipe.glowSaturationValue, -18)

        // Bright square in a dark field so optical glow visibly blooms into surrounding dark pixels
        let side = 128
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let bg = CIImage(color: CIColor(red: 0.08, green: 0.08, blue: 0.08, alpha: 1, colorSpace: sRGB)!).cropped(to: rect)
        let sq = CIImage(color: CIColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1, colorSpace: sRGB)!)
            .cropped(to: CGRect(x: 48, y: 48, width: 32, height: 32))
        let img = sq.composited(over: bg).cropped(to: rect)

        func sampleOuter(glow: Double, warmth: Double = 0) -> [Double] {
            var r = EditRecipe()
            r.glowValue = glow
            r.glowWarmthValue = warmth
            let out = EditPipeline.apply(r, to: img, developedFromRAW: false)
            var buf = [Float](repeating: 0, count: side * side * 4)
            EditPipeline.context.render(out, toBitmap: &buf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
            // Sample dark pixel just outside the bright square (x=42, y=64)
            let idx = (64 * side + 42) * 4
            return [Double(buf[idx]), Double(buf[idx + 1]), Double(buf[idx + 2])]
        }

        let p0 = sampleOuter(glow: 0)
        let p60 = sampleOuter(glow: 60, warmth: 0)
        let pWarm = sampleOuter(glow: 60, warmth: 80)
        let pCool = sampleOuter(glow: 60, warmth: -80)
        XCTAssertEqual(p0[1], 0.08, accuracy: 0.01, "Glow 0 leaves image untouched")
        XCTAssertGreaterThan(p60[1], p0[1] + 0.02, "Optical Glow visibly blooms bright highlights into adjacent shadows")
        XCTAssertGreaterThan(pWarm[0] - pWarm[2], pCool[0] - pCool[2] + 0.01, "Glow Warmth shifts halo red vs blue")

        // Round-trip through JSON
        var rec = fadedGlow.recipe
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(try JSONEncoder().encode(rec)))
        XCTAssertEqual(decoded.glowValue, 39)
        XCTAssertEqual(decoded.glowWarmthValue, -20)
        XCTAssertEqual(decoded.glowSaturationValue, -18)
        rec.glowValue = 0
        XCTAssertNil(rec.glow, "Glow 0 stores as nil for back-compat")
    }

    /// Every Point & Shoot filter defaults to Chromagraph grain settings (engine, size, texture,
    /// blur, pixel off, stock grain) and every Snapseed filter defaults to Snapseed grain settings,
    /// both fresh and when switching from a heavily customized look in the other family.
    func testFilterSelectionDefaultsToFamilyGrainSettings() throws {
        for look in Look.all {
            let r = look.recipe
            let isSnapseed = look.id.hasPrefix("snap_")
            if isSnapseed {
                XCTAssertNotNil(r.lut, "\(look.id) should use ColorLUT")
                XCTAssertNil(r.film, "\(look.id) should not set FilmRecipe")
                XCTAssertEqual(r.effectiveGrainStyle, .snapseed, "\(look.id) should default to Snapseed grain")
                XCTAssertNil(r.grainStyle, "\(look.id) should leave grainStyle nil (implicit default)")
                XCTAssertFalse(r.pixelGrainValue, "\(look.id) should have Pixel Size off by default")
                XCTAssertEqual(r.grainBlurValue, 0, "\(look.id) should have Grain Blur 0 by default")
            } else {
                XCTAssertNil(r.lut, "\(look.id) should not use ColorLUT")
                XCTAssertEqual(r.effectiveGrainStyle, .chromagraph, "\(look.id) should default to Chromagraph grain")
                XCTAssertNil(r.grainStyle, "\(look.id) should leave grainStyle nil (implicit default)")
                XCTAssertFalse(r.pixelGrainValue, "\(look.id) should have Pixel Size off by default")
                XCTAssertEqual(r.grainSizeValue, 100, "\(look.id) should default to 1.00x Chromagraph size")
                XCTAssertEqual(r.grainTextureValue, 0, "\(look.id) should default to 0 grain texture")
                XCTAssertEqual(r.grainBlurValue, 0, "\(look.id) should default to 0 grain blur")
                if look.id == "none" || look.id == "phromagraph" {
                    XCTAssertEqual(r.grain, 0, "\(look.id) starts with grain off")
                } else {
                    XCTAssertEqual(r.grain, FilmRecipe.defaultGrain, "\(look.id) starts at P&S default grain")
                }
            }
        }

        // Switching from a customized Snapseed look (with Chromagraph override, Pixel Size ON,
        // custom sliders) to a P&S look resets completely to P&S grain defaults.
        let kp1 = try XCTUnwrap(Look.named("snap_kp1"))
        let portrait = try XCTUnwrap(Look.named("portrait400"))
        let phroma = try XCTUnwrap(Look.named("phromagraph"))
        let original = Look.all[0]
        let pop = try XCTUnwrap(Look.named("snap_look_pop"))

        var customSnap = kp1.recipe
        customSnap.effectiveGrainStyle = .chromagraph
        customSnap.pixelGrainValue = true
        customSnap.grain = 140
        customSnap.grainSize = 240
        customSnap.grainTexture = 85
        customSnap.grainBlur = 60

        let toPortrait = customSnap.withLook(portrait)
        XCTAssertEqual(toPortrait.effectiveGrainStyle, .chromagraph)
        XCTAssertNil(toPortrait.grainStyle)
        XCTAssertFalse(toPortrait.pixelGrainValue)
        XCTAssertEqual(toPortrait.grain, FilmRecipe.defaultGrain)
        XCTAssertEqual(toPortrait.grainSizeValue, 100)
        XCTAssertEqual(toPortrait.grainTextureValue, 0)
        XCTAssertEqual(toPortrait.grainBlurValue, 0)

        let toOriginal = customSnap.withLook(original)
        XCTAssertEqual(toOriginal.effectiveGrainStyle, .chromagraph)
        XCTAssertNil(toOriginal.grainStyle)
        XCTAssertFalse(toOriginal.pixelGrainValue)
        XCTAssertEqual(toOriginal.grain, 0)

        // Switching from a customized P&S look (with Snapseed override, Pixel Size ON, custom
        // sliders) to a Snapseed look resets completely to Snapseed's exact defaults.
        var customPS = portrait.recipe
        customPS.effectiveGrainStyle = .snapseed
        customPS.pixelGrainValue = true
        customPS.grain = 180
        customPS.grainSize = 280
        customPS.grainTexture = 90
        customPS.grainBlur = 50

        let toKP1 = customPS.withLook(kp1)
        XCTAssertEqual(toKP1.effectiveGrainStyle, .snapseed)
        XCTAssertNil(toKP1.grainStyle)
        XCTAssertFalse(toKP1.pixelGrainValue)
        XCTAssertEqual(toKP1.grain, 25)
        XCTAssertEqual(toKP1.grainSizeValue, 149)
        XCTAssertEqual(toKP1.grainTextureValue, 50)
        XCTAssertEqual(toKP1.grainBlurValue, 0)

        // Toggling Grain ON for a zero-grain look uses that family's default (P&S = 50, Snapseed = 25 / Size 94).
        var phromaOn = phroma.recipe
        XCTAssertEqual(phromaOn.grain, 0)
        phromaOn.enableDefaultGrain()
        XCTAssertEqual(phromaOn.grain, FilmRecipe.defaultGrain, "Phromagraph Grain ON should use P&S default (50)")
        XCTAssertEqual(phromaOn.grainSizeValue, 100)

        var popOn = pop.recipe
        XCTAssertEqual(popOn.grain, 0)
        popOn.enableDefaultGrain()
        XCTAssertEqual(popOn.grain, 25, "Snapseed Look Grain ON should use Snapseed default (25)")
        XCTAssertEqual(popOn.grainSizeValue, 94, "Snapseed Look Grain ON should default to Snapseed Size 25 (94)")

        // Re-enabling after toggling off on the same look restores the remembered value.
        var customRestore = portrait.recipe
        customRestore.grain = 0
        customRestore.enableDefaultGrain(remembered: 82)
        XCTAssertEqual(customRestore.grain, 82)
    }
}
