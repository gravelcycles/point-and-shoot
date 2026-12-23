import UIKit
import XCTest
@testable import PointAndShoot

/// In-app albums and their tries: Favorites from the heart, a try as one version per photo,
/// photos added later getting the try, renaming, deleting, making a try Main, and
/// `albums.json` surviving a reload (and a damaged entry).
@MainActor
final class AlbumTests: XCTestCase {
    private var root: URL!
    private var store: ShotStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("albums-\(UUID().uuidString)")
        store = ShotStore(root: root)
        await store.load()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func jpeg() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48)).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }.jpegData(compressionQuality: 0.9)!
    }

    private func addShot(exposure: Double = 0, keep: Bool = false, at seconds: TimeInterval = 0) async throws -> Shot {
        var r = EditRecipe()
        r.exposure = exposure
        return try await store.add(original: jpeg(), fileExtension: "jpg", kind: .processed, capturePreview: nil,
                                   recipe: r, captured: Date(timeIntervalSince1970: 1_800_000_000 + seconds),
                                   keep: keep)
    }

    func testFavoritesIsAlwaysFirstAndHeartingKeeps() async throws {
        XCTAssertEqual(store.albums.first?.id, Album.favoritesID)
        let a = try await addShot(at: 0)
        let b = try await addShot(at: 10)
        store.setFavorite(true, for: [b.id, a.id])
        let favorites = try XCTUnwrap(store.album(Album.favoritesID))
        XCTAssertEqual(store.members(of: favorites).map(\.id), [a.id, b.id], "oldest first, like the grid")
        XCTAssertTrue(store.shot(a.id)?.keep == true, "a favorite is never swept to the Trash")

        store.setFavorite(false, for: [a.id])
        XCTAssertEqual(store.members(of: favorites).map(\.id), [b.id])
        XCTAssertTrue(store.shot(a.id)?.keep == true, "taking the heart off leaves Keep alone")

        // Adding to / removing from Favorites is the heart.
        XCTAssertEqual(store.addToAlbum(Album.favoritesID, ids: [a.id, b.id]), 1)
        XCTAssertTrue(store.shot(a.id)?.favorite == true)
        store.removeFromAlbum(Album.favoritesID, ids: [b.id])
        XCTAssertFalse(store.shot(b.id)?.favorite == true)
    }

    func testATryIsASecondEditOnEveryPhotoAndMainIsUntouched() async throws {
        let a = try await addShot(exposure: 5, at: 0)
        let b = try await addShot(exposure: -5, at: 10)
        let album = store.createAlbum(named: "  Trip  ", with: [a.id, b.id, a.id])
        XCTAssertEqual(album.name, "Trip")
        XCTAssertEqual(album.shotIDs, [a.id, b.id], "no duplicates")

        let noir = try XCTUnwrap(store.addTry(to: album.id, source: .look("noir")))
        XCTAssertEqual(noir.name, "Noir")
        for shot in [a, b] {
            let v = try XCTUnwrap(store.existingTryVersion(noir.id, for: shot.id))
            XCTAssertEqual(v.name, "Noir")
            XCTAssertEqual(v.recipe.look, "noir")
            XCTAssertNotEqual(store.recipe(for: shot.id).look, "noir", "Main untouched")
        }
        XCTAssertEqual(store.recipe(for: a.id).exposure, 5)

        // A second try from the same look gets its own name.
        let noir2 = try XCTUnwrap(store.addTry(to: album.id, source: .look("noir")))
        XCTAssertEqual(noir2.name, "Noir 2")

        // A photo added later gets the try when it's first shown.
        let c = try await addShot(at: 20)
        XCTAssertEqual(store.addToAlbum(album.id, ids: [c.id, a.id]), 1)
        XCTAssertNil(store.existingTryVersion(noir.id, for: c.id))
        XCTAssertEqual(store.tryVersion(noir, for: c.id)?.recipe.look, "noir")

        // Per-photo tweak, then reset back to the try.
        let v = try XCTUnwrap(store.existingTryVersion(noir.id, for: a.id))
        var tweaked = v.recipe
        tweaked.contrast = 40
        store.updateVersion(v.id, for: a.id, recipe: tweaked)
        XCTAssertEqual(store.existingTryVersion(noir.id, for: a.id)?.recipe.contrast, 40)
        store.resetTryVersion(noir, for: a.id)
        XCTAssertNotEqual(store.existingTryVersion(noir.id, for: a.id)?.recipe.contrast, 40)
    }

    func testRenameDeleteAndMakeMain() async throws {
        let a = try await addShot(at: 0)
        let b = try await addShot(at: 10)
        let album = store.createAlbum(named: "Set", with: [a.id, b.id])
        let first = try XCTUnwrap(store.addTry(to: album.id, source: .look("noir")))
        let second = try XCTUnwrap(store.addTry(to: album.id, source: .look("punch")))

        store.renameTry(first.id, in: album.id, to: "Punch")
        XCTAssertEqual(store.album(album.id)?.tryNamed(first.id)?.name, "Punch 2", "names stay unique")
        XCTAssertEqual(store.existingTryVersion(first.id, for: a.id)?.name, "Punch 2", "versions follow the name")

        XCTAssertEqual(store.applyTryToMain(second, in: album.id, only: [b.id]), 1)
        XCTAssertEqual(store.recipe(for: b.id).look, "punch")
        XCTAssertNotEqual(store.recipe(for: a.id).look, "punch")

        store.deleteTry(first.id, in: album.id)
        XCTAssertNil(store.album(album.id)?.tryNamed(first.id))
        XCTAssertNil(store.existingTryVersion(first.id, for: a.id))
        XCTAssertNotNil(store.existingTryVersion(second.id, for: a.id))

        store.deleteAlbum(album.id)
        XCTAssertNil(store.album(album.id))
        XCTAssertNil(store.existingTryVersion(second.id, for: a.id), "an album's tries go with it")
        XCTAssertNotNil(store.shot(a.id), "its photos stay in the library")
        store.deleteAlbum(Album.favoritesID)
        XCTAssertNotNil(store.album(Album.favoritesID), "Favorites can't be deleted")
    }

    func testAlbumsAndTriesSurviveAReload() async throws {
        let a = try await addShot(at: 0)
        store.setFavorite(true, for: [a.id])
        var copied = EditRecipe()
        copied.look = "noir"
        copied.contrast = 25
        let favTry = try XCTUnwrap(store.addTry(to: Album.favoritesID, source: .grade(copied), name: "Moody"))
        let album = store.createAlbum(named: "Kept", with: [a.id])
        _ = store.addTry(to: album.id, source: .look("punch"))
        await store.flushIO()

        let reloaded = ShotStore(root: root)
        await reloaded.load()
        XCTAssertEqual(reloaded.albums.map(\.name), ["Favorites", "Kept"])
        let fav = try XCTUnwrap(reloaded.album(Album.favoritesID))
        XCTAssertEqual(fav.tries.first?.name, "Moody")
        XCTAssertEqual(fav.tries.first?.source, .grade(copied.decodedRoundTrip()))
        XCTAssertEqual(reloaded.members(of: fav).map(\.id), [a.id])
        XCTAssertEqual(reloaded.existingTryVersion(favTry.id, for: a.id)?.tryID, favTry.id)
        XCTAssertEqual(reloaded.album(album.id)?.tries.first?.source, .look("punch"))
    }

    func testDamagedAlbumsFileKeepsWhatItCan() {
        let good = UUID()
        let json = """
        {"version": 1, "albums": [
          {"id": "\(good.uuidString)", "name": "Good", "shotIDs": ["not-a-uuid", "\(UUID().uuidString)"],
           "tries": [{"id": "\(UUID().uuidString)", "name": "Odd"}, {"id": "\(UUID().uuidString)", "look": "noir"}]},
          {"name": "No id"}
        ]}
        """
        let albums = AlbumCodec.decode(Data(json.utf8))
        XCTAssertEqual(albums.count, 1)
        XCTAssertEqual(albums[0].id, good)
        XCTAssertEqual(albums[0].shotIDs.count, 1)
        XCTAssertEqual(albums[0].tries.map(\.name), ["Noir"], "a try with no source is dropped; a missing name defaults")
        XCTAssertTrue(AlbumCodec.decode(Data("garbage".utf8)).isEmpty)
    }

    func testMemberCountMatchesMembersAndExcludesTrash() async throws {
        let a = try await addShot(at: 0)
        let b = try await addShot(at: 10)
        let album = store.createAlbum(named: "Weekend", with: [a.id, b.id])
        store.setFavorite(true, for: [a.id, b.id])

        let fav = try XCTUnwrap(store.album(Album.favoritesID))
        XCTAssertEqual(store.memberCount(of: fav), 2)
        XCTAssertEqual(store.memberCount(of: fav), store.members(of: fav).count)
        XCTAssertEqual(store.memberCount(of: album), 2)
        XCTAssertEqual(store.memberCount(of: album), store.members(of: album).count)
        XCTAssertTrue(store.shot(a.id)?.keep == true, "favoriting also keeps in one pass")

        store.moveToTrash([a.id])
        XCTAssertEqual(store.memberCount(of: fav), 1)
        XCTAssertEqual(store.memberCount(of: album), 1)
    }

    func testEditRecipeDecodeSavedFastPathAndLegacyFallback() throws {
        // Modern recipe hits direct JSONDecoder fast path and round-trips identically.
        let look = try XCTUnwrap(Look.named("phromagraph"))
        var modern = EditRecipe().withLook(look)
        modern.exposure = 25
        modern.contrast = 12
        let encoded = try JSONEncoder().encode(modern)
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(encoded))
        XCTAssertEqual(decoded, modern)

        // Legacy recipe missing newer keys still falls back to TolerantJSON cleanly.
        let legacyJSON = #"{"exposure": 15, "contrast": -10}"#
        let legacy = try XCTUnwrap(EditRecipe.decodeSaved(Data(legacyJSON.utf8)))
        XCTAssertEqual(legacy.exposure, 15)
        XCTAssertEqual(legacy.contrast, -10)
        XCTAssertEqual(legacy.crop, CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}

private extension EditRecipe {
    /// The recipe as it reads back from disk (the comparison a reload makes).
    func decodedRoundTrip() -> EditRecipe {
        (try? JSONEncoder().encode(self)).flatMap(EditRecipe.decodeSaved) ?? self
    }
}
