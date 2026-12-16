import AVFoundation
import XCTest
@testable import PointAndShoot

/// Stacked RAW's "Also shoot ProRAW to compare": ProRAW is on in the photo output while the
/// shots themselves stay Bayer, the comparison is planned only with a stack, and the
/// library records which stack a comparison belongs to.
final class StackCompareTests: XCTestCase {
    private func settings(rawMode: RawMode = .bayer, proRAWAvailable: Bool = true,
                          stack: Bool = true, compare: Bool = true) -> CameraSettings {
        var s = CameraSettings()
        s.rawMode = rawMode
        s.proRAWAvailable = proRAWAvailable
        s.rawStack = stack
        s.rawStackCompare = compare
        return s
    }

    private var everySetting: [CameraSettings] {
        var out: [CameraSettings] = []
        for raw in RawMode.allCases {
            for available in [true, false] {
                for stack in [true, false] {
                    for compare in [true, false] {
                        for flash in [FlashSetting.off, .on] {
                            for resolution in PhotoResolution.allCases {
                                var s = settings(rawMode: raw, proRAWAvailable: available, stack: stack, compare: compare)
                                s.flash = flash
                                s.resolution = resolution
                                out.append(s)
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    // MARK: Settings

    func testCompareIsOnByDefaultAndLoadsFromOlderSaves() throws {
        XCTAssertTrue(CameraSettings().rawStackCompare, "On while Stacked RAW is experimental")
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(CameraSettings())) as? [String: Any])
        old.removeValue(forKey: "rawStackCompare")
        old["rawStack"] = true
        let s = try XCTUnwrap(CameraSettings.decodeSaved(JSONSerialization.data(withJSONObject: old)))
        XCTAssertTrue(s.rawStack)
        XCTAssertTrue(s.rawStackCompare, "Settings saved before the option take its default")
        old["rawStackCompare"] = false
        let off = try XCTUnwrap(CameraSettings.decodeSaved(JSONSerialization.data(withJSONObject: old)))
        XCTAssertFalse(off.rawStackCompare)
    }

    func testCompareOnlyWhereTheresProRAW() {
        XCTAssertTrue(settings().stackComparesProRAW)
        XCTAssertFalse(settings(proRAWAvailable: false).stackComparesProRAW, "No ProRAW on a non-Pro iPhone")
        XCTAssertFalse(settings(stack: false).stackComparesProRAW, "Only with Stacked RAW")
        XCTAssertFalse(settings(compare: false).stackComparesProRAW)
    }

    /// The output's ProRAW is never off while ProRAW is what we shoot (with it off, every
    /// "ProRAW" shot silently came out Bayer); it's on beyond that only for the comparison.
    func testProRAWOnOutputCoversShootingProRAWAndOnlyAddsTheComparison() {
        for s in everySetting {
            let ctx = "raw=\(s.rawMode) available=\(s.proRAWAvailable) stack=\(s.rawStack) compare=\(s.rawStackCompare)"
            XCTAssertEqual(CameraController.proRAWActive(s), s.proRAWOnOutput, ctx)
            if s.shootsProRAW { XCTAssertTrue(s.proRAWOnOutput, ctx) }
            if s.proRAWOnOutput && !s.shootsProRAW { XCTAssertTrue(s.stackComparesProRAW, ctx) }
            if !s.proRAWAvailable { XCTAssertFalse(s.proRAWOnOutput, "Never on a phone without ProRAW: \(ctx)") }
        }
        // Bayer mode with the comparison: ProRAW on in the output, zoom still locked.
        let s = settings()
        XCTAssertFalse(s.shootsProRAW)
        XCTAssertTrue(s.proRAWOnOutput)
        XCTAssertTrue(s.zoomLocked, "The comparison never unlocks zoom for Bayer RAW")
    }

    // MARK: Planner

    /// With ProRAW on in the output only for the comparison, the output offers ProRAW too:
    /// every shot that isn't the comparison must still be what Bayer mode asks for.
    func testBayerShotsStayBayerWithProRAWOnForTheComparison() {
        let s = settings()
        XCTAssertTrue(s.proRAWOnOutput)
        // The output with ProRAW on: both formats.
        var caps = PhotoPlanner.Capabilities(bayerRAW: true, proRAW: true, hevc: true, flash: true, zoomed: false)
        for bracketMax in [2, 3, 4] {
            caps.bracketMax = bracketMax
            let d = PhotoPlanner.decide(s, burst: false, caps: caps)
            XCTAssertEqual(d.raw, .bayer, "The stack's frames are Bayer")
            XCTAssertGreaterThan(d.stackFrames, 0)
            XCTAssertTrue(d.compareProRAW)
            XCTAssertEqual(d.prioritization, .speed)
            XCTAssertTrue(d.standardDimensions)
        }
        // A press that can't stack for another reason (flash) is the usual Bayer frame.
        var flash = s
        flash.flash = .on
        caps.bracketMax = 3
        let f = PhotoPlanner.decide(flash, burst: false, caps: caps)
        XCTAssertEqual(f.raw, .bayer, "Not stacking (flash) in Bayer mode is still Bayer, not ProRAW")
        XCTAssertEqual(f.stackFrames, 0)
        XCTAssertFalse(f.compareProRAW)
        XCTAssertNotNil(f.fallbackNote)
        // Stacked RAW off but the output still offering ProRAW: Bayer.
        let plain = PhotoPlanner.decide(settings(stack: false), burst: false, caps: caps)
        XCTAssertEqual(plain.raw, .bayer)
        XCTAssertNil(plain.fallbackNote)
        XCTAssertFalse(plain.compareProRAW)
        // Bursts never take RAW.
        XCTAssertEqual(PhotoPlanner.decide(s, burst: true, caps: caps).raw, .none)
    }

    func testComparisonPlannedOnlyWithAStackAndAProRAWFormat() {
        var checked = 0
        for s in everySetting {
            for bayer in [false, true] {
                for proRAW in [false, true] {
                    for zoomed in [false, true] {
                        for bracketMax in [0, 3] {
                            for burst in [false, true] {
                                var caps = PhotoPlanner.Capabilities(bayerRAW: bayer, proRAW: proRAW, hevc: true, flash: true, zoomed: zoomed)
                                caps.bracketMax = bracketMax
                                let d = PhotoPlanner.decide(s, burst: burst, caps: caps)
                                let ctx = "raw=\(s.rawMode) stack=\(s.rawStack) compare=\(s.rawStackCompare) flash=\(s.flash) burst=\(burst) caps=\(caps)"
                                checked += 1
                                if d.compareProRAW {
                                    XCTAssertGreaterThan(d.stackFrames, 0, "A comparison only with a stack: \(ctx)")
                                    XCTAssertTrue(s.stackComparesProRAW && caps.proRAW, ctx)
                                }
                                if d.stackFrames > 0 {
                                    XCTAssertEqual(d.raw, .bayer, ctx)
                                    XCTAssertEqual(d.compareProRAW, s.stackComparesProRAW && caps.proRAW, ctx)
                                }
                                if zoomed { XCTAssertNotEqual(d.raw, .bayer, "Bayer while zoomed crashes: \(ctx)") }
                                if d.raw == .proRAW { XCTAssertTrue(caps.proRAW, ctx) }
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(checked, 1000)
    }

    /// No brackets with ProRAW on (the limit may drop): the ProRAW is still the moment.
    func testNoBracketsWithTheComparisonSavesTheProRAW() {
        var caps = PhotoPlanner.Capabilities(bayerRAW: true, proRAW: true, hevc: true, flash: true, zoomed: false)
        caps.bracketMax = 0
        let d = PhotoPlanner.decide(settings(), burst: false, caps: caps)
        XCTAssertEqual(d.raw, .proRAW)
        XCTAssertEqual(d.stackFrames, 0)
        XCTAssertFalse(d.compareProRAW)
        XCTAssertEqual(d.prioritization, .quality)
        XCTAssertFalse(d.flash)
        XCTAssertTrue(d.fallbackNote?.contains("ProRAW") == true, d.fallbackNote ?? "no note")
        // Without the comparison it stays one Bayer frame.
        let single = PhotoPlanner.decide(settings(compare: false), burst: false, caps: caps)
        XCTAssertEqual(single.raw, .bayer)
        XCTAssertNotNil(single.fallbackNote)
    }

    func testComparisonIsAnOrdinaryProRAW() {
        var s = settings()
        s.resolution = .standard
        var d = PhotoPlanner.comparison(s, caps: .init())
        XCTAssertEqual(d.raw, .proRAW)
        XCTAssertEqual(d.prioritization, .quality)
        XCTAssertTrue(d.standardDimensions)
        XCTAssertFalse(d.flash)
        XCTAssertEqual(d.stackFrames, 0)
        s.resolution = .max
        d = PhotoPlanner.comparison(s, caps: .init())
        XCTAssertFalse(d.standardDimensions, "Max resolution when chosen, like any ProRAW shot")
    }

    // MARK: Library

    func testShotRecordsWhichStackItCompares() throws {
        let stackID = UUID()
        var shot = Shot(kind: .proRAW, original: "original.dng")
        shot.compareOf = stackID
        let back = try JSONDecoder().decode(Shot.self, from: JSONEncoder().encode(shot))
        XCTAssertEqual(back.compareOf, stackID)

        // shot.json from before the field, and a malformed value, load with none.
        let plain = try JSONEncoder().encode(Shot(kind: .proRAW, original: "original.dng"))
        XCTAssertNil(try JSONDecoder().decode(Shot.self, from: plain).compareOf)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        object["compareOf"] = "not a uuid"
        let odd = try JSONDecoder().decode(Shot.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(odd.compareOf)
    }

    func testBadgesTellThePairApart() {
        var compare = Shot(kind: .proRAW, original: "original.dng")
        compare.compareOf = UUID()
        XCTAssertEqual(compare.badge, "PRORAW (COMPARE)")
        XCTAssertEqual(Shot(kind: .proRAW, original: "original.dng").badge, "PRORAW")
        var stack = Shot(kind: .bayerRAW, original: "original.dng")
        stack.stackFrames = 8
        XCTAssertEqual(stack.badge, "RAW ×8")
        XCTAssertEqual(Shot(kind: .bayerRAW, original: "original.dng").badge, "RAW")
        XCTAssertEqual(Shot(kind: .processed, original: "original.heic").badge, "HEIF")
    }

    // MARK: Timing

    func testGapLine() {
        XCTAssertEqual(StackCompareClock.gapLine(first: 10, last: 10.3, comparison: 10.412),
                       "stack compare: ProRAW captured 412 ms after the stack's first frame (112 ms after its last)")
        XCTAssertEqual(StackCompareClock.gapLine(first: 10, last: 10, comparison: 10.2),
                       "stack compare: ProRAW captured 200 ms after the stack's first frame")
        XCTAssertTrue(StackCompareClock.gapLine(first: nil, last: nil, comparison: 3).contains("unknown"))
        XCTAssertTrue(StackCompareClock.gapLine(first: 1, last: 2, comparison: nil).contains("no capture time"))
    }

    func testClockMeasuresFromTheFirstFrame() {
        let clock = StackCompareClock()
        clock.frame(CMTime(seconds: 5, preferredTimescale: 1_000_000))
        clock.frame(CMTime(seconds: 5.25, preferredTimescale: 1_000_000))
        clock.frame(.invalid)
        XCTAssertEqual(clock.comparison(CMTime(seconds: 5.5, preferredTimescale: 1_000_000)),
                       "stack compare: ProRAW captured 500 ms after the stack's first frame (250 ms after its last)")
    }

    // MARK: Format summary & labels

    func testFormatPillSummaryReflectsStackedRAW() {
        var s = CameraSettings()
        XCTAssertEqual(CameraFormat.summary(s), "ProRAW")
        XCTAssertTrue(CameraFormat.isPro(s))
        s.rawMode = .bayer
        XCTAssertEqual(CameraFormat.summary(s), "RAW")
        XCTAssertFalse(CameraFormat.isPro(s))
        s.rawStack = true
        s.rawStackFrames = 8
        XCTAssertEqual(CameraFormat.summary(s), "RAW ×8")
        XCTAssertTrue(CameraFormat.isPro(s))
        s.rawStackFrames = 16
        s.captureLook = "phromagraph"
        XCTAssertEqual(CameraFormat.summary(s), "RAW ×16 · Phromagraph")
        XCTAssertEqual(HighlightProtect.choices.map(CaptureFormatPanel.protectChoiceLabel),
                       ["Auto", "Off", "−1", "−2", "−3"])
    }
}
