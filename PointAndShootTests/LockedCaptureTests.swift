import XCTest
@testable import PointAndShoot

final class LockedCaptureTests: XCTestCase {
    func testLockedContextRoundTripAndSizeBudget() throws {
        var s = CameraSettings()
        s.rawMode = .bayer
        s.proRAWAvailable = true
        s.resolution = .max
        s.flash = .auto
        s.selfTimer = .three
        s.captureLook = "noir"
        s.lookSet = LookSet.movie.rawValue
        s.plainLiveView = true
        s.lastLensID = "back-wide-1.0"
        s.showGrid = false
        s.showLevel = false
        s.showHistogram = true
        s.focusPeaking = false
        s.peakingColor = .green
        s.zebras = true
        s.zebraThreshold = 0.9
        s.frameLines = .widescreen
        s.volumeShutter = false
        s.saveLocation = false
        s.haptics = false
        s.shutterSound = true

        let ctx = s.lockedContext(updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let data = try JSONEncoder().encode(ctx)
        // CameraCaptureIntent.AppContext has a system-enforced 4 KB limit.
        XCTAssertLessThan(data.count, 2048, "LockedCaptureContext should stay well under 4 KB (got \(data.count) bytes)")

        let decoded = try JSONDecoder().decode(LockedCaptureContext.self, from: data)
        var target = CameraSettings()
        target.apply(decoded)
        XCTAssertEqual(target.rawMode, .bayer)
        XCTAssertEqual(target.proRAWAvailable, true)
        XCTAssertEqual(target.resolution, .max)
        XCTAssertEqual(target.flash, .auto)
        XCTAssertEqual(target.selfTimer, .three)
        XCTAssertEqual(target.captureLook, "noir")
        XCTAssertEqual(target.lookSet, LookSet.movie.rawValue)
        XCTAssertEqual(target.plainLiveView, true)
        XCTAssertEqual(target.lastLensID, "back-wide-1.0")
        XCTAssertEqual(target.showGrid, false)
        XCTAssertEqual(target.showLevel, false)
        XCTAssertEqual(target.showHistogram, true)
        XCTAssertEqual(target.focusPeaking, false)
        XCTAssertEqual(target.peakingColor, .green)
        XCTAssertEqual(target.zebras, true)
        XCTAssertEqual(target.zebraThreshold, 0.9, accuracy: 0.001)
        XCTAssertEqual(target.frameLines, .widescreen)
        XCTAssertEqual(target.volumeShutter, false)
        XCTAssertEqual(target.saveLocation, false)
        XCTAssertEqual(target.haptics, false)
        XCTAssertEqual(target.shutterSound, true)
    }

    func testLegacyLockedContextDoesNotClobberSettings() throws {
        let legacy = try JSONDecoder().decode(LockedCaptureContext.self, from: Data(#"{"mode":"photo"}"#.utf8))
        var s = CameraSettings()
        s.rawMode = .bayer
        s.captureLook = "phromagraph"
        s.showGrid = false
        s.apply(legacy)
        XCTAssertEqual(s.rawMode, .bayer)
        XCTAssertEqual(s.captureLook, "phromagraph")
        XCTAssertFalse(s.showGrid)
    }

    func testExplicitOriginalLookInContextClearsExistingLook() {
        var source = CameraSettings()
        source.captureLook = nil
        let ctx = source.lockedContext()

        var target = CameraSettings()
        target.captureLook = "noir"
        target.apply(ctx)
        XCTAssertNil(target.captureLook)
    }

    func testRetiredLookInContextMigratesToSuccessor() {
        var ctx = LockedCaptureContext()
        ctx.captureLook = "print"
        ctx.hasCaptureLook = true

        var target = CameraSettings()
        target.apply(ctx)
        XCTAssertEqual(target.captureLook, "phromagraph")
    }

    func testSidecarURLsAreIgnoredByMediaExtensionFilter() {
        let media = URL(fileURLWithPath: "/tmp/1734000000000-abcdef.dng")
        let meta = LockedShotSidecar.metaURL(for: media)
        let preview = LockedShotSidecar.previewURL(for: media)
        let mediaExts: Set<String> = ["heic", "jpg", "jpeg", "dng"]
        XCTAssertFalse(mediaExts.contains(meta.pathExtension.lowercased()))
        XCTAssertFalse(mediaExts.contains(preview.pathExtension.lowercased()))
        XCTAssertEqual(meta.lastPathComponent, "1734000000000-abcdef.meta.json")
        XCTAssertEqual(preview.lastPathComponent, "1734000000000-abcdef.preview")
    }

    @MainActor
    func testImporterKindAndRecipeResolution() {
        var settings = CameraSettings()
        settings.captureLook = "phromagraph"

        // ProRAW shot with Noir look picked on Lock Screen
        let proSidecar = LockedShotSidecar(kindRaw: Shot.Kind.proRAW.rawValue, captureLook: "noir", hasCaptureLook: true)
        XCTAssertEqual(LockedCaptureImporter.resolvedKind(fileExtension: "dng", sidecar: proSidecar), .proRAW)
        XCTAssertEqual(LockedCaptureImporter.resolvedRecipe(sidecar: proSidecar, settings: settings).look, "noir")

        // Bayer RAW shot explicitly set to Original on Lock Screen
        let bayerOrig = LockedShotSidecar(kindRaw: Shot.Kind.bayerRAW.rawValue, captureLook: nil, hasCaptureLook: true)
        XCTAssertEqual(LockedCaptureImporter.resolvedKind(fileExtension: "dng", sidecar: bayerOrig), .bayerRAW)
        XCTAssertNil(LockedCaptureImporter.resolvedRecipe(sidecar: bayerOrig, settings: settings).look)

        // Legacy parked DNG without sidecar falls back to Bayer RAW + app's starting grade
        XCTAssertEqual(LockedCaptureImporter.resolvedKind(fileExtension: "dng", sidecar: nil), .bayerRAW)
        XCTAssertEqual(LockedCaptureImporter.resolvedKind(fileExtension: "heic", sidecar: nil), .processed)
        XCTAssertEqual(LockedCaptureImporter.resolvedRecipe(sidecar: nil, settings: settings).look, "phromagraph")
    }
}
