import AVFoundation
import ImageIO
import XCTest
@testable import PointAndShoot

/// Stacked RAW's "Protect highlights": how many stops under, how many frames, how the
/// exposure is taken off, the DNG's baseline that pays it back, and the develop that keeps
/// the protected highlights (scene light from the metered exposure, headroom, a starting
/// Highlight Recovery).
final class HighlightProtectTests: XCTestCase {

    // MARK: Choosing k

    func testAutoPicksStopsFromTheBlownShare() {
        XCTAssertEqual(HighlightProtect.autoStops(blown: 0), 0, "Nothing blown: shoot as metered")
        XCTAssertEqual(HighlightProtect.autoStops(blown: 0.0005), 0, "A stray specular isn't worth it")
        XCTAssertEqual(HighlightProtect.autoStops(blown: 0.005), 1)
        XCTAssertEqual(HighlightProtect.autoStops(blown: 0.03), 2)
        XCTAssertEqual(HighlightProtect.autoStops(blown: 0.3), 3)
        XCTAssertEqual(HighlightProtect.autoStops(blown: 1), HighlightProtect.maxStops)
        // Monotone: more blown never protects less.
        var last = 0
        for i in 0...1000 {
            let k = HighlightProtect.autoStops(blown: Double(i) / 1000)
            XCTAssertGreaterThanOrEqual(k, last)
            last = k
        }
    }

    func testSettingOverridesAuto() {
        XCTAssertEqual(HighlightProtect.stops(setting: HighlightProtect.auto, blown: 0.3), 3)
        XCTAssertEqual(HighlightProtect.stops(setting: HighlightProtect.auto, blown: nil), 0)
        XCTAssertEqual(HighlightProtect.stops(setting: 0, blown: 0.9), 0, "Off is off")
        XCTAssertEqual(HighlightProtect.stops(setting: 2, blown: 0), 2, "A fixed setting ignores the view")
        XCTAssertEqual(HighlightProtect.stops(setting: 9, blown: 0), 3, "Clamped")
        XCTAssertEqual(HighlightProtect.choices.map(HighlightProtect.label), ["Auto", "Off", "1", "2", "3"])
    }

    // MARK: Frames

    func testDarkerStacksTakeMoreFrames() {
        for chosen in RawStackFrames.choices {
            XCTAssertEqual(HighlightProtect.frames(chosen: chosen, stops: 0), chosen, "k = 0 is today's stack")
            XCTAssertEqual(HighlightProtect.frames(chosen: chosen, stops: 1), max(chosen, 8))
            XCTAssertEqual(HighlightProtect.frames(chosen: chosen, stops: 2), 16)
            XCTAssertEqual(HighlightProtect.frames(chosen: chosen, stops: 3), 16)
        }
        XCTAssertEqual(HighlightProtect.frames(chosen: 40, stops: 1), 16, "Never over 16")
    }

    func testPlannerTakesTheStopsOnlyWhenItStacks() {
        var s = CameraSettings()
        s.rawMode = .bayer
        s.rawStack = true
        s.rawStackFrames = 4
        var caps = PhotoPlanner.Capabilities(bayerRAW: true, proRAW: true, hevc: true, flash: true, zoomed: false)
        caps.bracketMax = 3
        let d = PhotoPlanner.decide(s, burst: false, caps: caps, protect: 2)
        XCTAssertEqual(d.protectStops, 2)
        XCTAssertEqual(d.stackFrames, 16)
        XCTAssertEqual(RawStackFrames.brackets(frames: d.stackFrames, max: caps.bracketMax), [3, 3, 3, 3, 2, 2],
                       "Still split by the bracket limit")
        XCTAssertEqual(PhotoPlanner.decide(s, burst: false, caps: caps).stackFrames, 4, "No protection: as chosen")
        // Not stacking (zoomed): nothing to protect.
        caps.zoomed = true
        XCTAssertEqual(PhotoPlanner.decide(s, burst: false, caps: caps, protect: 2).protectStops, 0)
    }

    // MARK: Exposure

