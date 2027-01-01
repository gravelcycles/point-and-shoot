import UIKit
import XCTest
@testable import PointAndShoot

/// Verifies durable metadata storage in `<documentsRoot>/Library/`, legacy migration out of
/// private `Application Support/Shots/`, `PersistedSettingsStore` round-tripping, and safe
/// transfer/reinstall restoration using an external persistent library folder.
@MainActor
final class LibraryPersistenceTests: XCTestCase {
    private var tempRoot: URL!
    private var defaultsSuite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defaultsSuite = "library-persist-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)!
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempRoot)
        defaults?.removePersistentDomain(forName: defaultsSuite)
    }

    private func jpeg(_ color: UIColor = .systemTeal) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 240, height: 180), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 180))
        }.jpegData(compressionQuality: 0.85)!
    }

    private func waitUntilDeveloped(_ store: ShotStore, _ id: UUID, timeout: TimeInterval = 15) async {
        let deadline = Date().addingTimeInterval(timeout)
        while store.developing.contains(id) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Durable metadata (`shot.json`, `recipe.json`, `versions.json`, `albums.json`) lives under
    /// `<documentsRoot>/Library/`, while regenerable caches stay under `cacheRoot`.
    func testDurableMetadataLivesInLibraryFolderAndSurvivesAppReinstall() async throws {
        let fm = FileManager.default
        let oldCache = tempRoot.appendingPathComponent("cache-old", isDirectory: true)
        let appDocs = tempRoot.appendingPathComponent("app-docs", isDirectory: true)
        let externalFolder = tempRoot.appendingPathComponent("external-library", isDirectory: true)
        try fm.createDirectory(at: externalFolder, withIntermediateDirectories: true)

        let store = ShotStore(root: oldCache, documentsRoot: appDocs)
        await store.load()

        // Create two shots with distinct grades, a favorite, a version, an album, and a try.
        var gradeA = Look.named("noir")!.recipe
        gradeA.exposure = 35
        let shotA = try await store.add(original: jpeg(.orange), fileExtension: "jpg", kind: .processed,
                                        capturePreview: nil, recipe: gradeA,
                                        captured: Date(timeIntervalSince1970: 1_800_010_000))
        let shotB = try await store.add(original: jpeg(.blue), fileExtension: "jpg", kind: .processed,
                                        capturePreview: nil, recipe: EditRecipe(),
                                        captured: Date(timeIntervalSince1970: 1_800_010_010))
        await waitUntilDeveloped(store, shotA.id)
        await waitUntilDeveloped(store, shotB.id)

        store.setFavorite(true, for: [shotA.id])
        let extraVersion = try XCTUnwrap(store.addVersion(for: shotA.id, recipe: Look.named("punch")!.recipe, name: "Warm Cut"))
        let trip = store.createAlbum(named: "Tokyo", with: [shotA.id, shotB.id])
        let attempt = try XCTUnwrap(store.addTry(to: trip.id, source: .look("phromagraph"), name: "Phroma Try"))
        await store.flushIO()

        // Save durable settings to `appDocs/Library/settings.json`.
        var cam = CameraSettings()
        cam.storeForever = true
        cam.exportFormat = .jpeg
        cam.exportMaxSide = 4096
        cam.captureLook = "noir"
        cam.defaultGrade = gradeA
        var mask = MaskEngineOptions()
        mask.selectBackend = .vision
        mask.depthPreference = .iphone
        let savedBundle = PersistedSettings(
            version: 1,
            updatedAt: Date(timeIntervalSince1970: 1_800_020_000),
            camera: cam,
            maskEngine: mask,
            editorLookSet: "film",
            editorShowHistogram: true,
            editorHiddenExtras: "vignette"
        )
        XCTAssertTrue(PersistedSettingsStore.writeSync(savedBundle, to: appDocs))

        // Verify metadata is in `appDocs/Library/`, NOT mixed into `oldCache`.
        XCTAssertTrue(fm.fileExists(atPath: appDocs.appendingPathComponent("Library/albums.json").path))
        XCTAssertTrue(fm.fileExists(atPath: appDocs.appendingPathComponent("Library/settings.json").path))
        XCTAssertTrue(fm.fileExists(atPath: store.metadataDir(shotA.id).appendingPathComponent("shot.json").path))
        XCTAssertTrue(fm.fileExists(atPath: store.metadataDir(shotA.id).appendingPathComponent("recipe.json").path))
        XCTAssertTrue(fm.fileExists(atPath: store.metadataDir(shotA.id).appendingPathComponent("versions.json").path))
        XCTAssertFalse(fm.fileExists(atPath: store.dir(shotA.id).appendingPathComponent("shot.json").path))
        XCTAssertTrue(fm.fileExists(atPath: store.dir(shotA.id).appendingPathComponent("preview.jpg").path))

        // Move the entire library to `externalFolder` (simulating picking a persistent Files folder).
        let transfer = try LibraryTransfer.transfer(from: appDocs, to: externalFolder, mode: .move(cleanSource: true))
        XCTAssertGreaterThanOrEqual(transfer.copiedFiles, 8)
        XCTAssertTrue(transfer.cleanedSource)

        // Simulate deleting the app completely: wipe `oldCache`, wipe `appDocs`, and wipe `UserDefaults`!
        try fm.removeItem(at: oldCache)
        try fm.removeItem(at: appDocs)
        let freshDefaultsSuite = "fresh-reinstall-\(UUID().uuidString)"
        let freshDefaults = UserDefaults(suiteName: freshDefaultsSuite)!
        defer { freshDefaults.removePersistentDomain(forName: freshDefaultsSuite) }
        let freshCache = tempRoot.appendingPathComponent("cache-reinstalled", isDirectory: true)

        // Reconnect fresh install to `externalFolder`.
        let summary = LibraryFolderSummary.inspect(at: externalFolder)
        XCTAssertEqual(summary.shotCount, 2)
        XCTAssertEqual(summary.rawFileCount, 2)
        XCTAssertTrue(summary.hasAlbums)
        XCTAssertTrue(summary.hasSettings)

        // Restore settings from `externalFolder/Library/settings.json`.
        XCTAssertTrue(PersistedSettingsStore.bootstrap(libraryRoot: externalFolder, defaults: freshDefaults))
        let restoredSettings = PersistedSettingsStore.snapshot(defaults: freshDefaults)
        XCTAssertEqual(restoredSettings.camera.storeForever, true)
        XCTAssertEqual(restoredSettings.camera.exportFormat, .jpeg)
        XCTAssertEqual(restoredSettings.camera.exportMaxSide, 4096)
        XCTAssertEqual(restoredSettings.camera.captureLook, "noir")
        XCTAssertEqual(restoredSettings.camera.defaultGrade?.exposure, 35)
        XCTAssertEqual(restoredSettings.maskEngine.selectBackend, .vision)
        XCTAssertEqual(restoredSettings.maskEngine.depthPreference, .iphone)
        XCTAssertEqual(restoredSettings.editorLookSet, "film")
        XCTAssertEqual(restoredSettings.editorShowHistogram, true)
        XCTAssertEqual(restoredSettings.editorHiddenExtras, "vignette")

        // Load library into a brand-new ShotStore backed by an empty cache folder.
        let restoredStore = ShotStore(root: freshCache, documentsRoot: externalFolder)
        await restoredStore.load()
        await waitUntilDeveloped(restoredStore, shotA.id)
        await waitUntilDeveloped(restoredStore, shotB.id)

        XCTAssertEqual(restoredStore.shots.count, 2)
        XCTAssertEqual(restoredStore.shot(shotA.id)?.favorite, true)
        XCTAssertEqual(restoredStore.shot(shotA.id)?.keep, true)
        XCTAssertEqual(restoredStore.shot(shotB.id)?.favorite, false)
        XCTAssertEqual(restoredStore.recipe(for: shotA.id).look, "noir")
        XCTAssertEqual(restoredStore.recipe(for: shotA.id).exposure, 35)

        let restoredVersions = restoredStore.versions(for: shotA.id)
        XCTAssertTrue(restoredVersions.contains(where: { $0.id == extraVersion.id && $0.name == "Warm Cut" }))
        XCTAssertTrue(restoredVersions.contains(where: { $0.tryID == attempt.id }))

        let restoredTrip = try XCTUnwrap(restoredStore.album(trip.id))
        XCTAssertEqual(restoredTrip.name, "Tokyo")
        XCTAssertEqual(Set(restoredTrip.shotIDs), Set([shotA.id, shotB.id]))
        XCTAssertEqual(restoredTrip.tries.map(\.name), ["Phroma Try"])

        // Previews automatically regenerated into the fresh cache folder from the external RAWs.
        XCTAssertTrue(fm.fileExists(atPath: restoredStore.dir(shotA.id).appendingPathComponent("preview.jpg").path))
        XCTAssertTrue(fm.fileExists(atPath: restoredStore.dir(shotB.id).appendingPathComponent("preview.jpg").path))
    }

    /// Upgrading from an older build where `shot.json`, `recipe.json`, `versions.json`, and
    /// `albums.json` lived in `Application Support/Shots/` migrates them safely into `Library/`.
    func testLegacyApplicationSupportMetadataMigratesToLibraryFolder() async throws {
        let fm = FileManager.default
        let cacheRoot = tempRoot.appendingPathComponent("legacy-cache", isDirectory: true)
        let docsRoot = tempRoot.appendingPathComponent("legacy-docs", isDirectory: true)
        ShotStore.ensureBuckets(in: docsRoot, fm: fm)

        let shotID = UUID()
        let legacyShotDir = cacheRoot.appendingPathComponent(shotID.uuidString, isDirectory: true)
        try fm.createDirectory(at: legacyShotDir, withIntermediateDirectories: true)

        let filename = "PS_20261231_120000.jpg"
        try jpeg(.purple).write(to: docsRoot.appendingPathComponent("Permanent/\(filename)"))
        var legacyShot = Shot(id: shotID, captured: Date(timeIntervalSince1970: 1_800_000_000),
                              kind: .processed, original: filename)
        legacyShot.storedPath = "Permanent/\(filename)"
        legacyShot.keep = true
        legacyShot.favorite = true
        try JSONEncoder().encode(legacyShot).write(to: legacyShotDir.appendingPathComponent("shot.json"))
        var legacyRecipe = EditRecipe()
        legacyRecipe.exposure = -40
        try JSONEncoder().encode(legacyRecipe).write(to: legacyShotDir.appendingPathComponent("recipe.json"))
        let legacyVersions = [EditVersion(name: "Alt", recipe: EditRecipe())]
        try EditVersion.encodeList(legacyVersions).write(to: legacyShotDir.appendingPathComponent("versions.json"))
        try jpeg(.purple).write(to: legacyShotDir.appendingPathComponent("preview.jpg"))

        let legacyAlbum = Album(name: "Legacy Roll", shotIDs: [shotID],
                                tries: [AlbumTry(name: "Noir", source: .look("noir"))])
        try AlbumCodec.encode([Album.favorites(), legacyAlbum])
            .write(to: cacheRoot.appendingPathComponent(ShotStore.albumsFile))

        let store = ShotStore(root: cacheRoot, documentsRoot: docsRoot)
        await store.load()

        XCTAssertEqual(store.shots.map(\.id), [shotID])
        XCTAssertEqual(store.shot(shotID)?.favorite, true)
        XCTAssertEqual(store.recipe(for: shotID).exposure, -40)
        XCTAssertEqual(store.versions(for: shotID).map(\.name), ["Alt"])
        XCTAssertEqual(store.albums.first(where: { $0.id == legacyAlbum.id })?.name, "Legacy Roll")

        // Migrated into `<docsRoot>/Library/`, legacy JSONs cleaned, preview stays in cache.
        XCTAssertTrue(fm.fileExists(atPath: store.metadataDir(shotID).appendingPathComponent("shot.json").path))
        XCTAssertTrue(fm.fileExists(atPath: store.metadataDir(shotID).appendingPathComponent("recipe.json").path))
        XCTAssertTrue(fm.fileExists(atPath: store.metadataDir(shotID).appendingPathComponent("versions.json").path))
        XCTAssertTrue(fm.fileExists(atPath: store.metadataRoot.appendingPathComponent("albums.json").path))
        XCTAssertFalse(fm.fileExists(atPath: legacyShotDir.appendingPathComponent("shot.json").path))
        XCTAssertFalse(fm.fileExists(atPath: cacheRoot.appendingPathComponent("albums.json").path))
        XCTAssertTrue(fm.fileExists(atPath: legacyShotDir.appendingPathComponent("preview.jpg").path))
    }

    /// Merging two libraries preserves existing destination shots & settings while adding new
    /// shots and combining albums/tries cleanly.
    func testMergeTransferCombinesShotsAndAlbumsWithoutOverwriting() async throws {
        let cacheA = tempRoot.appendingPathComponent("merge-cache-a", isDirectory: true)
        let docsA = tempRoot.appendingPathComponent("merge-docs-a", isDirectory: true)
        let cacheB = tempRoot.appendingPathComponent("merge-cache-b", isDirectory: true)
        let docsB = tempRoot.appendingPathComponent("merge-docs-b", isDirectory: true)

        let storeA = ShotStore(root: cacheA, documentsRoot: docsA)
        let storeB = ShotStore(root: cacheB, documentsRoot: docsB)
        await storeA.load()
        await storeB.load()

        let shotA = try await storeA.add(original: jpeg(.red), fileExtension: "jpg", kind: .processed,
                                         capturePreview: nil, recipe: EditRecipe(),
                                         captured: Date(timeIntervalSince1970: 1_800_050_000))
        let shotB = try await storeB.add(original: jpeg(.green), fileExtension: "jpg", kind: .processed,
                                         capturePreview: nil, recipe: EditRecipe(),
                                         captured: Date(timeIntervalSince1970: 1_800_050_010))
        await waitUntilDeveloped(storeA, shotA.id)
        await waitUntilDeveloped(storeB, shotB.id)

        _ = storeA.createAlbum(named: "From Phone", with: [shotA.id])
        _ = storeB.createAlbum(named: "Existing External", with: [shotB.id])
        await storeA.flushIO()
        await storeB.flushIO()

        var settingsA = PersistedSettings()
        settingsA.camera.exportFormat = .jpeg
        var settingsB = PersistedSettings()
        settingsB.camera.exportFormat = .heif
        PersistedSettingsStore.writeSync(settingsA, to: docsA)
        PersistedSettingsStore.writeSync(settingsB, to: docsB)

        _ = try LibraryTransfer.transfer(from: docsA, to: docsB, mode: .merge)

        let merged = ShotStore(root: tempRoot.appendingPathComponent("merge-cache-out"), documentsRoot: docsB)
        await merged.load()
        XCTAssertEqual(Set(merged.shots.map(\.id)), Set([shotA.id, shotB.id]))
        let names = Set(merged.albums.map(\.name))
        XCTAssertTrue(names.contains("From Phone"))
        XCTAssertTrue(names.contains("Existing External"))
        // Destination's existing settings.json stays authoritative during merge.
        XCTAssertEqual(PersistedSettingsStore.read(from: docsB)?.camera.exportFormat, .heif)
    }

    /// `ShotArchive` ZIP export + import keeps `favorite` status, custom albums, and tries
    /// alongside recipes and versions.
    func testShotArchivePreservesFavoriteAlbumsAndTries() async throws {
        let cache = tempRoot.appendingPathComponent("arch-cache", isDirectory: true)
        let docs = tempRoot.appendingPathComponent("arch-docs", isDirectory: true)
        let store = ShotStore(root: cache, documentsRoot: docs)
        await store.load()

        let shot = try await store.add(original: jpeg(.yellow), fileExtension: "jpg", kind: .processed,
                                       capturePreview: nil, recipe: EditRecipe())
        await waitUntilDeveloped(store, shot.id)
        store.setFavorite(true, for: [shot.id])
        let trip = store.createAlbum(named: "Archive Trip", with: [shot.id])
        let favTry = try XCTUnwrap(store.addTry(to: Album.favoritesID, source: .look("noir"), name: "Fav Noir"))
        let tripTry = try XCTUnwrap(store.addTry(to: trip.id, source: .look("punch"), name: "Trip Punch"))
        await store.flushIO()

        let zip = try await ShotArchive.makeZip(store.shots, store: store)
        defer { try? FileManager.default.removeItem(at: zip) }

        let target = ShotStore(root: tempRoot.appendingPathComponent("arch-cache-2"),
                               documentsRoot: tempRoot.appendingPathComponent("arch-docs-2"))
        await target.load()
        let result = try await ShotArchive.importZip(at: zip, store: target)
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(target.shot(shot.id)?.favorite, true)
        XCTAssertTrue(target.album(Album.favoritesID)?.tries.contains(where: { $0.id == favTry.id }) == true)
        let restoredTrip = try XCTUnwrap(target.album(trip.id))
        XCTAssertEqual(restoredTrip.name, "Archive Trip")
        XCTAssertEqual(restoredTrip.shotIDs, [shot.id])
        XCTAssertTrue(restoredTrip.tries.contains(where: { $0.id == tripTry.id }))
        XCTAssertTrue(target.versions(for: shot.id).contains(where: { $0.tryID == tripTry.id }))
    }

    /// After a reinstall, opening an album try before the shot's cache directory exists still
    /// renders and caches the try preview cleanly on disk.
    func testTryPreviewCachesEvenBeforeMainCacheDirExists() async throws {
        let fm = FileManager.default
        let cache = tempRoot.appendingPathComponent("try-cache-1", isDirectory: true)
        let docs = tempRoot.appendingPathComponent("try-docs", isDirectory: true)
        let store = ShotStore(root: cache, documentsRoot: docs)
        await store.load()

        let shot = try await store.add(original: jpeg(.magenta), fileExtension: "jpg", kind: .processed,
                                       capturePreview: nil, recipe: EditRecipe())
        await waitUntilDeveloped(store, shot.id)
        let trip = store.createAlbum(named: "Night", with: [shot.id])
        let attempt = try XCTUnwrap(store.addTry(to: trip.id, source: .look("noir"), name: "Noir"))
        await store.flushIO()

        // Fresh cache root with NO `<shot.id>/` folder yet.
        let freshCache = tempRoot.appendingPathComponent("try-cache-fresh", isDirectory: true)
        let freshStore = ShotStore(root: freshCache, documentsRoot: docs)
        await freshStore.load()
        // Remove the shot's cache dir if develop already created it, to test cold try preview directly.
        try? fm.removeItem(at: freshStore.dir(shot.id))
        let version = try XCTUnwrap(freshStore.tryVersion(attempt, for: shot.id))
        let img = await freshStore.versionPreview(shot: shot, version: version, maxSide: 900)
        XCTAssertNotNil(img)
        let cachedURL = freshStore.versionCacheURL(shotID: shot.id, versionID: version.id,
                                                   revision: version.revision, maxSide: 900)
        XCTAssertTrue(fm.fileExists(atPath: cachedURL.path), "try preview should cache cleanly on disk")
    }

    /// Picking a parent folder (e.g. `On My iPhone`) that already contains a
    /// `Point & Shoot Library` subfolder auto-detects that subfolder so reinstalls reconnect cleanly.
    func testInspectAutoDetectsNestedLibrarySubfolderAndSanitizesNames() async throws {
        let fm = FileManager.default
        let parent = tempRoot.appendingPathComponent("on-my-iphone", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        let emptySummary = LibraryFolderSummary.inspect(at: parent)
        XCTAssertTrue(emptySummary.isEmpty)
        XCTAssertFalse(emptySummary.hasExistingData)
        XCTAssertNil(emptySummary.detectedSubpath)

        let nested = parent.appendingPathComponent(LibraryLocation.suggestedFolderName, isDirectory: true)
        let store = ShotStore(root: tempRoot.appendingPathComponent("nested-cache"), documentsRoot: nested)
        await store.load()
        let shot = try await store.add(original: jpeg(.cyan), fileExtension: "jpg", kind: .processed,
                                       capturePreview: nil, recipe: EditRecipe())
        await waitUntilDeveloped(store, shot.id)
        await store.flushIO()

        let detected = LibraryFolderSummary.inspect(at: parent)
        XCTAssertTrue(detected.hasExistingData)
        XCTAssertEqual(detected.shotCount, 1)
        XCTAssertEqual(detected.detectedSubpath, LibraryLocation.suggestedFolderName)

        XCTAssertEqual(LibraryLocation.sanitizedFolderName("  My/Photos:2027  "), "My-Photos-2027")
        XCTAssertEqual(LibraryLocation.sanitizedFolderName(".."), "")
    }

    /// End-to-end audit of every live write flow against an external library folder:
    /// capture → edit main grade → favorite/keep/trash/restore → versions/album tries/make main
    /// → cold-cache thumbnail fallback → delete forever (cleans RAW + metadata + cache).
    func testAllCaptureEditVersionAlbumAndDeleteFlowsUpdateExternalMetadataAndCaches() async throws {
        let fm = FileManager.default
        let cache = tempRoot.appendingPathComponent("flow-cache", isDirectory: true)
        let external = tempRoot.appendingPathComponent("flow-external", isDirectory: true)
        let store = ShotStore(root: cache, documentsRoot: external)
        await store.load()

        // 1. New capture writes RAW to external bucket, JSONs to Library/Shots/<id>/, caches to cacheDir.
        let shot = try await store.add(original: jpeg(.orange), fileExtension: "jpg", kind: .processed,
                                       capturePreview: nil, recipe: EditRecipe())
        await waitUntilDeveloped(store, shot.id)
        let revAfterAdd = try XCTUnwrap(store.shot(shot.id)?.revision)
        XCTAssertTrue(fm.fileExists(atPath: external.appendingPathComponent(try XCTUnwrap(shot.storedPath)).path))
        XCTAssertTrue(fm.fileExists(atPath: store.metadataDir(shot.id).appendingPathComponent("shot.json").path))
        XCTAssertTrue(fm.fileExists(atPath: store.metadataDir(shot.id).appendingPathComponent("recipe.json").path))
        XCTAssertTrue(fm.fileExists(atPath: store.dir(shot.id).appendingPathComponent("preview.jpg").path))
        XCTAssertTrue(fm.fileExists(atPath: store.dir(shot.id).appendingPathComponent("thumb.jpg").path))

        // 2. Main edit updates Library/Shots/<id>/recipe.json, bumps shot.json revision, re-renders cache.
        var edited = store.recipe(for: shot.id)
        edited.exposure = 42
        XCTAssertTrue(store.setRecipe(edited, for: shot.id))
        await waitUntilDeveloped(store, shot.id)
        let revAfterEdit = try XCTUnwrap(store.shot(shot.id)?.revision)
        XCTAssertGreaterThan(revAfterEdit, revAfterAdd)
        let diskRecipe = try XCTUnwrap(EditRecipe.decodeSaved(try Data(contentsOf: store.metadataDir(shot.id).appendingPathComponent("recipe.json"))))
        XCTAssertEqual(diskRecipe.exposure, 42)
        let diskShot = try JSONDecoder().decode(Shot.self, from: Data(contentsOf: store.metadataDir(shot.id).appendingPathComponent("shot.json")))
        XCTAssertEqual(diskShot.revision, revAfterEdit)

        // 3. Favorite moves RAW Temporary -> Permanent and updates shot.json in Library/.
        store.setFavorite(true, for: [shot.id])
        await store.flushIO()
        let favShot = try XCTUnwrap(store.shot(shot.id))
        XCTAssertTrue(favShot.favorite && favShot.keep)
        XCTAssertTrue(favShot.storedPath?.hasPrefix("Permanent/") == true)
        XCTAssertTrue(fm.fileExists(atPath: external.appendingPathComponent(try XCTUnwrap(favShot.storedPath)).path))

        // 4. Version + Album Try + Make Main update versions.json, albums.json, recipe.json, and prune stale caches.
        let v1 = try XCTUnwrap(store.addVersion(for: shot.id, recipe: Look.named("noir")!.recipe, name: "Cut 1"))
        _ = await store.versionPreview(shot: favShot, version: v1, maxSide: 360)
        let v1Thumb = store.versionCacheURL(shotID: shot.id, versionID: v1.id, revision: v1.revision, maxSide: 360)
        XCTAssertTrue(fm.fileExists(atPath: v1Thumb.path))
        let updatedV1 = try XCTUnwrap(store.updateVersion(v1.id, for: shot.id, recipe: Look.named("punch")!.recipe))
        await store.flushIO()
        XCTAssertFalse(fm.fileExists(atPath: v1Thumb.path), "updating a version must prune its old revision cache")
        XCTAssertEqual(EditVersion.decodeList(try Data(contentsOf: store.metadataDir(shot.id).appendingPathComponent("versions.json"))).first?.revision, updatedV1.revision)

        let album = store.createAlbum(named: "Shoot", with: [shot.id])
        let attempt = try XCTUnwrap(store.addTry(to: album.id, source: .look("phromagraph"), name: "Phroma"))
        await store.flushIO()
        XCTAssertEqual(store.applyTryToMain(attempt, in: album.id), 1)
        await waitUntilDeveloped(store, shot.id)
        XCTAssertEqual(EditRecipe.decodeSaved(try Data(contentsOf: store.metadataDir(shot.id).appendingPathComponent("recipe.json")))?.look, "phromagraph")

        // 5. Cold-cache fallback: even if cacheDir is wiped, store.image still renders a thumbnail from the external original.
        try fm.removeItem(at: store.dir(shot.id))
        let coldStore = ShotStore(root: tempRoot.appendingPathComponent("flow-cache-cold"), documentsRoot: external)
        await coldStore.load()
        let coldShot = try XCTUnwrap(coldStore.shot(shot.id))
        let fallbackThumb = await coldStore.image(coldShot, .thumb)
        XCTAssertNotNil(fallbackThumb, "cold cache should fall back to downsampled original while developing")
        await waitUntilDeveloped(coldStore, shot.id)

        // 6. Delete forever removes external RAW, Library/Shots/<id>/, and private cacheDir.
        let pathBeforeDelete = try XCTUnwrap(coldStore.shot(shot.id)?.storedPath)
        coldStore.deleteForever([shot.id])
        XCTAssertFalse(fm.fileExists(atPath: external.appendingPathComponent(pathBeforeDelete).path))
        XCTAssertFalse(fm.fileExists(atPath: coldStore.metadataDir(shot.id).path))
        XCTAssertFalse(fm.fileExists(atPath: coldStore.dir(shot.id).path))
    }
}
