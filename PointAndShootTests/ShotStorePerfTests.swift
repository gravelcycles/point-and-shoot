import QuartzCore
import UIKit
import XCTest
@testable import PointAndShoot

/// Scaling and performance tests at 200-photo library size: off-main load & recipe decoding,
/// O(1) derived indices & day grouping, separate bounded thumb/preview caches, ±2 preview
/// prefetching, in-flight decode coalescing, fallback thumb downsampling, hidden-grid scroll
/// debouncing, and `[perf]` diagnostics telemetry.
@MainActor
final class ShotStorePerfTests: XCTestCase {
    private var root: URL!
    private var store: ShotStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("shots-perf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = ShotStore(root: root)
    }

    override func tearDown() async throws {
        store?.cancelPrefetch()
        try? FileManager.default.removeItem(at: root)
    }

    private func makeJPEG(width: Int, height: Int, color: UIColor = .systemTeal) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.85)!
    }

    /// Writes `count` synthetic shots directly on disk (with `shot.json`, `recipe.json`,
    /// `preview.jpg`, `thumb.jpg`) spread over 20 calendar days, mirroring a real 200-photo roll.
    private func seedDiskLibrary(count: Int, previewSize: (Int, Int) = (1200, 900)) throws -> [Shot] {
        let previewData = makeJPEG(width: previewSize.0, height: previewSize.1)
        let thumbData = makeJPEG(width: 360, height: 270, color: .systemOrange)
        let encoder = JSONEncoder()
        let baseDate = Date(timeIntervalSince1970: 1_760_000_000)
        let filmLook = Look.named("phromagraph")?.recipe ?? EditRecipe()
        var seeded: [Shot] = []
        seeded.reserveCapacity(count)

        for i in 0..<count {
            let dayOffset = Double(i / max(1, count / 20)) * 86_400
            let captured = baseDate.addingTimeInterval(dayOffset + Double(i % 60) * 60)
            var shot = Shot(id: UUID(), captured: captured, kind: .proRAW, original: "original.dng")
            shot.pixelWidth = 4032
            shot.pixelHeight = 3024
            var recipe = i % 3 == 0 ? filmLook : EditRecipe()
            recipe = recipe.withFilmDevelopExposure(for: shot)
            recipe.rawInitialized = true
            let dir = root.appendingPathComponent(shot.id.uuidString, isDirectory: true)
            let metaDir = store.metadataDir(shot.id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
            try previewData.write(to: dir.appendingPathComponent("preview.jpg"))
            try thumbData.write(to: dir.appendingPathComponent("thumb.jpg"))
            try encoder.encode(recipe).write(to: metaDir.appendingPathComponent("recipe.json"))
            try encoder.encode(shot).write(to: metaDir.appendingPathComponent("shot.json"))
            seeded.append(shot)
        }
        return seeded
    }

    func testLoadAndDerivedIndicesScaleFor200Shots() async throws {
        _ = try seedDiskLibrary(count: 200)
        let start = CACurrentMediaTime()
        await store.load()
        let loadMs = (CACurrentMediaTime() - start) * 1000

        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.shots.count, 200)
        XCTAssertEqual(store.orderedShots.count, 200)
        XCTAssertEqual(store.orderedIDs.count, 200)
        XCTAssertEqual(store.orderedShots.first?.id, store.shots.last?.id, "oldest first in orderedShots")
        XCTAssertEqual(store.orderedShots.last?.id, store.shots.first?.id, "newest last in orderedShots")
        XCTAssertGreaterThanOrEqual(store.dayGroups.count, 15)
        XCTAssertEqual(store.dayGroups.reduce(0) { $0 + $1.shots.count }, 200)
        // Every recipe should already be preloaded off-main by `load()`.
        for shot in store.shots {
            XCTAssertNotNil(store.cachedRecipe(for: shot.id))
            XCTAssertEqual(store.shot(shot.id)?.id, shot.id)
            if let oi = store.orderedIndex(shot.id) {
                XCTAssertEqual(store.orderedShots[oi].id, shot.id)
            } else {
                XCTFail("missing orderedIndex for \(shot.id)")
            }
        }
        // Batch keep update keeps derived views in sync without bumping membershipVersion.
        let versionBefore = store.membershipVersion
        let batch = Array(store.shots.prefix(50).map(\.id))
        store.setKeep(true, for: batch)
        XCTAssertEqual(store.membershipVersion, versionBefore, "metadata edits must not bump membershipVersion")
        for id in batch {
            XCTAssertEqual(store.shot(id)?.keep, true)
            let oi = try XCTUnwrap(store.orderedIndex(id))
            XCTAssertEqual(store.orderedShots[oi].keep, true)
        }
        // Sanity ceiling even on slow CI runners (typically < 150 ms).
        XCTAssertLessThan(loadMs, 5000, "200-shot load took \(loadMs) ms")
    }

    func testPrefetchWarmsNeighborsAndSeparateCachesProtectThumbnails() async throws {
        _ = try seedDiskLibrary(count: 40, previewSize: (2048, 1536))
        await store.load()

        // Warm 30 thumbnails in thumbCache.
        let sampleThumbs = Array(store.orderedShots.prefix(30))
        for shot in sampleThumbs {
            let img = await store.image(shot, .thumb)
            XCTAssertNotNil(img)
        }
        // Load 16 full 2048px previews (exceeds previewCache countLimit = 12).
        for shot in store.orderedShots.prefix(16) {
            let img = await store.image(shot, .preview)
            XCTAssertNotNil(img)
        }
        // Thumbnails must still be cached in their separate thumbCache.
        let cachedThumbs = sampleThumbs.filter { store.cachedImage($0, .thumb) != nil }.count
        XCTAssertEqual(cachedThumbs, sampleThumbs.count, "loading previews must not evict thumbnails")

        // Prefetch around index 25 (radius 2 -> indices 23, 24, 26, 27).
        store.prefetchPreviews(around: 25, radius: 2)
        let expected = [24, 26, 23, 27].map { store.orderedShots[$0] }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if expected.allSatisfy({ store.cachedImage($0, .preview) != nil }) { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        for shot in expected {
            XCTAssertNotNil(store.cachedImage(shot, .preview), "prefetch should warm ±2 neighbors")
        }
    }

    func testConcurrentImageLoadsCoalesceIntoOneDecode() async throws {
        _ = try seedDiskLibrary(count: 1, previewSize: (1200, 900))
        await store.load()
        let shot = try XCTUnwrap(store.shots.first)

        async let a = store.image(shot, .preview)
        async let b = store.image(shot, .preview)
        async let c = store.image(shot, .preview)
        async let d = store.image(shot, .preview)
        let results = await [a, b, c, d]
        let first = try XCTUnwrap(results[0])
        for img in results {
            XCTAssertTrue(img === first, "concurrent loads for the same image should coalesce")
        }
    }

    func testFallbackThumbnailDownsamplesLargePreview() async throws {
        let shot = Shot(id: UUID(), captured: Date(), kind: .processed, original: "original.jpg")
        let dir = root.appendingPathComponent(shot.id.uuidString, isDirectory: true)
        let metaDir = store.metadataDir(shot.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
        // Only preview.jpg (2048×1536) exists — no thumb.jpg yet.
        try makeJPEG(width: 2048, height: 1536).write(to: dir.appendingPathComponent("preview.jpg"))
        try JSONEncoder().encode(EditRecipe()).write(to: metaDir.appendingPathComponent("recipe.json"))
        try JSONEncoder().encode(shot).write(to: metaDir.appendingPathComponent("shot.json"))

        await store.load()
        let loaded = try XCTUnwrap(store.shot(shot.id))
        let img = await store.image(loaded, .thumb)
        let thumb = try XCTUnwrap(img)
        let longSide = max(thumb.size.width, thumb.size.height) * thumb.scale
        XCTAssertLessThanOrEqual(longSide, ShotRenderer.thumbSide + 2, "fallback thumb must be downsampled, got \(longSide)px")
    }

    func testRollGridBridgeDebouncesRapidSwipesAndFlushesImmediately() async throws {
        let bridge = RollGridBridge()
        var scrolledTo: [UUID?] = []
        bridge.scrollHandler = { scrolledTo.append($0) }

        let ids = (0..<20).map { _ in UUID() }
        for id in ids {
            bridge.scheduleFocusScroll(to: id, delayMs: 80)
        }
        XCTAssertTrue(scrolledTo.isEmpty, "rapid swipes must not synchronously scroll the hidden grid")

        try? await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(scrolledTo, [ids.last], "after pausing, hidden grid scrolls once to the final target")

        let next = UUID()
        bridge.scheduleFocusScroll(to: next, delayMs: 300)
        bridge.flushFocusScroll(to: next)
        XCTAssertEqual(scrolledTo, [ids.last, next], "flush scrolls immediately for grid return")
        try? await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(scrolledTo, [ids.last, next], "flushing cancels the pending debounced scroll")
    }

    func testDiagnosticsPerfHelpers() {
        let mem = Diag.memoryFootprintMB()
        XCTAssertNotNil(mem)
        XCTAssertGreaterThan(mem ?? 0, 0)

        let slowTag = "perf-slow-\(UUID().uuidString.prefix(6))"
        let fastTag = "perf-fast-\(UUID().uuidString.prefix(6))"
        Diag.measure(slowTag, slowThresholdMs: 0) { _ = 1 + 1 }
        Diag.measure(fastTag, slowThresholdMs: 10_000) { _ = 1 + 1 }
        Diag.flush()

        let exp = expectation(description: "diag text")
        var output = ""
        Diag.text { output = $0; exp.fulfill() }
        wait(for: [exp], timeout: 5)
        XCTAssertTrue(output.contains("[perf] slow \(slowTag):"))
        XCTAssertFalse(output.contains(fastTag))
        XCTAssertTrue(output.contains("mem "))
    }
}