    func testShutterFirstThenISO() {
        // Plenty of shutter: all of it from the shutter, ISO untouched.
        var e = HighlightProtect.split(duration: 1.0 / 60, iso: 400, stops: 2, minDuration: 1.0 / 8000, minISO: 32)
        XCTAssertEqual(e.duration, 1.0 / 240, accuracy: 1e-9)
        XCTAssertEqual(e.iso, 400)
        XCTAssertEqual(e.achieved, 2)
        // The shutter runs out: the rest from the ISO.
        e = HighlightProtect.split(duration: 1.0 / 6000, iso: 400, stops: 2, minDuration: 1.0 / 8000, minISO: 32)
        XCTAssertEqual(e.duration, 1.0 / 8000, accuracy: 1e-12)
        XCTAssertEqual(e.iso, 400.0 / 4 * 8000 / 6000, accuracy: 1e-6)
        XCTAssertEqual(e.achieved, 2)
        // Both at their limits: less than asked, and it says so (the baseline gets only that).
        e = HighlightProtect.split(duration: 1.0 / 8000, iso: 40, stops: 2, minDuration: 1.0 / 8000, minISO: 32)
        XCTAssertEqual(e.iso, 32)
        XCTAssertEqual(e.achieved, 0.32, accuracy: 0.005)
        // k = 0: unchanged.
        e = HighlightProtect.split(duration: 0.01, iso: 100, stops: 0, minDuration: 1e-4, minISO: 32)
        XCTAssertEqual(e.duration, 0.01)
        XCTAssertEqual(e.iso, 100)
        XCTAssertEqual(e.achieved, 0)
    }

    func testSplitNeverLeavesTheDeviceRanges() {
        for k in 0...3 {
            for t in [1.0 / 8000, 1.0 / 2000, 1.0 / 120, 1.0 / 4] {
                for iso in [32.0, 50, 400, 3200] {
                    let e = HighlightProtect.split(duration: t, iso: iso, stops: Double(k), minDuration: 1.0 / 8000, minISO: 32)
                    XCTAssertGreaterThanOrEqual(e.duration, 1.0 / 8000 - 1e-12)
                    XCTAssertGreaterThanOrEqual(e.iso, 32 - 1e-9)
                    XCTAssertLessThanOrEqual(e.duration, t)
                    XCTAssertLessThanOrEqual(e.iso, iso)
                    XCTAssertLessThanOrEqual(e.achieved, Double(k) + 1e-9)
                    XCTAssertEqual(e.achieved, log2(t * iso / (e.duration * e.iso)), accuracy: 0.006)
                }
            }
        }
    }

    // MARK: DNG

