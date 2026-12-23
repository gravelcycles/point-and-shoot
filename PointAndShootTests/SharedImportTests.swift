import UIKit
import XCTest
@testable import PointAndShoot

/// RAWs shared from Photos or Files: the extension's inbox names, and the app importing
/// only finished RAW files from the inbox.
@MainActor
final class SharedImportTests: XCTestCase {
    func testInboxNamesKeepTheNameAndAlwaysEndInARAWExtension() {
        XCTAssertEqual(ShareInbox.inboxName(suggested: "IMG_1234.DNG", typeIdentifier: "com.adobe.raw-image", unique: "ABCDEFGH-1"),
                       "ABCDEFGH-IMG_1234.DNG")
        // Photos suggests a name without an extension.
        XCTAssertEqual(ShareInbox.inboxName(suggested: "IMG_1234", typeIdentifier: "com.adobe.raw-image", unique: "ABCDEFGH"),
                       "ABCDEFGH-IMG_1234.dng")
        XCTAssertEqual(ShareInbox.inboxName(suggested: nil, typeIdentifier: nil, unique: "ABCDEFGH"),
                       "ABCDEFGH-Shared.dng")
        XCTAssertEqual(ShareInbox.inboxName(suggested: "a/b", typeIdentifier: nil, unique: "ABCDEFGH"),
                       "ABCDEFGH-a_b.dng")
        XCTAssertTrue(ShareInbox.isRAW(fileName: "x.dng"))
        XCTAssertFalse(ShareInbox.isRAW(fileName: "x.jpg"))
        XCTAssertFalse(ShareInbox.isRAW(fileName: "dng"))
    }

    func testImportsFinishedRAWsAndLeavesHalfCopiedOnes() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let inbox = base.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let store = ShotStore(root: base.appendingPathComponent("Library"))
        await store.load()

        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }.jpegData(compressionQuality: 0.5)!
        try bytes.write(to: inbox.appendingPathComponent("AAAAAAAA-IMG_1.dng"))
        try bytes.write(to: inbox.appendingPathComponent(".BBBBBBBB-IMG_2.dng"))   // still copying
        try bytes.write(to: inbox.appendingPathComponent("notes.txt"))

        let first = await SharedImport.importInbox(store: store, folder: inbox)
        XCTAssertEqual(first.imported, 1)
        XCTAssertTrue(first.duplicates.isEmpty)
        XCTAssertEqual(store.shots.count, 1)
        XCTAssertEqual(store.shots.first?.kind, .imported)
        let left = try FileManager.default.contentsOfDirectory(atPath: inbox.path)
        XCTAssertEqual(left, [".BBBBBBBB-IMG_2.dng"])

        let again = await SharedImport.importInbox(store: store, folder: inbox)
        XCTAssertEqual(again, SharedImport.Outcome())
    }

    func testSharingThePhotoAgainIsHeldAsADuplicateAndNotAddedByDefault() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dupes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let inbox = base.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let store = ShotStore(root: base.appendingPathComponent("Library"))
        await store.load()
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }.jpegData(compressionQuality: 0.5)!
        let other = UIGraphicsImageRenderer(size: CGSize(width: 9, height: 9)).image { _ in }.jpegData(compressionQuality: 0.5)!
        XCTAssertNotEqual(bytes.count, other.count)

        try bytes.write(to: inbox.appendingPathComponent("AAAAAAAA-IMG_1.dng"))
        let first = await SharedImport.importInbox(store: store, folder: inbox)
        XCTAssertEqual(first.imported, 1)
        XCTAssertNotNil(store.duplicate(of: bytes, captured: nil))
        XCTAssertNil(store.duplicate(of: other, captured: nil))
        // Same size, one byte different: not the same file.
        var changed = bytes
        changed[changed.count / 2] ^= 0xFF
        XCTAssertNil(store.duplicate(of: changed, captured: nil))

        // The same file again, and a different one taken at the same moment.
        try bytes.write(to: inbox.appendingPathComponent("BBBBBBBB-IMG_1.dng"))
        try other.write(to: inbox.appendingPathComponent("CCCCCCCC-IMG_2.dng"))
        let second = await SharedImport.importInbox(store: store, folder: inbox)
        XCTAssertEqual(second.imported, 1)
        XCTAssertEqual(second.duplicates.count, 1)
        XCTAssertEqual(store.shots.count, 2)
        let held = try XCTUnwrap(second.duplicates.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: held.file.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path), [])

        // No answer (a unit test can't tap) counts as Don't Add: nothing added, held file gone.
        let added = await ImportDuplicates.resolve(second.duplicates, store: store, grade: EditRecipe())
        XCTAssertEqual(added, 0)
        XCTAssertEqual(store.shots.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.file.path))
    }

    func testTheSameRAWWithRewrittenMetadataIsADuplicateAndOtherPixelsAreNot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dupes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = ShotStore(root: base)
        await store.load()
        let dng = TestDNG.make(width: 64, height: 48, bayer: true)
        let taken = Date(timeIntervalSince1970: 1_800_000_000)
        try await store.add(original: dng, fileExtension: "dng", kind: .imported, capturePreview: nil,
                            recipe: EditRecipe(), captured: taken)

        // A tag added (the file grows; its directory moves), pixels untouched.
        let retagged = try DNGPatcher.withBaselineExposure(adding: 1, to: dng)
        XCTAssertNotEqual(retagged.count, dng.count)
        XCTAssertEqual(PixelFingerprint(retagged), PixelFingerprint(dng))
        XCTAssertNotNil(store.duplicate(of: retagged, captured: taken.addingTimeInterval(1)))
        // Found by time only: with no date and a different size it isn't looked at.
        XCTAssertNil(store.duplicate(of: retagged, captured: nil))

        // Same layout, different pixels: another photo.
        let samples = (0..<(64 * 48)).map { UInt16(($0 * 37) & 0x3FFF) }
        let other = try DNGPatcher.replacingRaw(in: dng, samples: samples, width: 64, height: 48)
        XCTAssertNotEqual(PixelFingerprint(other), PixelFingerprint(dng))
        XCTAssertNil(store.duplicate(of: other, captured: taken))
        XCTAssertNil(PixelFingerprint(Data("not a raw".utf8)))
    }

    func testLargeFilesAreComparedAtTheStartMiddleAndEnd() {
        XCTAssertEqual(ShotStore.sampleRanges(size: 1000), [0..<1000])
        let k = 64 * 1024
        XCTAssertEqual(ShotStore.sampleRanges(size: 10 * k), [0..<k, (4 * k + k / 2)..<(5 * k + k / 2), (9 * k)..<(10 * k)])
    }

    func testAddingDuplicatesAnywayImportsThem() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dupes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = ShotStore(root: base)
        await store.load()
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in }.jpegData(compressionQuality: 0.5)!
        let held = try XCTUnwrap(ImportDuplicates.hold(data: bytes, fileExtension: "dng", captured: Date()))
        let added = await ImportDuplicates.add([held], store: store, grade: EditRecipe())
        XCTAssertEqual(added, 1)
        XCTAssertEqual(store.shots.count, 1)
        XCTAssertEqual(ImportDuplicates.message(count: 2, summary: "1 photo imported"),
                       "1 photo imported\n\n2 photos are already in Point & Shoot.")
    }
}
