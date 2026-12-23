import UIKit
import XCTest
@testable import PointAndShoot

/// Unit tests for persistent edit versions, tolerant decoding, compare grid layout, and
/// `ShotStore` persistence / Main promotion / deletion / Undo.
@MainActor
final class EditVersionTests: XCTestCase {
    private var root: URL!
    private var store: ShotStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("versions-\(UUID().uuidString)")
        store = ShotStore(root: root)
        await store.load()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func jpeg() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 240, height: 180)).image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 180))
        }.jpegData(compressionQuality: 0.9)!
    }

    func testDefaultNamingHandlesLooksAndCollisions() {
        var noir = EditRecipe()
        noir.look = "noir"
        XCTAssertEqual(EditVersion.defaultName(for: noir, existingNames: []), "Noir")
        XCTAssertEqual(EditVersion.defaultName(for: noir, existingNames: ["Noir"]), "Noir 2")
        XCTAssertEqual(EditVersion.defaultName(for: noir, existingNames: ["noir", "Noir 2"]), "Noir 3")

        let plain = EditRecipe()
        XCTAssertEqual(EditVersion.defaultName(for: plain, existingNames: []), "Edit 2")
        XCTAssertEqual(EditVersion.defaultName(for: plain, existingNames: ["Edit 2"]), "Edit 3")
    }

    func testCompareLayoutColumnsForTwoAndManyVersions() {
        XCTAssertEqual(VersionCompareLayout.columns(count: 1, sideways: false), 1)
        XCTAssertEqual(VersionCompareLayout.columns(count: 2, sideways: false), 1, "2 upright stack big")
        XCTAssertEqual(VersionCompareLayout.columns(count: 2, sideways: true), 2, "2 sideways split side-by-side")
        XCTAssertEqual(VersionCompareLayout.columns(count: 3, sideways: false), 2)
        XCTAssertEqual(VersionCompareLayout.columns(count: 3, sideways: true), 3)
        XCTAssertEqual(VersionCompareLayout.columns(count: 4, sideways: false), 2)
        XCTAssertEqual(VersionCompareLayout.columns(count: 6, sideways: true), 3)
        XCTAssertEqual(VersionCompareLayout.columns(count: 8, sideways: true), 4)
    }

    /// Older `versions.json` entries missing new `EditRecipe` keys decode cleanly, and one
    /// malformed entry is skipped without losing the rest.
    func testTolerantVersionDecoding() {
        let json = """
        [
          { "id": "\(UUID().uuidString)", "name": "Old Warm", "recipe": { "exposure": 25 } },
          { "id": "bad", "name": "Broken" },
          { "name": "Minimal", "recipe": { "mono": true }, "revision": 3 }
        ]
        """
        let decoded = EditVersion.decodeList(Data(json.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].name, "Old Warm")
        XCTAssertEqual(decoded[0].recipe.exposure, 25)
        XCTAssertEqual(decoded[1].name, "Minimal")
        XCTAssertTrue(decoded[1].recipe.mono)
        XCTAssertEqual(decoded[1].revision, 3)
    }

    func testVersionsPersistUpdatePromoteAndDelete() async throws {
        var mainGrade = EditRecipe()
        mainGrade.exposure = 5
        let shot = try await store.add(original: jpeg(), fileExtension: "jpg", kind: .processed,
                                       capturePreview: nil, recipe: mainGrade)
        XCTAssertNil(store.versionCounts[shot.id])

        // Add 3 alternate versions (4 total edits including Main).
        var v1Recipe = mainGrade
        v1Recipe.contrast = 30
        var v2Recipe = mainGrade
        v2Recipe.mono = true
        var v3Recipe = mainGrade
        v3Recipe.saturation = -40

        let v1 = try XCTUnwrap(store.addVersion(for: shot.id, recipe: v1Recipe, name: "Punchy"))
        let v2 = try XCTUnwrap(store.addVersion(for: shot.id, recipe: v2Recipe, name: "B&W"))
        let v3 = try XCTUnwrap(store.addVersion(for: shot.id, recipe: v3Recipe, name: "Muted"))
        XCTAssertEqual(store.versionCounts[shot.id], 3)
        XCTAssertEqual(store.recipe(for: shot.id).exposure, 5, "adding versions never touches Main")

        // Edit v1 without touching Main.
        var editedV1 = v1.recipe
        editedV1.exposure = 40
        let updated = try XCTUnwrap(store.updateVersion(v1.id, for: shot.id, recipe: editedV1, name: "Bright"))
        XCTAssertEqual(updated.name, "Bright")
        XCTAssertEqual(updated.revision, v1.revision + 1)
        XCTAssertEqual(store.recipe(for: shot.id).exposure, 5)

        // Reload into a brand-new ShotStore: versions persist on disk.
        let reloaded = ShotStore(root: root)
        await reloaded.load()
        XCTAssertEqual(reloaded.versionCounts[shot.id], 3)
        XCTAssertEqual(reloaded.versions(for: shot.id).map(\.name), ["Bright", "B&W", "Muted"])

        // Promote B&W to Main: old Main is kept in B&W's slot so nothing is lost.
        XCTAssertTrue(reloaded.promoteVersionToMain(v2.id, for: shot.id))
        XCTAssertTrue(reloaded.recipe(for: shot.id).mono)
        let afterPromote = reloaded.versions(for: shot.id)
        XCTAssertEqual(afterPromote.count, 3)
        let swapped = try XCTUnwrap(afterPromote.first { $0.id == v2.id })
        XCTAssertEqual(swapped.recipe.exposure, 5)
        XCTAssertFalse(swapped.recipe.mono)

        // Delete & Undo restore.
        let deleted = try XCTUnwrap(reloaded.deleteVersion(v3.id, for: shot.id))
        XCTAssertEqual(reloaded.versionCounts[shot.id], 2)
        reloaded.restoreVersion(deleted, for: shot.id)
        XCTAssertEqual(reloaded.versionCounts[shot.id], 3)
    }

    func testVersionPreviewDiskCacheSurvivesRestartAndCleansUpOnEditOrDelete() async throws {
        let shot = try await store.add(original: jpeg(), fileExtension: "jpg", kind: .processed,
                                       capturePreview: nil, recipe: EditRecipe())
        let album = store.createAlbum(named: "Cache Test", with: [shot.id])
        let attempt = try XCTUnwrap(store.addTry(to: album.id, source: .look("noir")))
        let v = try XCTUnwrap(store.existingTryVersion(attempt.id, for: shot.id))

        let previewURL = store.versionCacheURL(shotID: shot.id, versionID: v.id, revision: v.revision, maxSide: 1280)
        let thumbURL = store.versionCacheURL(shotID: shot.id, versionID: v.id, revision: v.revision, maxSide: 360)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: thumbURL.path))

        // Rendering the full-screen preview writes both the preview JPEG and the 360 px thumb to disk.
        let rendered = await store.versionPreview(shot: shot, version: v, maxSide: 1280)
        XCTAssertNotNil(rendered)
        XCTAssertTrue(FileManager.default.fileExists(atPath: previewURL.path), "full-screen preview cached on disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: thumbURL.path), "360 px thumb written in same pass")

        // Simulate app restart (fresh ShotStore, empty RAM caches) AND remove the original file so
        // any re-render would fail: proving hits come purely from the disk cache.
        let originalURL = store.originalURL(for: shot)
        let backupOriginal = try Data(contentsOf: originalURL)
        try FileManager.default.removeItem(at: originalURL)
        try? FileManager.default.removeItem(at: store.dir(shot.id).appendingPathComponent("capture.jpg"))

        let restarted = ShotStore(root: root)
        await restarted.load()
        let restartedShot = try XCTUnwrap(restarted.shot(shot.id))
        let restartedVersion = try XCTUnwrap(restarted.existingTryVersion(attempt.id, for: shot.id))

        let hitPreview = await restarted.versionPreview(shot: restartedShot, version: restartedVersion, maxSide: 1280)
        XCTAssertNotNil(hitPreview, "preview loads from disk cache after restart without re-rendering original")

        // Delete the thumb file and verify 360 px falls back to downsampling the cached 1800 px JPEG.
        try FileManager.default.removeItem(at: thumbURL)
        let hitThumb = await restarted.versionPreview(shot: restartedShot, version: restartedVersion, maxSide: 360)
        XCTAssertNotNil(hitThumb, "thumb downsamples from cached preview JPEG without touching original")

        // Restore original and edit the version: revision bumps and stale r0 cache files are pruned.
        try backupOriginal.write(to: originalURL)
        var edited = restartedVersion.recipe
        edited.contrast = 35
        let updated = try XCTUnwrap(restarted.updateVersion(restartedVersion.id, for: shot.id, recipe: edited))
        await restarted.flushIO()
        XCTAssertEqual(updated.revision, restartedVersion.revision + 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: previewURL.path), "old revision cache pruned on edit")

        // Render new revision, then delete the try: versions cache folder is removed completely.
        let newPreviewURL = restarted.versionCacheURL(shotID: shot.id, versionID: updated.id,
                                                      revision: updated.revision, maxSide: 1280)
        _ = await restarted.versionPreview(shot: restartedShot, version: updated, maxSide: 1280)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newPreviewURL.path))

        restarted.deleteTry(attempt.id, in: album.id)
        await restarted.flushIO()
        let cacheDir = ShotStore.versionCacheDir(in: restarted.dir(shot.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir.path),
                       "versions cache folder removed once no versions remain")
    }
}