    func testBaselineExposureIsAddedOrRaised() throws {
        let dng = TestDNG.make(width: 64, height: 48, bayer: true)
        XCTAssertNil(try DNGPatcher.baselineExposure(in: dng))
        let added = try DNGPatcher.withBaselineExposure(adding: 2, to: dng)
        XCTAssertEqual(try XCTUnwrap(DNGPatcher.baselineExposure(in: added)), 2, accuracy: 1e-5)
        XCTAssertEqual(try DNGPatcher.rawImage(in: added).width, 64, "The raw image is untouched")
        let raised = try DNGPatcher.withBaselineExposure(adding: 0.5, to: added)
        XCTAssertEqual(try XCTUnwrap(DNGPatcher.baselineExposure(in: raised)), 2.5, accuracy: 1e-5)
        XCTAssertEqual(raised.count, added.count, "An existing value is rewritten in place")
        XCTAssertEqual(try DNGPatcher.withBaselineExposure(adding: 0, to: dng), dng)

        // ImageIO (what CIRAWFilter reads) reads the patched file wherever it reads the plain
        // one (the simulator may read neither), and sees the new baseline.
        func properties(_ data: Data) -> [String: Any]? {
            CGImageSourceCreateWithData(data as CFData, nil)
                .flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any] }
        }
        guard let plain = properties(dng) else { return }
        let props = try XCTUnwrap(properties(added), "ImageIO reads the plain DNG but not the patched one")
        XCTAssertEqual(props[kCGImagePropertyPixelWidth as String] as? Int, plain[kCGImagePropertyPixelWidth as String] as? Int)
        if let dngProps = props[kCGImagePropertyDNGDictionary as String] as? [String: Any] {
            let baseline = try XCTUnwrap(dngProps[kCGImagePropertyDNGBaselineExposure as String] as? NSNumber)
            XCTAssertEqual(baseline.doubleValue, 2, accuracy: 1e-4)
        }
    }

    func testBaselineOnAMergedDNG() throws {
        let dng = TestDNG.make(width: 64, height: 48, bayer: true)
        let merged = try DNGPatcher.replacingRaw(in: dng, samples: .init(repeating: 1000, count: 64 * 48),
                                                 width: 64, height: 48, scale: 2)
        let out = try DNGPatcher.withBaselineExposure(adding: 1.68, to: merged)
        XCTAssertEqual(try XCTUnwrap(DNGPatcher.baselineExposure(in: out)), 1.68, accuracy: 1e-5)
        XCTAssertEqual(try DNGPatcher.rawImage(in: out).compression, 1, "Still the merged, uncompressed mosaic")
    }

    // MARK: Library and develop

    private func protectedStack(_ k: Double?) -> Shot {
        var shot = Shot(kind: .bayerRAW, original: "original.dng")
        shot.stackFrames = 16
        shot.stackUnderexposure = k
        // EXIF of the frames: 2 stops shorter than the metered 1/60 s at ISO 400, f/1.6.
        shot.exposureTime = 1.0 / 240
        shot.fNumber = 1.6
        shot.iso = 400
        return shot
    }

    func testFilmDevelopUsesTheMeteredScene() throws {
        let shot = protectedStack(2)
        let metered = try XCTUnwrap(shot.ev100) - 2
        XCTAssertEqual(try XCTUnwrap(shot.sceneEV100), metered, accuracy: 1e-9)
        var look = try XCTUnwrap(Look.named("phromagraph")).recipe
        look.rawFilmExposure = nil
        let settled = look.withFilmDevelopExposure(for: shot)
        let expected = (EditRecipe.filmRAWExposure(bayer: true, ev100: metered) * 100).rounded() / 100
        XCTAssertEqual(try XCTUnwrap(settled.rawFilmExposure), expected, accuracy: 1e-9,
                       "Not nudged brighter by the shorter shutter in the EXIF")
        XCTAssertEqual(settled.rawHeadroom, true, "A protected stack keeps the develop's headroom")
        XCTAssertTrue(settled.recoversHighlights)
        XCTAssertEqual(EditPipeline.rawExposureSplit(settled).after, EditPipeline.recoveryHeadroom, accuracy: 1e-9)

        // An ordinary shot: unchanged.
        let plain = protectedStack(nil)
        XCTAssertEqual(plain.sceneEV100, plain.ev100)
        let p = look.withFilmDevelopExposure(for: plain)
        XCTAssertNil(p.rawHeadroom)
        XCTAssertFalse(p.recoversHighlights)
        // Original (no film): no headroom flag (its develop has no film shoulder to feed).
        XCTAssertNil(EditRecipe().withFilmDevelopExposure(for: shot).rawHeadroom)
    }

    func testStartingRecovery() {
        XCTAssertNil(HighlightProtect.startingRecovery(stops: 0))
        XCTAssertEqual(HighlightProtect.startingRecovery(stops: 1), 30)
        XCTAssertEqual(HighlightProtect.startingRecovery(stops: 2), 50)
        XCTAssertEqual(HighlightProtect.startingRecovery(stops: 3), 70)
        XCTAssertEqual(HighlightProtect.startingRecovery(stops: 0.32), 30)
    }

    func testBadge() {
        var shot = protectedStack(2)
        XCTAssertEqual(shot.badge, "RAW ×16 · −2 EV")
        shot.stackUnderexposure = 1.68
        XCTAssertEqual(shot.badge, "RAW ×16 · −1.7 EV")
        shot.stackUnderexposure = nil
        XCTAssertEqual(shot.badge, "RAW ×16")
    }

    // MARK: Back-compat

    func testOlderRecordsDecode() throws {
        let shot = protectedStack(2)
        let back = try JSONDecoder().decode(Shot.self, from: JSONEncoder().encode(shot))
        XCTAssertEqual(back.stackUnderexposure, 2)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(shot)) as? [String: Any])
        object.removeValue(forKey: "stackUnderexposure")
        XCTAssertNil(try JSONDecoder().decode(Shot.self, from: JSONSerialization.data(withJSONObject: object)).stackUnderexposure)
        object["stackUnderexposure"] = "two"
        XCTAssertNil(try JSONDecoder().decode(Shot.self, from: JSONSerialization.data(withJSONObject: object)).stackUnderexposure)

        // Settings saved before the option: Auto.
        var settings = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(CameraSettings())) as? [String: Any])
        settings.removeValue(forKey: "rawStackProtect")
        let s = try XCTUnwrap(CameraSettings.decodeSaved(JSONSerialization.data(withJSONObject: settings)))
        XCTAssertEqual(s.rawStackProtect, HighlightProtect.auto)

        // Grades saved before the headroom flag: none.
        var grade = try XCTUnwrap(Look.named("phromagraph")).recipe
        grade.rawHeadroom = true
        var g = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(grade)) as? [String: Any])
        let withFlag = try JSONSerialization.data(withJSONObject: g)
        XCTAssertEqual(EditRecipe.decodeSaved(withFlag)?.rawHeadroom, true)
        g.removeValue(forKey: "rawHeadroom")
        let without = try JSONSerialization.data(withJSONObject: g)
        XCTAssertNil(EditRecipe.decodeSaved(without)?.rawHeadroom)
    }

    func testAutoMeasuresTheLiveViewOnlyWhenItNeedsTo() {
        var s = CameraSettings()
        XCTAssertFalse(s.measuresLiveForStack, "Stacked RAW off")
        s.rawStack = true
        XCTAssertTrue(s.measuresLiveForStack, "Auto is the default")
        s.rawStackProtect = 1
        XCTAssertFalse(s.measuresLiveForStack)
    }
}
