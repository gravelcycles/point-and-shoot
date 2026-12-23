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

        let count = await SharedImport.importInbox(store: store, folder: inbox)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(store.shots.count, 1)
        XCTAssertEqual(store.shots.first?.kind, .imported)
        let left = try FileManager.default.contentsOfDirectory(atPath: inbox.path)
        XCTAssertEqual(left, [".BBBBBBBB-IMG_2.dng"])

        let again = await SharedImport.importInbox(store: store, folder: inbox)
        XCTAssertEqual(again, 0)
    }
}
