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
    /// amplitude, exact Size scaling, Texture clumping (higher lag-1 correlation), and
    /// Grain Blur pre-grain edge softening.
    func testSnapseedGrainMatchesMeasuredLaws() {
        let side = 256
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1, colorSpace: sRGB)!).cropped(to: rect)
        let unit: CGFloat = 2.0

        func measure(grain: Double, sizeSlider: Double, texture: Double, blur: Double) -> (std: Double, lag1: Double) {
            let out = EditPipeline.addSnapseedGrain(grey, grain: grain, sizeSlider: sizeSlider,
                                                    texture: texture, blur: blur, unit: unit)
            var buf = [Float](repeating: 0, count: side * side * 4)
            EditPipeline.context.render(out, toBitmap: &buf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
            let g = (0..<(side * side)).map { Double(buf[$0 * 4 + 1]) }
            let m = g.reduce(0, +) / Double(g.count)
            let v = g.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(g.count)
            var cov = 0.0
            for y in 0..<side {
                let row = y * side
                for x in 0..<(side - 1) { cov += (g[row + x] - m) * (g[row + x + 1] - m) }
            }
            cov /= Double(side * (side - 1))
            return (v.squareRoot(), v > 1e-10 ? cov / v : 0)
        }

        // 1. Linear amplitude scaling with Grain (25 -> 75 = 3x) at Snapseed Size 25 (slider 94)
        let g25 = measure(grain: 25, sizeSlider: 94, texture: 0, blur: 0)
        let g75 = measure(grain: 75, sizeSlider: 94, texture: 0, blur: 0)
        let exp25 = SnapseedGrain.targetStd(grain: 25, sizeNorm: SnapseedGrain.sizeNorm(grainSizeSlider: 94), texture: 0)
        XCTAssertEqual(g25.std, exp25, accuracy: exp25 * 0.25, "Grain 25 hits measured Snapseed std")
        XCTAssertEqual(g75.std / max(g25.std, 1e-6), 3.0, accuracy: 0.35, "Grain scales linearly with slider")

        // 2. Size increases spatial correlation
        let s0   = measure(grain: 75, sizeSlider: 25,  texture: 0, blur: 0)
        let s100 = measure(grain: 75, sizeSlider: 300, texture: 0, blur: 0)
        XCTAssertGreaterThan(s100.lag1, s0.lag1 + 0.15, "Larger Grain Size increases spatial correlation")

        // 3. Texture increases spatial clumping while tracking targetStd
        let t0   = measure(grain: 75, sizeSlider: 162, texture: 0, blur: 0)
        let t100 = measure(grain: 75, sizeSlider: 162, texture: 1, blur: 0)
        XCTAssertGreaterThan(t100.lag1, t0.lag1 + 0.03, "Grain Texture increases spatial clumping")
        let expT100 = SnapseedGrain.targetStd(grain: 75, sizeNorm: SnapseedGrain.sizeNorm(grainSizeSlider: 162), texture: 1)
        XCTAssertEqual(t100.std, expT100, accuracy: expT100 * 0.25, "Grain Texture matches target std")

        // 4. Grain Blur softens a sharp step edge before grain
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

        // 5. Color photos get subtle dye chroma scatter; monochrome stays strictly pure grey.
        func chromaStd(monochrome: Bool) -> Double {
            let out = EditPipeline.addSnapseedGrain(grey, grain: 75, sizeSlider: 200, texture: 0, blur: 0,
                                                    monochrome: monochrome, unit: unit)
            var buf = [Float](repeating: 0, count: side * side * 4)
            EditPipeline.context.render(out, toBitmap: &buf, rowBytes: side * 16, bounds: rect, format: .RGBAf, colorSpace: sRGB)
            let diffs = (0..<(side * side)).map { Double(buf[$0 * 4] - buf[$0 * 4 + 1]) }
            let mean = diffs.reduce(0, +) / Double(diffs.count)
            return (diffs.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(diffs.count)).squareRoot()
        }
        XCTAssertLessThan(chromaStd(monochrome: true), 1e-4, "Monochrome Snapseed grain must have zero color speckle")
        XCTAssertGreaterThan(chromaStd(monochrome: false), 0.004, "Color Snapseed grain includes subtle organic dye chroma")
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
}
