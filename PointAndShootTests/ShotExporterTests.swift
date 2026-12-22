import UIKit
import XCTest
@testable import PointAndShoot

/// Unit tests for generalized export items, share filename generation, and album target naming.
@MainActor
final class ShotExporterTests: XCTestCase {
    private var root: URL!
    private var store: ShotStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("exporter-\(UUID().uuidString)")
        store = ShotStore(root: root)
        await store.load()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func jpeg() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 200, height: 150)).image { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 150))
        }.jpegData(compressionQuality: 0.9)!
    }

    func testShareFilenameFormatting() {
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let single = ShotExporter.shareFilename(captured: when, index: 0, total: 1)
        XCTAssertTrue(single.hasPrefix("PS-"))
        XCTAssertFalse(single.hasSuffix("-1"))

        let labeled = ShotExporter.shareFilename(captured: when, index: 1, total: 3, label: "Warm / v2!")
        XCTAssertTrue(labeled.hasSuffix("-Warm-v2-2"), "got \(labeled)")

        let blankLabel = ShotExporter.shareFilename(captured: when, index: 0, total: 2, label: "   ")
        XCTAssertTrue(blankLabel.hasSuffix("-1"), "blank label should be omitted: \(blankLabel)")
    }

    func testAlbumTargetTrimsTitle() {
        XCTAssertEqual(PhotoLibrary.AlbumTarget.create(title: "  Weekend Trip  ").title, "Weekend Trip")
        XCTAssertEqual(PhotoLibrary.AlbumTarget.existing(id: "abc", title: "Portraits").title, "Portraits")
    }

    /// Sharing custom `(Shot, EditRecipe)` items renders each item's recipe without touching
    /// the shot's saved main grade in `ShotStore`.
    func testShareItemsRendersCustomRecipesWithoutMutatingMain() async throws {
        var mainGrade = EditRecipe()
        mainGrade.exposure = 10
        let shot = try await store.add(original: jpeg(), fileExtension: "jpg", kind: .processed,
                                       capturePreview: nil, recipe: mainGrade)

        var altA = mainGrade
        altA.mono = true
        var altB = mainGrade
        altB.contrast = 35

        let items = [
            ShotExporter.Item(shot: shot, recipe: altA, label: "BW"),
            ShotExporter.Item(shot: shot, recipe: altB, label: "Punch"),
        ]
        let urls = await ShotExporter.shareFiles(items, store: store, options: .init(format: .jpeg, maxSide: 200, quality: 0.9))
        XCTAssertEqual(urls.count, 2)
        XCTAssertTrue(urls[0].lastPathComponent.contains("-BW-1.jpg"), urls[0].lastPathComponent)
        XCTAssertTrue(urls[1].lastPathComponent.contains("-Punch-2.jpg"), urls[1].lastPathComponent)
        XCTAssertEqual(store.recipe(for: shot.id).exposure, 10)
        XCTAssertFalse(store.recipe(for: shot.id).mono, "exporting custom items must not change the main recipe")
    }
}
