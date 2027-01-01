import UIKit
import XCTest
@testable import PointAndShoot

/// The app's own library on a throwaway folder: storing, rendering previews, grades,
/// trash/restore/delete, the 30-day retention rules, export rendering, and records written
/// by older versions. The simulator decodes no RAW, so these use processed originals and the
/// RAW-with-camera-preview fallback; the RAW develop itself is covered on device.
@MainActor
final class ShotStoreTests: XCTestCase {
    private var root: URL!
    private var store: ShotStore!
    /// Each test's own defaults (the Store Forever grace is once per install).
    private var defaults: UserDefaults!
    private var defaultsSuite = ""

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("shots-\(UUID().uuidString)")
        store = ShotStore(root: root)
        await store.load()
        defaultsSuite = "shotstore-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        defaults?.removePersistentDomain(forName: defaultsSuite)
    }

    private func jpeg(_ color: UIColor = .orange, size: CGSize = CGSize(width: 600, height: 400)) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.9)!
    }

    private func waitUntilDeveloped(_ id: UUID, timeout: TimeInterval = 20) async {
        let deadline = Date().addingTimeInterval(timeout)
        while store.developing.contains(id) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @discardableResult
    private func addShot(captured: Date = Date(), recipe: EditRecipe = EditRecipe(),
                         kind: Shot.Kind = .processed) async throws -> Shot {
        // RAW kinds get JPEG bytes too: the simulator can't decode RAW, and what's tested
        // here is the grade, which settles before (and regardless of) the render.
        let shot = try await store.add(original: jpeg(), fileExtension: kind == .processed ? "jpg" : "dng", kind: kind,
                                       capturePreview: nil, recipe: recipe, captured: captured)
        await waitUntilDeveloped(shot.id)
        return shot
    }

    // MARK: Storing

    func testAddWritesFilesAndRendersPreviews() async throws {
        let shot = try await addShot()
        let dir = store.dir(shot.id)
        let metaDir = store.metadataDir(shot.id)
        for file in ["shot.json", "recipe.json"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: metaDir.appendingPathComponent(file).path), "missing durable \(file)")
        }
        for file in ["preview.jpg", "thumb.jpg"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(file).path), "missing cache \(file)")
        }
        let storedPath = try XCTUnwrap(store.shot(shot.id)?.storedPath)
        XCTAssertTrue(storedPath.hasPrefix("Temporary/PS_"), "expected Temporary/PS_*, got \(storedPath)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.documentsRoot.appendingPathComponent(storedPath).path),
                      "missing visible original at \(storedPath)")
        XCTAssertEqual(store.shots.map(\.id), [shot.id])
        XCTAssertFalse(store.developing.contains(shot.id))
        XCTAssertEqual(store.shot(shot.id)?.pixelWidth, 600)
        let thumb = try XCTUnwrap(UIImage(contentsOfFile: dir.appendingPathComponent("thumb.jpg").path))
        XCTAssertLessThanOrEqual(max(thumb.size.width, thumb.size.height) * thumb.scale, ShotRenderer.thumbSide + 1)
        let image = await store.image(try XCTUnwrap(store.shot(shot.id)), .preview)
        XCTAssertNotNil(image)
    }

    func testVisibleBucketsAndMovesMirrorChromagraphLayout() async throws {
        let fm = FileManager.default
        for bucket in Shot.StorageBucket.allCases {
            var isDir: ObjCBool = false
            XCTAssertTrue(fm.fileExists(atPath: store.bucketDir(bucket).path, isDirectory: &isDir) && isDir.boolValue,
                          "missing bucket folder \(bucket.rawValue)")
        }

        let shot = try await addShot(kind: .bayerRAW)
        let filename = try XCTUnwrap(store.shot(shot.id)?.original)
        XCTAssertTrue(filename.hasPrefix("PS_") && filename.hasSuffix(".dng"))
        XCTAssertTrue(fm.fileExists(atPath: store.bucketDir(.temporary).appendingPathComponent(filename).path))
        XCTAssertFalse(fm.fileExists(atPath: store.dir(shot.id).appendingPathComponent(filename).path),
                       "original lives in Files folder, not sidecar folder")

        // Keep = mv Temporary → Permanent
        store.setKeep(true, for: [shot.id])
        XCTAssertEqual(store.shot(shot.id)?.storedPath, "Permanent/\(filename)")
        XCTAssertTrue(fm.fileExists(atPath: store.bucketDir(.permanent).appendingPathComponent(filename).path))
        XCTAssertFalse(fm.fileExists(atPath: store.bucketDir(.temporary).appendingPathComponent(filename).path))

        // Unkeep = mv Permanent → Temporary
        store.setKeep(false, for: [shot.id])
        XCTAssertEqual(store.shot(shot.id)?.storedPath, "Temporary/\(filename)")
        XCTAssertTrue(fm.fileExists(atPath: store.bucketDir(.temporary).appendingPathComponent(filename).path))
        XCTAssertFalse(fm.fileExists(atPath: store.bucketDir(.permanent).appendingPathComponent(filename).path))

        // Trash = mv Temporary → Recently Deleted
        store.moveToTrash([shot.id])
        XCTAssertEqual(store.shot(shot.id)?.storedPath, "Recently Deleted/\(filename)")
        XCTAssertTrue(fm.fileExists(atPath: store.bucketDir(.recentlyDeleted).appendingPathComponent(filename).path))
        XCTAssertFalse(fm.fileExists(atPath: store.bucketDir(.temporary).appendingPathComponent(filename).path))

        // Restore = mv Recently Deleted → Temporary
        store.restore([shot.id])
        XCTAssertEqual(store.shot(shot.id)?.storedPath, "Temporary/\(filename)")
        XCTAssertTrue(fm.fileExists(atPath: store.bucketDir(.temporary).appendingPathComponent(filename).path))
        XCTAssertFalse(fm.fileExists(atPath: store.bucketDir(.recentlyDeleted).appendingPathComponent(filename).path))

        // Delete forever removes both visible RAW and sidecar dir
        store.moveToTrash([shot.id])
        store.emptyTrash()
        XCTAssertFalse(fm.fileExists(atPath: store.bucketDir(.recentlyDeleted).appendingPathComponent(filename).path))
        XCTAssertFalse(fm.fileExists(atPath: store.dir(shot.id).path))
    }

    func testKeepsNewPhotosAndSameSecondBurstNaming() async throws {
        let fm = FileManager.default
        let ts = Date(timeIntervalSince1970: 1_800_000_000)
        store.keepsNewPhotos = true
        let a = try await addShot(captured: ts, kind: .proRAW)
        let b = try await addShot(captured: ts, kind: .proRAW)
        XCTAssertNotEqual(a.original, b.original, "same-second captures must not collide")
        XCTAssertTrue(a.storedPath?.hasPrefix("Permanent/") == true)
        XCTAssertTrue(b.storedPath?.hasPrefix("Permanent/") == true)
        XCTAssertTrue(fm.fileExists(atPath: store.bucketDir(.permanent).appendingPathComponent(a.original).path))
        XCTAssertTrue(fm.fileExists(atPath: store.bucketDir(.permanent).appendingPathComponent(b.original).path))
    }

    func testLegacyShotMigratesAndManualFilesMoveReconcilesOnLoad() async throws {
        let fm = FileManager.default
        // 1. Simulate a legacy shot stored inside Application Support/Shots/<id>/original.dng
        let legacyID = UUID()
        let legacyDir = store.dir(legacyID)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try Data("legacy-raw".utf8).write(to: legacyDir.appendingPathComponent("original.dng"))
        try jpeg().write(to: legacyDir.appendingPathComponent("preview.jpg"))
        try JSONEncoder().encode(EditRecipe()).write(to: legacyDir.appendingPathComponent("recipe.json"))
        let legacyShot = Shot(id: legacyID, captured: Date(timeIntervalSince1970: 1_800_000_123),
                              kind: .bayerRAW, original: "original.dng")
        try JSONEncoder().encode(legacyShot).write(to: legacyDir.appendingPathComponent("shot.json"))

        let reloaded = ShotStore(root: root)
        await reloaded.load()
        let migrated = try XCTUnwrap(reloaded.shot(legacyID))
        let migratedPath = try XCTUnwrap(migrated.storedPath)
        XCTAssertTrue(migratedPath.hasPrefix("Temporary/PS_"))
        XCTAssertTrue(fm.fileExists(atPath: reloaded.documentsRoot.appendingPathComponent(migratedPath).path))
        XCTAssertFalse(fm.fileExists(atPath: legacyDir.appendingPathComponent("original.dng").path))

        // 2. Simulate the user dragging the file from Temporary/ to Permanent/ in the iOS Files app
        let src = reloaded.documentsRoot.appendingPathComponent(migratedPath)
        let dst = reloaded.bucketDir(.permanent).appendingPathComponent(migrated.original)
        try fm.moveItem(at: src, to: dst)

        let afterManualMove = ShotStore(root: root)
        await afterManualMove.load()
        let reconciled = try XCTUnwrap(afterManualMove.shot(legacyID))
        XCTAssertTrue(reconciled.keep, "dragging to Permanent/ in Files marks the shot Keep")
        XCTAssertNil(reconciled.trashedAt)
        XCTAssertEqual(reconciled.storedPath, "Permanent/\(migrated.original)")
    }

    func testConcurrentSameSecondAddsNeverOverwriteEachOther() async throws {
        let ts = Date(timeIntervalSince1970: 1_800_000_555)
        let count = 8
        let payloads = (0..<count).map { Data("unique-raw-\($0)-\(UUID().uuidString)".utf8) }
        var added: [Shot] = []
        try await withThrowingTaskGroup(of: (Int, Shot).self) { group in
            for i in 0..<count {
                let data = payloads[i]
                group.addTask { [store] in
                    let shot = try await store!.add(original: data, fileExtension: "dng", kind: .bayerRAW,
                                                    capturePreview: nil, recipe: EditRecipe(), captured: ts)
                    return (i, shot)
                }
            }
            var byIndex: [Int: Shot] = [:]
            for try await (i, shot) in group { byIndex[i] = shot }
            added = (0..<count).compactMap { byIndex[$0] }
        }
        XCTAssertEqual(added.count, count)
        let names = Set(added.map(\.original))
        XCTAssertEqual(names.count, count, "all concurrent same-second captures must get distinct filenames")
        for i in 0..<count {
            let url = store.originalURL(for: added[i])
            let disk = try Data(contentsOf: url)
            XCTAssertEqual(disk, payloads[i], "payload \(i) must not be overwritten by another capture")
        }
        for s in added { await waitUntilDeveloped(s.id) }
    }

    func testAsyncTrashCollisionAndDeleteNeverTouchesUnrelatedFile() async throws {
        let fm = FileManager.default
        let shot = try await addShot(kind: .bayerRAW)
        let origName = shot.original
        let decoyBytes = Data("precious-unrelated-user-file".utf8)
        let decoyURL = store.bucketDir(.recentlyDeleted).appendingPathComponent(origName)
        try decoyBytes.write(to: decoyURL)

        store.moveToTrashAsync([shot.id])
        await store.flushIO()
        // Allow main-actor sync Task to land.
        await Task.yield()
        try? await Task.sleep(nanoseconds: 30_000_000)

        let trashed = try XCTUnwrap(store.shot(shot.id))
        let trashedPath = try XCTUnwrap(trashed.storedPath)
        XCTAssertTrue(trashedPath.hasPrefix("Recently Deleted/"))
        XCTAssertNotEqual(trashed.original, origName, "collision must rename moved file, not overwrite decoy")
        XCTAssertEqual(try Data(contentsOf: decoyURL), decoyBytes, "decoy file must remain untouched")

        // Delete forever must remove ONLY the shot's renamed file, leaving the decoy intact.
        store.deleteForeverAsync([shot.id])
        await store.flushIO()
        XCTAssertFalse(fm.fileExists(atPath: store.documentsRoot.appendingPathComponent(trashedPath).path))
        XCTAssertEqual(try Data(contentsOf: decoyURL), decoyBytes, "deleteForever must never delete unrelated file")
    }

    /// Emptying the Trash deletes only the file at the shot's own path. A same-named RAW the
    /// person dragged out of Recently Deleted (into Permanent) in Files before the app noticed
    /// is the one they chose to keep: it used to be found by name in any folder and deleted.
    func testPurgeNeverDeletesARAWRescuedInFiles() async throws {
        let fm = FileManager.default
        let shot = try await addShot(kind: .bayerRAW)
        store.moveToTrash([shot.id])
        let trashed = try XCTUnwrap(store.shot(shot.id))
        let inTrash = store.documentsRoot.appendingPathComponent(try XCTUnwrap(trashed.storedPath))
        XCTAssertTrue(fm.fileExists(atPath: inTrash.path))
        let rescued = store.bucketDir(.permanent).appendingPathComponent(inTrash.lastPathComponent)
        try fm.moveItem(at: inTrash, to: rescued)

        store.emptyTrash()
        XCTAssertNil(store.shot(shot.id))
        XCTAssertTrue(fm.fileExists(atPath: rescued.path), "the rescued RAW must survive Empty Trash")
    }

    func testForegroundReconcileProtectsManualFilesMoveBeforeRetention() async throws {
        let fm = FileManager.default
        let now = Date()
        let shot = try await addShot(captured: now, kind: .bayerRAW)
        let src = store.originalURL(for: shot)
        let dst = store.bucketDir(.permanent).appendingPathComponent(shot.original)
        // User switches to Files app 31 days later and drags RAW from Temporary/ → Permanent/.
        try fm.moveItem(at: src, to: dst)

        let later = now.addingTimeInterval(31 * 86_400)
        await store.reconcileFilesAppChanges(now: later)
        store.applyRetention(storeNewForever: false, now: later, defaults: defaults)

        let kept = try XCTUnwrap(store.shot(shot.id))
        XCTAssertTrue(kept.keep)
        XCTAssertNil(kept.trashedAt)
        XCTAssertEqual(kept.storedPath, "Permanent/\(shot.original)")
        XCTAssertTrue(fm.fileExists(atPath: dst.path), "must remain in Permanent/ after retention sweep")
    }

    func testRestoringExpiredShotInFilesAppGetsFresh30Days() async throws {
        let fm = FileManager.default
        let now = Date()
        let shot = try await addShot(captured: now, kind: .bayerRAW)
        let later = now.addingTimeInterval(31 * 86_400)
        store.applyRetention(storeNewForever: false, now: later, defaults: defaults)
        XCTAssertEqual(store.trash.map(\.id), [shot.id])

        // User drags the expired shot back from Recently Deleted/ → Temporary/ in the Files app.
        let src = store.bucketDir(.recentlyDeleted).appendingPathComponent(shot.original)
        let dst = store.bucketDir(.temporary).appendingPathComponent(shot.original)
        try fm.moveItem(at: src, to: dst)

        await store.reconcileFilesAppChanges(now: later)
        store.applyRetention(storeNewForever: false, now: later, defaults: defaults)

        let restored = try XCTUnwrap(store.shot(shot.id))
        XCTAssertNil(restored.trashedAt, "must not be immediately re-trashed after dragging back to Temporary/")
        XCTAssertNotNil(restored.restoredAt, "must get a fresh 30-day window")
        XCTAssertTrue(fm.fileExists(atPath: dst.path))
    }

    func testAddWithExplicitKeepWritesDirectlyToPermanent() async throws {
        store.keepsNewPhotos = false
        let kept = try await store.add(original: jpeg(), fileExtension: "jpg", kind: .processed,
                                       capturePreview: nil, recipe: EditRecipe(), keep: true)
        await waitUntilDeveloped(kept.id)
        XCTAssertTrue(kept.keep)
        XCTAssertTrue(kept.storedPath?.hasPrefix("Permanent/") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.bucketDir(.permanent).appendingPathComponent(kept.original).path))
    }

    func testNewestFirstAndReloadFromDisk() async throws {
        let older = try await addShot(captured: Date().addingTimeInterval(-60))
        let newer = try await addShot()
        XCTAssertEqual(store.shots.map(\.id), [newer.id, older.id])
        let reopened = ShotStore(root: root)
        await reopened.load()
        XCTAssertEqual(reopened.shots.map(\.id), [newer.id, older.id])
    }

    func testRAWShotFallsBackToTheCameraPreviewWhereItCantDecode() async throws {
        // A "DNG" the simulator can't develop, plus the camera's quick preview.
        let shot = try await store.add(original: Data("not a real dng".utf8), fileExtension: "dng", kind: .bayerRAW,
                                       capturePreview: jpeg(.blue), recipe: EditRecipe())
        await waitUntilDeveloped(shot.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.dir(shot.id).appendingPathComponent("preview.jpg").path),
                      "a RAW shot must still get a preview (from the camera's)")
    }

    // MARK: Grades

    func testGradeRoundTripsAndBumpsTheRevision() async throws {
        let shot = try await addShot()
        let revision = try XCTUnwrap(store.shot(shot.id)).revision
        var r = store.recipe(for: shot.id)
        r.exposure = 33
        r.look = "punch"
        store.setRecipe(r, for: shot.id)
        await waitUntilDeveloped(shot.id)
        XCTAssertGreaterThan(try XCTUnwrap(store.shot(shot.id)).revision, revision)
        let reopened = ShotStore(root: root)
        await reopened.load()
        XCTAssertEqual(reopened.recipe(for: shot.id).exposure, 33)
        XCTAssertEqual(reopened.recipe(for: shot.id).look, "punch")
    }

    func testEveryLookRendersAPreview() async throws {
        for look in Look.all {
            let shot = try await addShot(recipe: look.recipe)
            let preview = store.dir(shot.id).appendingPathComponent("preview.jpg")
            XCTAssertTrue(FileManager.default.fileExists(atPath: preview.path), "\(look.id) rendered no preview")
        }
    }

    // MARK: Trash

    func testTrashRestoreAndDeleteForever() async throws {
        let a = try await addShot(captured: Date().addingTimeInterval(-10))
        let b = try await addShot()
        store.moveToTrash([a.id])
        XCTAssertEqual(store.shots.map(\.id), [b.id])
        XCTAssertEqual(store.trash.map(\.id), [a.id])
        XCTAssertNotNil(store.trash.first?.trashedAt)

        store.restore([a.id])
        XCTAssertEqual(store.shots.map(\.id), [b.id, a.id], "restored in capture order")
        XCTAssertTrue(store.trash.isEmpty)
        XCTAssertNil(store.shot(a.id)?.trashedAt)

        store.moveToTrash([a.id, b.id])
        store.emptyTrash()
        XCTAssertTrue(store.shots.isEmpty && store.trash.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.dir(a.id).path), "files must be removed")
    }

    func testTrashSurvivesARelaunch() async throws {
        let a = try await addShot()
        store.moveToTrash([a.id])
        let reopened = ShotStore(root: root)
        await reopened.load()
        XCTAssertTrue(reopened.shots.isEmpty)
        XCTAssertEqual(reopened.trash.map(\.id), [a.id])
    }

    func testKeepSurvivesARelaunch() async throws {
        let a = try await addShot()
        store.setKeep(true, for: [a.id])
        let reopened = ShotStore(root: root)
        await reopened.load()
        XCTAssertEqual(reopened.shot(a.id)?.keep, true)
    }

    // MARK: Retention (the 30-day rule)

    private func shot(daysOld: Double, keep: Bool = false, trashedDaysAgo: Double? = nil, now: Date) -> Shot {
        var s = Shot(captured: now.addingTimeInterval(-daysOld * 86_400), kind: .bayerRAW, original: "original.dng")
        s.keep = keep
        s.trashedAt = trashedDaysAgo.map { now.addingTimeInterval(-$0 * 86_400) }
        return s
    }

    func testRetentionRules() {
        let now = Date()
        let fresh = shot(daysOld: 29, now: now)
        let old = shot(daysOld: 31, now: now)
        let kept = shot(daysOld: 90, keep: true, now: now)
        XCTAssertEqual(ShotRetention.dueForTrash([fresh, old, kept], now: now), [old.id])

        let recentlyTrashed = shot(daysOld: 40, trashedDaysAgo: 5, now: now)
        let longTrashed = shot(daysOld: 80, trashedDaysAgo: 31, now: now)
        XCTAssertEqual(ShotRetention.dueForPurge([recentlyTrashed, longTrashed], now: now), [longTrashed.id])

        XCTAssertEqual(ShotRetention.daysLeft(fresh, now: now), 1)
        var imported = shot(daysOld: 365, now: now)
        imported.added = now.addingTimeInterval(-2 * 86_400)
        XCTAssertEqual(ShotRetention.dueForTrash([imported], now: now), [],
                       "the 30 days start when it entered the library")
        XCTAssertEqual(ShotRetention.daysLeft(imported, now: now), 28)
        XCTAssertNil(ShotRetention.daysLeft(kept, now: now))
    }

    func testApplyRetentionMovesOldShotsAndPurgesOldTrash() async throws {
        let now = Date()
        // An older RAW (an import, a restored backup): its 30 days start when it was added.
        let old = try await addShot(captured: now.addingTimeInterval(-90 * 86_400))
        let kept = try await addShot(captured: now.addingTimeInterval(-90 * 86_400))
        store.setKeep(true, for: [kept.id])

        store.applyRetention(storeNewForever: false, now: now, defaults: defaults)
        XCTAssertEqual(Set(store.shots.map(\.id)), [old.id, kept.id], "an import of an older RAW isn't trashed on arrival")

        store.applyRetention(storeNewForever: false, now: now.addingTimeInterval(31 * 86_400), defaults: defaults)
        XCTAssertEqual(store.shots.map(\.id), [kept.id])
        XCTAssertEqual(store.trash.map(\.id), [old.id])

        // 30 more days in the Trash: gone for good.
        store.applyRetention(storeNewForever: false, now: now.addingTimeInterval(62 * 86_400), defaults: defaults)
        XCTAssertNil(store.shot(old.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.dir(old.id).path))
        XCTAssertEqual(store.shots.map(\.id), [kept.id])
    }

    func testRestoringAShotPastIts30DaysStartsAFresh30() async throws {
        let shot = try await addShot()
        let later = Date().addingTimeInterval(31 * 86_400)
        store.applyRetention(storeNewForever: false, now: later, defaults: defaults)
        XCTAssertEqual(store.trash.map(\.id), [shot.id])
        store.restore([shot.id], now: later)
        store.applyRetention(storeNewForever: false, now: later.addingTimeInterval(10 * 86_400), defaults: defaults)
        XCTAssertNotNil(store.shots.first { $0.id == shot.id }, "put back past its 30 days, it gets a fresh 30")
    }

    func testUndoKeepsTheDaysAShotHad() async throws {
        let shot = try await addShot()
        store.moveToTrash([shot.id])
        store.restore([shot.id])
        XCTAssertNil(store.shot(shot.id)?.restoredAt, "an Undo doesn't reset its 30 days")
        store.applyRetention(storeNewForever: false, now: Date().addingTimeInterval(31 * 86_400), defaults: defaults)
        XCTAssertTrue(store.shots.isEmpty)
    }

    /// Store New Photos Forever tags each new photo Keep; photos taken before it was on keep
    /// their countdown (and their "N days left") and still go to the Trash when due. Turning
    /// it off leaves the kept ones kept.
    func testStoreNewPhotosForeverKeepsOnlyNewPhotos() async throws {
        let now = Date()
        let before = try await addShot()
        store.applyRetention(storeNewForever: true, now: now, defaults: defaults)
        XCTAssertTrue(store.keepsNewPhotos)
        let after = try await addShot()
        XCTAssertEqual(store.shot(after.id)?.keep, true, "a new photo is kept")
        XCTAssertEqual(store.shot(before.id)?.keep, false, "a photo from before isn't")
        XCTAssertNotNil(ShotRetention.daysLeft(store.shot(before.id)!, now: now), "and still shows its countdown")
        XCTAssertNil(ShotRetention.daysLeft(store.shot(after.id)!, now: now))

        store.applyRetention(storeNewForever: true, now: now.addingTimeInterval(31 * 86_400), defaults: defaults)
        XCTAssertEqual(store.shots.map(\.id), [after.id], "the earlier photo still goes when due")
        XCTAssertEqual(store.trash.map(\.id), [before.id])

        // Off: nothing already taken changes, and new photos count down again.
        store.applyRetention(storeNewForever: false, now: now.addingTimeInterval(400 * 86_400), defaults: defaults)
        XCTAssertEqual(store.shot(after.id)?.keep, true)
        XCTAssertNotNil(store.shots.first { $0.id == after.id })
        let later = try await addShot()
        XCTAssertEqual(store.shot(later.id)?.keep, false)
    }

    /// Kept photos (by hand, or "Keep All Existing Photos") survive any number of sweeps,
    /// with the setting on or off; un-keeping one gives its countdown back.
    func testKeptPhotosAreNeverTrashed() async throws {
        let now = Date()
        let a = try await addShot(), b = try await addShot()
        store.setKeep(true, for: store.shots.filter { !$0.keep }.map(\.id))
        for on in [false, true] {
            store.applyRetention(storeNewForever: on, now: now.addingTimeInterval(400 * 86_400), defaults: defaults)
        }
        XCTAssertEqual(Set(store.shots.map(\.id)), [a.id, b.id])
        store.setKeep(false, for: [a.id])
        XCTAssertNotNil(ShotRetention.daysLeft(store.shot(a.id)!, now: now))
        store.applyRetention(storeNewForever: false, now: now.addingTimeInterval(31 * 86_400), defaults: defaults)
        XCTAssertEqual(store.trash.map(\.id), [a.id])
        XCTAssertEqual(store.shots.map(\.id), [b.id])
    }

    /// The update: Store Forever used to pause the sweep for every photo, so photos taken
    /// while it was on were never tagged Keep. With it on, the first sweep gives unkept
    /// photos already past 30 days a fresh 30 instead of trashing them; once only, and
    /// nothing at all with it off.
    func testStoreForeverGraceOnTheUpdate() async throws {
        let now = Date()
        let old = try await addShot(captured: now)
        let kept = try await addShot(captured: now)
        store.setKeep(true, for: [kept.id])
        let at = now.addingTimeInterval(40 * 86_400)
        XCTAssertEqual(ShotRetention.dueForTrash(store.shots, now: at), [old.id])

        store.applyRetention(storeNewForever: true, now: at, defaults: defaults)
        XCTAssertEqual(Set(store.shots.map(\.id)), [old.id, kept.id], "nothing trashed on the update")
        XCTAssertEqual(store.shot(old.id)?.restoredAt, at)
        XCTAssertNil(store.shot(kept.id)?.restoredAt)
        XCTAssertEqual(ShotRetention.daysLeft(store.shot(old.id)!, now: at), 30, "a fresh 30, shown")
        XCTAssertTrue(defaults.bool(forKey: ShotStore.storeForeverGraceKey))

        // Once: 31 days later it goes like any unkept photo.
        store.applyRetention(storeNewForever: true, now: at.addingTimeInterval(31 * 86_400), defaults: defaults)
        XCTAssertEqual(store.shots.map(\.id), [kept.id])
        XCTAssertEqual(store.trash.map(\.id), [old.id])
    }

    func testNoGraceWithStoreForeverOff() async throws {
        let shot = try await addShot()
        let at = Date().addingTimeInterval(40 * 86_400)
        store.applyRetention(storeNewForever: false, now: at, defaults: defaults)
        XCTAssertEqual(store.trash.map(\.id), [shot.id])
        XCTAssertTrue(defaults.bool(forKey: ShotStore.storeForeverGraceKey), "spent: turning it on later gives none")
    }

    func testAGradeSavedWhileDevelopingIsNotOverwritten() async throws {
        // Saved right after the capture, before its first develop (settle) has finished.
        let shot = try await store.add(original: jpeg(), fileExtension: "jpg", kind: .processed,
                                       capturePreview: nil, recipe: EditRecipe())
        var edited = store.recipe(for: shot.id)
        edited.exposure = 42
        store.setRecipe(edited, for: shot.id)
        await waitUntilDeveloped(shot.id)
        // Two develops overlapped (the capture's and the edit's): the first one used to return
        // without counting down, and the photo stayed on "Developing…" for good.
        XCTAssertFalse(store.developing.contains(shot.id), "both develops finished")
        XCTAssertEqual(store.recipe(for: shot.id).exposure, 42)
        let reopened = ShotStore(root: root)
        await reopened.load()
        XCTAssertEqual(reopened.recipe(for: shot.id).exposure, 42, "the edit must be what's on disk")
    }

    private var filmGrade: EditRecipe { Look.all.first { $0.recipe.film != nil }!.recipe }
    /// The natural develop for a test shot (no exposure metadata: EV 10).
    private func natural(_ kind: Shot.Kind) -> Double {
        (EditRecipe.filmRAWExposure(bayer: kind == .bayerRAW, ev100: nil) * 100).rounded() / 100
    }

    /// A film grade saved onto a shot develops at the fixed exposure for that shot's RAW.
    func testAFilmGradeDevelopsAtTheFixedExposureForItsRAWType() async throws {
        XCTAssertNil(filmGrade.rawFilmExposure, "picking a film look leaves it to the photo's RAW")
        let pro = try await addShot(kind: .proRAW), bayer = try await addShot(kind: .bayerRAW)
        store.setRecipe(filmGrade, for: pro.id)
        store.setRecipe(filmGrade, for: bayer.id)
        await waitUntilDeveloped(pro.id)
        await waitUntilDeveloped(bayer.id)
        let reopened = ShotStore(root: root)
        await reopened.load()
        XCTAssertEqual(reopened.recipe(for: pro.id).rawFilmExposure, natural(.proRAW))
        XCTAssertEqual(reopened.recipe(for: bayer.id).rawFilmExposure, natural(.bayerRAW))
    }

    func testAFreshFilmShotIsPinnedToTheFixedExposureForItsRAWType() async throws {
        let pro = try await addShot(recipe: filmGrade, kind: .proRAW)
        let bayer = try await addShot(recipe: filmGrade, kind: .bayerRAW)
        XCTAssertEqual(store.recipe(for: pro.id).rawFilmExposure, natural(.proRAW), "natural, for its scene")
        XCTAssertEqual(store.recipe(for: bayer.id).rawFilmExposure, natural(.bayerRAW), "Bayer: as bright as ProRAW")
    }

    /// Shots still on an earlier build's automatic value (#42's +1.86, #52's Bayer +0.54):
    /// loading the library moves them to the natural one, and nothing else.
    func testLoadingMovesShotsOffEarlierAutomaticExposures() async throws {
        var old = filmGrade
        old.rawFilmExposure = 1.86                       // #42's fixed default
        var matched = filmGrade
        matched.rawFilmExposure = 2.31                   // a viewfinder match: kept
        let bayer = try await addShot(recipe: old, kind: .bayerRAW)
        let pro = try await addShot(recipe: old, kind: .proRAW)
        let kept = try await addShot(recipe: matched, kind: .bayerRAW)
        // What the earlier build left on disk: +1.86 on the Bayer shot.
        try JSONEncoder().encode(old).write(to: store.metadataDir(bayer.id).appendingPathComponent("recipe.json"))
        try JSONEncoder().encode(old).write(to: store.metadataDir(pro.id).appendingPathComponent("recipe.json"))
        let reopened = ShotStore(root: root)
        await reopened.load()
        XCTAssertEqual(reopened.recipe(for: bayer.id).rawFilmExposure, natural(.bayerRAW))
        XCTAssertEqual(reopened.recipe(for: pro.id).rawFilmExposure, natural(.proRAW))
        XCTAssertEqual(reopened.recipe(for: kept.id).rawFilmExposure, 2.31)
        let again = ShotStore(root: root)
        await again.load()
        XCTAssertEqual(again.recipe(for: bayer.id).rawFilmExposure, natural(.bayerRAW), "saved, once")
    }

    /// Older film edits move to the current engine at launch, with a backup of the grade
    /// as it was; Restore puts every backup back and turns migration off so it isn't redone.
    func testFilmMigrationIsRecoverable() async throws {
        UserDefaults.standard.removeObject(forKey: FilmMigration.enabledKey)
        defer { UserDefaults.standard.removeObject(forKey: FilmMigration.enabledKey) }
        var old = filmGrade
        old.film?.engine = 4
        old.shadows = 40
        old.contrast = 30
        let shot = try await addShot(recipe: filmGrade, kind: .proRAW)
        // What an earlier build left on disk.
        let onDisk = store.metadataDir(shot.id).appendingPathComponent("recipe.json")
        try JSONEncoder().encode(old).write(to: onDisk)
        let reopened = ShotStore(root: root)
        await reopened.load()
        XCTAssertEqual(reopened.recipe(for: shot.id).film?.engine, FilmRecipe.currentEngine)
        XCTAssertEqual(reopened.recipe(for: shot.id).contrast, 15, accuracy: 0.01)
        XCTAssertEqual(reopened.preMigrationBackupCount(), 1)
        let backup = store.metadataDir(shot.id).appendingPathComponent(FilmMigration.backupName)
        XCTAssertEqual(EditRecipe.decodeSaved(try Data(contentsOf: backup))?.film?.engine, 4)

        XCTAssertEqual(reopened.restorePreMigrationGrades(), 1)
        XCTAssertFalse(FilmMigration.isEnabled)
        XCTAssertEqual(reopened.recipe(for: shot.id).film?.engine, 4)
        XCTAssertEqual(reopened.recipe(for: shot.id).shadows, 40)
        XCTAssertEqual(reopened.preMigrationBackupCount(), 0)
        let again = ShotStore(root: root)
        await again.load()
        XCTAssertEqual(again.recipe(for: shot.id).film?.engine, 4, "restored edits aren't migrated again")
    }

    /// Press-and-hold compare shows the photo with nothing done to it: no look, no sliders,
    /// no crop (it used to show the camera's processed preview, uncropped but not "original").
    func testHoldShowsTheUntouchedOriginal() async throws {
        let shot = try await addShot(recipe: filmGrade)
        let session = EditSession(shot: shot, store: store)
        await session.load(maxPixels: 512)
        var graded = session.recipe
        graded.crop = CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
        graded.exposure = 80
        session.recipe = graded
        let held = try XCTUnwrap(session.untouchedPreview())
        let edited = try XCTUnwrap(session.editedPreview())
        XCTAssertGreaterThan(held.extent.width, edited.extent.width * 1.5, "the original isn't cropped")
        session.recipe = EditRecipe()
        let plain = try XCTUnwrap(session.editedPreview())
        XCTAssertEqual(held.extent, plain.extent)
        func pixel(_ image: CIImage) -> [Float] {
            var px = [Float](repeating: 0, count: 4)
            let p = CGRect(x: image.extent.midX, y: image.extent.midY, width: 1, height: 1)
            EditPipeline.context.render(image, toBitmap: &px, rowBytes: 16, bounds: p, format: .RGBAf, colorSpace: nil)
            return px
        }
        let a = pixel(held), b = pixel(plain)
        for i in 0..<3 { XCTAssertEqual(a[i], b[i], accuracy: 1e-3, "the original has no grade") }
    }

    /// On device: picking Phromagraph in the editor showed a dark photo, and Save stored a
    /// +1.86 one ("a nice dark photo … I click save and it's this overexposed monstrosity").
    /// Picking left the film exposure unset and the preview rendered it as 0 EV. Whatever
    /// the editor shows must be what Save stores, for every way a grade changes.
    @MainActor
    func testTheEditorShowsExactlyWhatSaveStores() async throws {
        for kind in [Shot.Kind.proRAW, .bayerRAW] {
            let shot = try await addShot(kind: kind)
            let session = EditSession(shot: shot, store: store)
            let expected = natural(kind)
            session.apply(look: Look.named("phromagraph")!)
            XCTAssertEqual(session.recipe.rawFilmExposure, expected, "\(kind): picking a look")
            var copied = session.recipe
            copied.rawFilmExposure = nil
            session.apply(look: Look.all[0])   // Original
            session.paste(Look.printLook.recipe)
            XCTAssertEqual(session.recipe.rawFilmExposure, expected, "\(kind): pasting a look")
            session.recipe = copied                      // undo, or any direct change
            XCTAssertEqual(session.recipe.rawFilmExposure, expected, "\(kind): setting the grade")
            let shown = session.recipe
            let saved = await session.save()
            XCTAssertTrue(saved)
            XCTAssertEqual(session.recipe, shown, "\(kind): Save must store what the editor showed")
            XCTAssertEqual(store.recipe(for: shot.id).rawFilmExposure, expected)
        }
    }

    func testTheDefaultGradeLeavesTheExposureToEachShot() {
        XCTAssertNil(filmGrade.asDefaultGrade.rawFilmExposure, "each new shot's RAW type decides")
        XCTAssertNil(EditRecipe().asDefaultGrade.rawFilmExposure)
    }

    func testLoadDoesNotDropOrDuplicateAShotAddedMeanwhile() async throws {
        let fresh = ShotStore(root: root)
        let added = try await fresh.add(original: jpeg(), fileExtension: "jpg", kind: .processed,
                                        capturePreview: nil, recipe: EditRecipe())
        await fresh.load()
        XCTAssertEqual(fresh.shots.filter { $0.id == added.id }.count, 1)
    }

    // MARK: Export

    func testExportRendersSizedHEIFAndJPEG() async throws {
        let shot = try await addShot()
        let current = try XCTUnwrap(store.shot(shot.id))
        let heif = await ShotExporter.render(current, store: store, options: .init(format: .heif, maxSide: 300, quality: 0.9))
        let jpg = await ShotExporter.render(current, store: store, options: .init(format: .jpeg, maxSide: nil, quality: 0.9))
        let h = try XCTUnwrap(heif.flatMap { UIImage(data: $0) })
        XCTAssertEqual(max(h.size.width, h.size.height) * h.scale, 300, accuracy: 1)
        let j = try XCTUnwrap(jpg.flatMap { UIImage(data: $0) })
        XCTAssertEqual(max(j.size.width, j.size.height) * j.scale, 600, accuracy: 1, "nil = the photo's own size")
    }

    func testExportOptionsFromSettings() {
        var s = CameraSettings()
        XCTAssertEqual(ShotExporter.Options(s).maxSide, 2880)
        XCTAssertEqual(ShotExporter.Options(s).format, .heif)
        s.exportMaxSide = 0
        XCTAssertNil(ShotExporter.Options(s).maxSide)
    }

    // MARK: Records from any version

    func testShotDecodesWithMissingKeys() throws {
        let id = UUID()
        let json = #"{"id":"\#(id.uuidString)"}"#
        let shot = try JSONDecoder().decode(Shot.self, from: Data(json.utf8))
        XCTAssertEqual(shot.id, id)
        XCTAssertEqual(shot.kind, .bayerRAW)
        XCTAssertFalse(shot.keep)
        XCTAssertNil(shot.trashedAt)
    }

    func testExposureLine() {
        var s = Shot(kind: .bayerRAW, original: "original.dng")
        s.exposureTime = 1.0 / 121
        s.fNumber = 1.6
        s.iso = 40
        XCTAssertEqual(s.exposureLine, "1/121 s · f/1.6 · ISO 40")
    }
}
