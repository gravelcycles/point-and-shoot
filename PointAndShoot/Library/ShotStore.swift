import Foundation
import ImageIO
import Observation
import QuartzCore
import UIKit

/// The app's own photo library (see `Shot`). The single source of truth for the camera
/// thumbnail, the viewer, the grid and the editor. All state is main-actor; file work and
/// rendering run off the main thread, renders one at a time (`BakeQueue`).
@MainActor
@Observable
final class ShotStore {
    static let shared = ShotStore()

    struct DayGroup: Identifiable, Equatable {
        let day: Date
        var shots: [Shot]
        var id: Date { day }
    }

    let root: URL
    /// Visible library root (`Documents/` or a user-picked external folder in Files),
    /// containing `Permanent/`, `Temporary/`, `Recently Deleted/`, and `Library/` (durable JSONs).
    private(set) var documentsRoot: URL
    /// Live shots, newest first.
    private(set) var shots: [Shot] = []
    /// Live shots in display order, oldest first (newest at the right / bottom).
    /// Cached here so the viewer, filmstrip and grid don't reverse/copy the array on every render.
    private(set) var orderedShots: [Shot] = []
    /// Live shots grouped by calendar day, oldest first. Cached so swiping/selecting doesn't
    /// recompute `Calendar.startOfDay` across the entire library on every SwiftUI body pass.
    private(set) var dayGroups: [DayGroup] = []
    /// Bumped only when `shots` membership or order changes (add/trash/restore/delete/load),
    /// NOT on per-shot metadata edits (`revision`, `keep`). Lets `.onChange` stay O(1).
    private(set) var membershipVersion: Int = 0
    /// Trashed shots, most recently trashed first.
    private(set) var trash: [Shot] = []
    /// Shots whose graded preview is being rendered (fresh captures, edited grades).
    private(set) var developing: Set<UUID> = []
    /// Shots that have remained in `developing` past the safety threshold so the UI can offer
    /// safe 1-tap recovery (retry without ML or cancel) without risking the RAW or saved grade.
    private(set) var stuckDeveloping: Set<UUID> = []
    @ObservationIgnored private var developGeneration: [UUID: Int] = [:]
    /// Bumped by `recoverStuckDevelop`: develops started before it were abandoned (their
    /// `pendingRenders` count was dropped), so when one finishes late it mustn't count down.
    @ObservationIgnored private var developEpoch: [UUID: Int] = [:]
    @ObservationIgnored private var developWatchdogs: [UUID: Task<Void, Never>] = [:]
    /// Dedicated escape-hatch queue for recovering a stuck shot if `BakeQueue` is wedged.
    nonisolated private static let recoveryQueue = DispatchQueue(label: "io.github.gravelcycles.pointandshoot.bakeRecovery", qos: .userInitiated)
    private(set) var isLoaded = false
    /// Store New Photos Forever (`CameraSettings.storeForever`): every photo added while it's
    /// on is tagged Keep as it's saved. Photos already in the library keep their countdown.
    /// Set from the setting at launch, on every return to the app and when it's switched.
    var keepsNewPhotos = false

    /// Number of saved alternate edit versions per shot (observed so Viewer/Grid badges stay in sync).
    private(set) var versionCounts: [UUID: Int] = [:]

    @ObservationIgnored private(set) var orderedIDs: [UUID] = []
    @ObservationIgnored private var shotIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var trashIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var orderedIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var dayGroupIndexByID: [UUID: (group: Int, index: Int)] = [:]
    @ObservationIgnored private var recipes: [UUID: EditRecipe] = [:]
    @ObservationIgnored private var versionsCache: [UUID: [EditVersion]] = [:]
    /// Renders queued per shot: "developing" lasts until the last one finishes.
    @ObservationIgnored private var pendingRenders: [UUID: Int] = [:]
    /// Separate byte-bounded caches so full 2048 px previews (~12 MB decoded each) never evict
    /// grid/filmstrip thumbnails or blow past iOS memory limits when swiping through 200+ photos.
    @ObservationIgnored private let thumbCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private let previewCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private let versionThumbCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private let versionPreviewCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private var inFlightImages: [NSString: Task<UIImage?, Never>] = [:]
    @ObservationIgnored private var inFlightVersionPreviews: [NSString: InFlightVersionPreview] = [:]
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    @ObservationIgnored private var prewarmNewestTask: Task<Void, Never>?
    @ObservationIgnored private var versionPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var tryPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?
    nonisolated private static let versionPreviewLimiter = VersionPreviewLimiter(limit: 2)
    /// Serial background queue for shot metadata writes & folder removals so async deletes
    /// and subsequent Undos never race on disk and never block the main thread.
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "shotstore.io", qos: .utility)

    init(root: URL? = nil, documentsRoot: URL? = nil) {
        if let root {
            self.root = root
            self.documentsRoot = documentsRoot ?? root.appendingPathComponent("Files", isDirectory: true)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            var cacheDir = support.appendingPathComponent("Shots", isDirectory: true)
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            // Regenerable caches (preview/thumb/mask) don't need to bloat iPhone iCloud Backup;
            // durable JSON metadata lives in `<documentsRoot>/Library/`.
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? cacheDir.setResourceValues(rv)
            self.root = cacheDir
            self.documentsRoot = documentsRoot ?? LibraryLocation.shared.activeRoot
        }
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        Self.ensureBuckets(in: self.documentsRoot)
        ShotRenderer.registerDocumentsRoot(self.documentsRoot, forCacheRoot: self.root)
        thumbCache.countLimit = 400
        thumbCache.totalCostLimit = 96 * 1024 * 1024
        previewCache.countLimit = 12
        previewCache.totalCostLimit = 150 * 1024 * 1024
        versionThumbCache.countLimit = 400
        versionThumbCache.totalCostLimit = 64 * 1024 * 1024
        versionPreviewCache.countLimit = 16
        versionPreviewCache.totalCostLimit = 128 * 1024 * 1024
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.previewCache.removeAllObjects()
                self.versionPreviewCache.removeAllObjects()
            }
        }
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    nonisolated static let libraryFolderName = "Library"
    nonisolated static let metadataShotsFolderName = "Shots"

    nonisolated static func metadataRoot(in documentsRoot: URL) -> URL {
        documentsRoot.appendingPathComponent(libraryFolderName, isDirectory: true)
    }

    nonisolated static func metadataShotsRoot(in documentsRoot: URL) -> URL {
        metadataRoot(in: documentsRoot).appendingPathComponent(metadataShotsFolderName, isDirectory: true)
    }

    /// Private cache directory for one shot (`preview.jpg`, `thumb.jpg`, `capture.jpg`, `people.mask`,
    /// version previews). Regenerable; excluded from backup.
    func dir(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    /// Durable metadata root inside the visible library folder (`<documentsRoot>/Library/`).
    var metadataRoot: URL { Self.metadataRoot(in: documentsRoot) }
    /// Durable per-shot JSON directory (`<documentsRoot>/Library/Shots/<uuid>/`).
    var metadataShotsRoot: URL { Self.metadataShotsRoot(in: documentsRoot) }
    func metadataDir(_ id: UUID) -> URL { metadataShotsRoot.appendingPathComponent(id.uuidString, isDirectory: true) }

    func bucketDir(_ bucket: Shot.StorageBucket) -> URL {
        documentsRoot.appendingPathComponent(bucket.rawValue, isDirectory: true)
    }
    func originalURL(for shot: Shot) -> URL {
        ShotRenderer.originalURL(for: shot, in: dir(shot.id), documentsRoot: documentsRoot)
    }

    /// Waits for any in-flight RAW develops and metadata I/O to finish before a library
    /// folder move/merge/switch so background renders can't race with moving files.
    func waitUntilIdle(timeoutSeconds: Double = 15) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !developing.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        await flushIO()
        PersistedSettingsStore.flush()
    }

    /// Switches the active library folder (e.g. after choosing or reconnecting a persistent
    /// folder in Files) and reloads the library from it cleanly.
    func switchDocumentsRoot(to newRoot: URL) async {
        await flushIO()
        PersistedSettingsStore.flush()
        cancelPrefetch()
        cancelTryPrefetch()
        for id in developing {
            developEpoch[id] = (developEpoch[id] ?? 0) &+ 1
        }
        for (_, task) in developWatchdogs { task.cancel() }
        developWatchdogs.removeAll()
        for (_, task) in inFlightImages { task.cancel() }
        inFlightImages.removeAll()
        for (_, item) in inFlightVersionPreviews { item.task.cancel() }
        inFlightVersionPreviews.removeAll()
        thumbCache.removeAllObjects()
        previewCache.removeAllObjects()
        versionThumbCache.removeAllObjects()
        versionPreviewCache.removeAllObjects()
        shots = []
        trash = []
        orderedShots = []
        dayGroups = []
        orderedIDs = []
        shotIndexByID = [:]
        trashIndexByID = [:]
        orderedIndexByID = [:]
        dayGroupIndexByID = [:]
        recipes = [:]
        versionsCache = [:]
        versionCounts = [:]
        albums = [Album.favorites()]
        developing = []
        stuckDeveloping = []
        pendingRenders = [:]
        isLoaded = false
        membershipVersion &+= 1

        documentsRoot = newRoot
        Self.ensureBuckets(in: newRoot)
        ShotRenderer.registerDocumentsRoot(newRoot, forCacheRoot: root)
        if self === ShotStore.shared {
            ShotRenderer.documentsRoot = newRoot
        }
        await load()
    }

    /// Creates `Permanent/`, `Temporary/`, `Recently Deleted/`, and `Library/Shots/` inside
    /// `documentsRoot` so the folders are always ready in the Files app or external folder.
    /// `Recently Deleted/` is excluded from iCloud Backup so 30 days of trashed ProRAWs don't
    /// bloat backup storage (moving a file back out automatically restores backup eligibility).
    nonisolated static func ensureBuckets(in documentsRoot: URL, fm: FileManager = .default) {
        for bucket in Shot.StorageBucket.allCases {
            var url = documentsRoot.appendingPathComponent(bucket.rawValue, isDirectory: true)
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
            if bucket == .recentlyDeleted {
                var rv = URLResourceValues()
                rv.isExcludedFromBackup = true
                try? url.setResourceValues(rv)
            }
        }
        try? fm.createDirectory(at: metadataShotsRoot(in: documentsRoot), withIntermediateDirectories: true)
    }

    /// One-time safe migration of durable JSON metadata (`albums.json`, `shot.json`, `recipe.json`,
    /// `versions.json`, `recipe.pre-migration.json`) out of private `Application Support/Shots/`
    /// into `<documentsRoot>/Library/`. Never removes a legacy file until the destination copy is
    /// written and verified.
    nonisolated static func migrateLegacyMetadata(from cacheRoot: URL, to documentsRoot: URL,
                                                  fm: FileManager = .default) -> (shotsMigrated: Int, albumsMigrated: Bool) {
        let metaRoot = metadataRoot(in: documentsRoot)
        let metaShots = metadataShotsRoot(in: documentsRoot)
        try? fm.createDirectory(at: metaShots, withIntermediateDirectories: true)

        var albumsMigrated = false
        let legacyAlbums = cacheRoot.appendingPathComponent(albumsFile)
        let newAlbums = metaRoot.appendingPathComponent(albumsFile)
        if !fm.fileExists(atPath: newAlbums.path), fm.fileExists(atPath: legacyAlbums.path),
           let data = try? Data(contentsOf: legacyAlbums), !data.isEmpty {
            if (try? data.write(to: newAlbums, options: .atomic)) != nil,
               fm.fileExists(atPath: newAlbums.path) {
                try? fm.removeItem(at: legacyAlbums)
                albumsMigrated = true
            }
        }

        let durableFiles = ["shot.json", "recipe.json", "versions.json", FilmMigration.backupName]
        let decoder = JSONDecoder()
        let cacheEntries = (try? fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)) ?? []
        var shotsMigrated = 0
        for legacyDir in cacheEntries {
            guard UUID(uuidString: legacyDir.lastPathComponent) != nil else { continue }
            let legacyRecord = legacyDir.appendingPathComponent("shot.json")
            guard fm.fileExists(atPath: legacyRecord.path) else { continue }
            let dstDir = metaShots.appendingPathComponent(legacyDir.lastPathComponent, isDirectory: true)
            let dstRecord = dstDir.appendingPathComponent("shot.json")
            if fm.fileExists(atPath: dstRecord.path) {
                // Already migrated previously; clean up duplicate legacy JSONs only if destination decodes.
                if let d = try? Data(contentsOf: dstRecord), (try? decoder.decode(Shot.self, from: d)) != nil {
                    for name in durableFiles {
                        try? fm.removeItem(at: legacyDir.appendingPathComponent(name))
                    }
                }
                continue
            }
            guard (try? fm.createDirectory(at: dstDir, withIntermediateDirectories: true)) != nil else { continue }
            var copiedAll = true
            for name in durableFiles {
                let src = legacyDir.appendingPathComponent(name)
                guard fm.fileExists(atPath: src.path) else { continue }
                let dst = dstDir.appendingPathComponent(name)
                do {
                    let data = try Data(contentsOf: src)
                    try data.write(to: dst, options: .atomic)
                } catch {
                    copiedAll = false
                    break
                }
            }
            if copiedAll,
               let verifyData = try? Data(contentsOf: dstRecord),
               (try? decoder.decode(Shot.self, from: verifyData)) != nil {
                for name in durableFiles {
                    try? fm.removeItem(at: legacyDir.appendingPathComponent(name))
                }
                shotsMigrated += 1
            }
        }
        return (shotsMigrated, albumsMigrated)
    }

    private nonisolated static let filenameLock = NSLock()
    nonisolated(unsafe) private static var reservedFilenames: Set<String> = []

    /// Atomically reserves a human-readable filename (`PS_YYYYMMDD_HHMMSS.dng`, or `_2`, `_3`, …
    /// on collision) across all three visible buckets AND all concurrent in-flight writes, so
    /// two same-second captures can never pick the same name or overwrite each other.
    nonisolated static func reserveUniqueVisibleFilename(in documentsRoot: URL, captured: Date,
                                                         fileExtension: String, fm: FileManager = .default) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = f.string(from: captured)
        let extRaw = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let ext = extRaw.isEmpty ? "dng" : extRaw
        let rootKey = documentsRoot.standardizedFileURL.path
        filenameLock.lock()
        defer { filenameLock.unlock() }
        for n in 1...9999 {
            let suffix = n == 1 ? "" : "_\(n)"
            let name = "PS_\(stamp)\(suffix).\(ext)"
            let key = "\(rootKey)/\(name)"
            if reservedFilenames.contains(key) { continue }
            let taken = Shot.StorageBucket.allCases.contains { bucket in
                let url = documentsRoot.appendingPathComponent(bucket.rawValue, isDirectory: true)
                    .appendingPathComponent(name)
                return fm.fileExists(atPath: url.path)
            }
            if !taken {
                reservedFilenames.insert(key)
                return name
            }
        }
        let fallback = "PS_\(UUID().uuidString.prefix(8)).\(ext)"
        reservedFilenames.insert("\(rootKey)/\(fallback)")
        return fallback
    }

    nonisolated static func releaseReservedFilename(_ name: String, in documentsRoot: URL) {
        let key = "\(documentsRoot.standardizedFileURL.path)/\(name)"
        filenameLock.lock()
        reservedFilenames.remove(key)
        filenameLock.unlock()
    }

    /// Resolves a shot's visible original file inside `documentsRoot` (checking `storedPath`
    /// first, then searching all three buckets by filename in case it was moved in Files).
    nonisolated static func resolveVisibleURL(for shot: Shot,
                                              documentsRoot: URL, fm: FileManager = .default) -> URL? {
        guard let rel = shot.storedPath, !rel.isEmpty else { return nil }
        let direct = documentsRoot.appendingPathComponent(rel)
        if fm.fileExists(atPath: direct.path) { return direct }
        let filename = (rel as NSString).lastPathComponent
        for bucket in Shot.StorageBucket.allCases {
            let url = documentsRoot.appendingPathComponent(bucket.rawValue, isDirectory: true)
                .appendingPathComponent(filename)
            if fm.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Reads the latest `storedPath` and `original` from `shot.json` on disk (if present) so
    /// sequential `ioQueue` ops always see the exact post-move / post-collision path written by
    /// the preceding op, never a stale in-memory guess.
    private nonisolated static func latestDiskPath(for shot: Shot, sidecarDir: URL) -> (storedPath: String?, original: String) {
        let url = sidecarDir.appendingPathComponent("shot.json")
        if let data = try? Data(contentsOf: url),
           let disk = try? JSONDecoder().decode(Shot.self, from: data),
           disk.storedPath != nil {
            return (disk.storedPath, disk.original)
        }
        return (shot.storedPath, shot.original)
    }

    /// Checks whether a shot's visible file was manually dragged to a different bucket in the iOS
    /// Files app and reconciles `keep`, `trashedAt`, `restoredAt`, and `storedPath` to match.
    /// Returns the new bucket if a manual move was reconciled, or nil if unchanged.
    nonisolated static func reconcileBucketMove(_ shot: inout Shot, documentsRoot: URL,
                                                now: Date = Date(), fm: FileManager = .default) -> Shot.StorageBucket? {
        guard let rel = shot.storedPath, !rel.isEmpty else { return nil }
        let expected = documentsRoot.appendingPathComponent(rel)
        if fm.fileExists(atPath: expected.path) { return nil }
        let filename = (rel as NSString).lastPathComponent
        for bucket in Shot.StorageBucket.allCases {
            let found = documentsRoot.appendingPathComponent(bucket.rawValue, isDirectory: true)
                .appendingPathComponent(filename)
            if fm.fileExists(atPath: found.path) {
                let wasTrashed = (shot.trashedAt != nil)
                shot.storedPath = "\(bucket.rawValue)/\(filename)"
                shot.original = filename
                switch bucket {
                case .permanent:
                    shot.keep = true
                    shot.trashedAt = nil
                case .temporary:
                    shot.keep = false
                    shot.trashedAt = nil
                    // Restoring an already-expired shot back to Temporary in Files gets a fresh
                    // 30-day window (matching in-app Restore) so the next retention sweep won't
                    // immediately bounce it back to Recently Deleted.
                    if wasTrashed, !ShotRetention.dueForTrash([shot], now: now).isEmpty {
                        shot.restoredAt = now
                    }
                case .recentlyDeleted:
                    shot.trashedAt = shot.trashedAt ?? now
                }
                return bucket
            }
        }
        return nil
    }

    /// Ensures `shot`'s original RAW/HEIF file sits in `documentsRoot/<shot.targetBucket>/`.
    /// Handles both bucket transitions (`Temporary ↔ Permanent ↔ Recently Deleted`) and one-time
    /// migration of legacy shots from `Application Support/Shots/<id>/original.*`.
    /// On failure, `shot.storedPath` and `shot.original` remain pointing to the actual current file.
    @discardableResult
    nonisolated static func moveOriginalToTargetBucket(_ shot: inout Shot,
                                                       sidecarDir: URL, documentsRoot: URL,
                                                       fm: FileManager = .default) -> Bool {
        ensureBuckets(in: documentsRoot, fm: fm)
        let targetBucket = shot.targetBucket
        let targetDir = documentsRoot.appendingPathComponent(targetBucket.rawValue, isDirectory: true)

        // Locate the current file on disk: visible buckets first, then legacy sidecar folder.
        var currentURL = resolveVisibleURL(for: shot, documentsRoot: documentsRoot, fm: fm)
        let fromLegacy: Bool
        if currentURL == nil {
            let legacy = sidecarDir.appendingPathComponent(shot.original)
            if fm.fileExists(atPath: legacy.path) {
                currentURL = legacy
                fromLegacy = true
            } else {
                fromLegacy = false
            }
        } else {
            fromLegacy = false
        }
        guard let sourceURL = currentURL else { return false }

        // Already inside the right bucket? Just make sure `storedPath` and `original` match.
        if sourceURL.deletingLastPathComponent().standardizedFileURL == targetDir.standardizedFileURL {
            let name = sourceURL.lastPathComponent
            let rel = "\(targetBucket.rawValue)/\(name)"
            let changed = (shot.storedPath != rel || shot.original != name)
            shot.storedPath = rel
            shot.original = name
            return changed
        }

        // Choose destination filename: keep existing visible name unless migrating legacy `original.*`
        // or resolving an unexpected collision in the destination folder.
        let ext = (sourceURL.pathExtension.isEmpty ? (shot.original as NSString).pathExtension : sourceURL.pathExtension)
        var reservedName: String?
        defer {
            if let reservedName { releaseReservedFilename(reservedName, in: documentsRoot) }
        }
        var destName: String
        if fromLegacy {
            destName = reserveUniqueVisibleFilename(in: documentsRoot, captured: shot.captured, fileExtension: ext, fm: fm)
            reservedName = destName
        } else {
            destName = sourceURL.lastPathComponent
        }
        var destURL = targetDir.appendingPathComponent(destName)
        if fm.fileExists(atPath: destURL.path) {
            if let old = reservedName { releaseReservedFilename(old, in: documentsRoot) }
            destName = reserveUniqueVisibleFilename(in: documentsRoot, captured: shot.captured, fileExtension: ext, fm: fm)
            reservedName = destName
            destURL = targetDir.appendingPathComponent(destName)
        }

        do {
            try fm.moveItem(at: sourceURL, to: destURL)
            if fromLegacy {
                try? fm.setAttributes([.creationDate: shot.captured, .modificationDate: shot.captured],
                                      ofItemAtPath: destURL.path)
            }
            shot.storedPath = "\(targetBucket.rawValue)/\(destName)"
            shot.original = destName
            return true
        } catch {
            Diag.error(.roll, "couldn't move \(shot.id.uuidString.prefix(8)) to \(targetBucket.rawValue)", error)
            return false
        }
    }

    /// Waits for all queued `ioQueue` file moves, writes, and deletes to complete.
    func flushIO() async {
        await withCheckedContinuation { cont in
            ioQueue.async { cont.resume() }
        }
    }
    func shot(_ id: UUID) -> Shot? {
        if let i = shotIndexByID[id], i < shots.count, shots[i].id == id { return shots[i] }
        if let i = trashIndexByID[id], i < trash.count, trash[i].id == id { return trash[i] }
        return nil
    }
    func shot(forStringID idString: String?) -> Shot? {
        guard let idString, let id = UUID(uuidString: idString) else { return nil }
        return shot(id)
    }
    func shotIndex(_ id: UUID) -> Int? { shotIndexByID[id] }
    func orderedIndex(_ id: UUID) -> Int? { orderedIndexByID[id] }
    func cachedRecipe(for id: UUID) -> EditRecipe? { recipes[id] }
    var newest: Shot? { shots.first }

    /// Rebuilds O(1) lookup tables, `orderedShots`, and `dayGroups` when library membership changes.
    private func rebuildDerived() {
        let start = CACurrentMediaTime()
        var sIdx: [UUID: Int] = Dictionary(minimumCapacity: shots.count)
        for (i, s) in shots.enumerated() { sIdx[s.id] = i }
        shotIndexByID = sIdx

        var tIdx: [UUID: Int] = Dictionary(minimumCapacity: trash.count)
        for (i, s) in trash.enumerated() { tIdx[s.id] = i }
        trashIndexByID = tIdx

        let ordered = Array(shots.reversed())
        orderedShots = ordered

        var oIDs: [UUID] = []
        oIDs.reserveCapacity(ordered.count)
        var oIdx: [UUID: Int] = Dictionary(minimumCapacity: ordered.count)
        let cal = Calendar.current
        var groups: [DayGroup] = []
        var gIdx: [UUID: (group: Int, index: Int)] = Dictionary(minimumCapacity: ordered.count)
        for (i, s) in ordered.enumerated() {
            oIDs.append(s.id)
            oIdx[s.id] = i
            let day = cal.startOfDay(for: s.captured)
            if groups.last?.day == day {
                let gi = groups.count - 1
                let si = groups[gi].shots.count
                groups[gi].shots.append(s)
                gIdx[s.id] = (gi, si)
            } else {
                let gi = groups.count
                groups.append(DayGroup(day: day, shots: [s]))
                gIdx[s.id] = (gi, 0)
            }
        }
        orderedIDs = oIDs
        orderedIndexByID = oIdx
        dayGroups = groups
        dayGroupIndexByID = gIdx
        membershipVersion &+= 1

        let ms = (CACurrentMediaTime() - start) * 1000
        if ms >= 15 {
            Diag.log(.perf, String(format: "library index (%d shots, %d days) in %.1f ms", shots.count, groups.count, ms))
        }
    }

    /// Propagates a single live shot's in-place metadata update (`revision`, `keep`, `exportedAt`)
    /// to `orderedShots` and `dayGroups` in O(1) without recomputing calendar days or bumping
    /// `membershipVersion`.
    private func syncUpdatedLiveShot(_ shot: Shot) {
        if let oi = orderedIndexByID[shot.id], oi < orderedShots.count, orderedShots[oi].id == shot.id {
            orderedShots[oi] = shot
        }
        if let loc = dayGroupIndexByID[shot.id],
           loc.group < dayGroups.count,
           loc.index < dayGroups[loc.group].shots.count,
           dayGroups[loc.group].shots[loc.index].id == shot.id {
            dayGroups[loc.group].shots[loc.index] = shot
        }
    }

    // MARK: Loading

    private struct DiskLoadResult: Sendable {
        var shots: [Shot]
        var recipes: [UUID: EditRecipe]
        var versions: [UUID: [EditVersion]]
        var albums: [Album]
        var missingPreviewIDs: Set<UUID>
        var redevelopIDs: Set<UUID>
        var logs: [(Diag.Area, String)]
        var errors: [(Diag.Area, String, Error)]
        var scanMs: Double
        var recipeMs: Double
        var settledCount: Int
        var migratedCount: Int
    }

    /// Reads every shot's record, recipe, and preview status off the main thread, settling
    /// older film exposures and migrating older film engines in the same background pass.
    /// Shots whose preview never finished (the app quit mid-render) are developed again.
    func load() async {
        let totalStart = CACurrentMediaTime()
        let cacheRoot = self.root
        let documentsRoot = self.documentsRoot
        let metaRoot = Self.metadataRoot(in: documentsRoot)
        let metaShotsRoot = Self.metadataShotsRoot(in: documentsRoot)
        let result = await Task.detached(priority: .userInitiated) { () -> DiskLoadResult in
            let fm = FileManager.default
            Self.ensureBuckets(in: documentsRoot, fm: fm)
            let migratedLegacy = Self.migrateLegacyMetadata(from: cacheRoot, to: documentsRoot, fm: fm)
            let scanStart = CACurrentMediaTime()
            let dirs = (try? fm.contentsOfDirectory(at: metaShotsRoot, includingPropertiesForKeys: nil)) ?? []

            // Parallelize per-shot disk I/O + JSON decoding across CPU cores so cold launch
            // scales with hardware instead of stalling 1+ s serially on 300+ shots.
            final class ChunkResult: @unchecked Sendable {
                var shots: [Shot] = []
                var recipes: [(UUID, EditRecipe)] = []
                var versions: [(UUID, [EditVersion])] = []
                var missingPreview: [UUID] = []
                var redevelop: [UUID] = []
                var logs: [(Diag.Area, String)] = []
                var errors: [(Diag.Area, String, Error)] = []
                var settledCount = 0
                var migratedCount = 0
                var scanMs: Double = 0
                var recipeMs: Double = 0
            }

            let workerCount = min(max(1, ProcessInfo.processInfo.activeProcessorCount), max(1, (dirs.count + 15) / 16))
            let chunks = (0..<workerCount).map { _ in ChunkResult() }
            let chunkSize = max(1, (dirs.count + workerCount - 1) / workerCount)

            DispatchQueue.concurrentPerform(iterations: workerCount) { wi in
                let lo = wi * chunkSize
                let hi = min(dirs.count, lo + chunkSize)
                guard lo < hi else { return }
                let out = chunks[wi]
                let localFM = FileManager()
                let decoder = JSONDecoder()
                let encoder = JSONEncoder()
                out.shots.reserveCapacity(hi - lo)

                let tScan = CACurrentMediaTime()
                for idx in lo..<hi {
                    let metaDir = dirs[idx]
                    let recordURL = metaDir.appendingPathComponent("shot.json")
                    guard let data = try? Data(contentsOf: recordURL),
                          var shot = try? decoder.decode(Shot.self, from: data) else { continue }
                    let cacheDir = cacheRoot.appendingPathComponent(shot.id.uuidString, isDirectory: true)
                    // 1) One-time migration: move legacy originals out of Application Support/Shots/<id>/
                    //    into the visible Files-app folders (Permanent / Temporary / Recently Deleted).
                    // 2) Reconcile if the user manually dragged a file between those folders in Files.
                    var recordChanged = false
                    var migratedLegacyFrom: (source: URL, originalShot: Shot)?
                    if let bucket = Self.reconcileBucketMove(&shot, documentsRoot: documentsRoot, fm: localFM) {
                        recordChanged = true
                        out.logs.append((.roll, "reconciled \(shot.id.uuidString.prefix(8)) moved to \(bucket.rawValue) in Files"))
                    } else if shot.storedPath == nil, localFM.fileExists(atPath: cacheDir.appendingPathComponent(shot.original).path) {
                        let priorShot = shot
                        let legacyURL = cacheDir.appendingPathComponent(shot.original)
                        if Self.moveOriginalToTargetBucket(&shot, sidecarDir: cacheDir, documentsRoot: documentsRoot, fm: localFM) {
                            recordChanged = true
                            migratedLegacyFrom = (legacyURL, priorShot)
                            out.logs.append((.roll, "migrated \(shot.id.uuidString.prefix(8)) to \(shot.storedPath ?? shot.targetBucket.rawValue)"))
                        }
                    }
                    if recordChanged {
                        do { try encoder.encode(shot).write(to: recordURL, options: .atomic) } catch {
                            if let rollback = migratedLegacyFrom, let rel = shot.storedPath {
                                let movedURL = documentsRoot.appendingPathComponent(rel)
                                try? localFM.moveItem(at: movedURL, to: rollback.source)
                                shot = rollback.originalShot
                            }
                            out.errors.append((.roll, "couldn't update storage path of \(shot.id.uuidString.prefix(8))", error))
                        }
                    }
                    out.shots.append(shot)
                    if shot.trashedAt == nil, !localFM.fileExists(atPath: cacheDir.appendingPathComponent("preview.jpg").path) {
                        out.missingPreview.append(shot.id)
                    }
                }
                out.scanMs = (CACurrentMediaTime() - tScan) * 1000

                let tRecipe = CACurrentMediaTime()
                out.recipes.reserveCapacity(out.shots.count)
                for shot in out.shots {
                    let metaDir = metaShotsRoot.appendingPathComponent(shot.id.uuidString, isDirectory: true)
                    let recipeURL = metaDir.appendingPathComponent("recipe.json")
                    var r = (try? Data(contentsOf: recipeURL)).flatMap(EditRecipe.decodeSaved) ?? EditRecipe()

                    // Film shots still on an earlier build's automatic develop exposure (#42's +1.86,
                    // #52's Bayer +0.54) move to the natural one for their scene and RAW type, once.
                    if shot.isRAW {
                        let settled = r.withFilmDevelopExposure(for: shot)
                        if settled != r {
                            do {
                                try encoder.encode(settled).write(to: recipeURL, options: .atomic)
                                out.logs.append((.bake, "film exposure of \(shot.kind.rawValue) shot \(shot.id.uuidString.prefix(8)) (EV100 \(shot.ev100.map { String(format: "%.1f", $0) } ?? "?")): "
                                                 + String(format: "%@ → %+.2f EV", r.rawFilmExposure.map { String(format: "%+.2f", $0) } ?? "none",
                                                          settled.rawFilmExposure ?? 0)))
                                r = settled
                                out.settledCount += 1
                                if shot.trashedAt == nil { out.redevelop.append(shot.id) }
                            } catch {
                                out.errors.append((.editor, "couldn't settle the film exposure of \(shot.id.uuidString.prefix(8))", error))
                            }
                        }
                    }

                    // Film grades made with older film math move to the current engine once.
                    let migrated = FilmMigration.migrate(r, developsFromRAW: shot.isRAW && r.useRAW)
                    if migrated.changed {
                        let backup = metaDir.appendingPathComponent(FilmMigration.backupName)
                        do {
                            if !localFM.fileExists(atPath: backup.path) {
                                try encoder.encode(r).write(to: backup, options: .atomic)
                            }
                            try encoder.encode(migrated.recipe).write(to: recipeURL, options: .atomic)
                            var sameSliders = migrated.recipe
                            sameSliders.film?.engine = r.film?.engine
                            out.logs.append((.editor, "grade \(shot.id.uuidString.prefix(8)) moved from film engine \(r.film?.renderEngine ?? 1) to \(FilmRecipe.currentEngine)"
                                             + String(format: " (grey-scale fit error %.3f): ", migrated.toneError) + migrated.recipe.developSummary))
                            if sameSliders != r, shot.trashedAt == nil { out.redevelop.append(shot.id) }
                            r = migrated.recipe
                            out.migratedCount += 1
                        } catch {
                            out.errors.append((.editor, "couldn't move the grade of \(shot.id.uuidString.prefix(8)) to film engine \(FilmRecipe.currentEngine)", error))
                        }
                    }

                    out.recipes.append((shot.id, r))
                    let versionsURL = metaDir.appendingPathComponent("versions.json")
                    if localFM.fileExists(atPath: versionsURL.path),
                       let vData = try? Data(contentsOf: versionsURL) {
                        let list = EditVersion.decodeList(vData)
                        if !list.isEmpty { out.versions.append((shot.id, list)) }
                    }
                }
                out.recipeMs = (CACurrentMediaTime() - tRecipe) * 1000
            }

            var loaded: [Shot] = []
            loaded.reserveCapacity(dirs.count)
            var loadedRecipes: [UUID: EditRecipe] = Dictionary(minimumCapacity: dirs.count)
            var loadedVersions: [UUID: [EditVersion]] = [:]
            var missingPreview: Set<UUID> = []
            var redevelop: Set<UUID> = []
            var logs: [(Diag.Area, String)] = []
            var errors: [(Diag.Area, String, Error)] = []
            if migratedLegacy.shotsMigrated > 0 || migratedLegacy.albumsMigrated {
                logs.append((.roll, "migrated metadata to Library/: \(migratedLegacy.shotsMigrated) shot(s)\(migratedLegacy.albumsMigrated ? ", albums.json" : "")"))
            }
            var settledCount = 0
            var migratedCount = 0
            var maxScanMs: Double = 0
            var maxRecipeMs: Double = 0
            for c in chunks {
                loaded.append(contentsOf: c.shots)
                for (id, r) in c.recipes { loadedRecipes[id] = r }
                for (id, v) in c.versions { loadedVersions[id] = v }
                missingPreview.formUnion(c.missingPreview)
                redevelop.formUnion(c.redevelop)
                logs.append(contentsOf: c.logs)
                errors.append(contentsOf: c.errors)
                settledCount += c.settledCount
                migratedCount += c.migratedCount
                maxScanMs = max(maxScanMs, c.scanMs)
                maxRecipeMs = max(maxRecipeMs, c.recipeMs)
            }
            let wallMs = (CACurrentMediaTime() - scanStart) * 1000
            let scanMs = min(wallMs, maxScanMs)
            let recipeMs = min(wallMs, maxRecipeMs)

            return DiskLoadResult(
                shots: loaded,
                recipes: loadedRecipes,
                versions: loadedVersions,
                albums: Self.readAlbums(at: metaRoot.appendingPathComponent(Self.albumsFile)),
                missingPreviewIDs: missingPreview,
                redevelopIDs: redevelop,
                logs: logs,
                errors: errors,
                scanMs: scanMs,
                recipeMs: recipeMs,
                settledCount: settledCount,
                migratedCount: migratedCount
            )
        }.value

        let mainStart = CACurrentMediaTime()
        // Merge, don't replace: a shot added (a capture, a Lock Screen import) while the
        // folder was being read is newer than what's on disk, and must neither vanish nor
        // appear twice.
        var byID: [UUID: Shot] = Dictionary(minimumCapacity: result.shots.count + shots.count + trash.count)
        for shot in result.shots { byID[shot.id] = shot }
        for shot in shots + trash { byID[shot.id] = shot }
        for (id, recipe) in result.recipes where recipes[id] == nil {
            recipes[id] = recipe
        }
        // Pre-seed empty version lists too so `versions(for:)` never hits disk on `@MainActor`.
        for shot in result.shots where versionsCache[shot.id] == nil {
            if let list = result.versions[shot.id] {
                versionsCache[shot.id] = list
                versionCounts[shot.id] = list.count
            } else {
                versionsCache[shot.id] = []
            }
        }
        let all = Array(byID.values)
        shots = all.filter { $0.trashedAt == nil }.sorted { $0.captured > $1.captured }
        trash = all.filter { $0.trashedAt != nil }.sorted { $0.trashedAt! > $1.trashedAt! }
        rebuildDerived()
        albums = result.albums
        isLoaded = true
        for (area, msg) in result.logs { Diag.log(area, msg) }
        for (area, msg, err) in result.errors { Diag.error(area, msg, err) }
        Diag.log(.roll, "library: \(shots.count) photos, \(trash.count) in trash")
        let known = Set(all.map(\.id))
        Task.detached(priority: .utility) {
            Self.sweepOrphans(in: metaShotsRoot, keeping: known)
            Self.sweepOrphans(in: cacheRoot, keeping: known)
        }
        // Develop missing/migrated previews newest-first so the photos shown first in the
        // viewer and grid render immediately after a reinstall or folder reconnect.
        let toDevelop = result.missingPreviewIDs.union(result.redevelopIDs)
        for shot in shots where toDevelop.contains(shot.id) && !developing.contains(shot.id) {
            develop(shot.id)
        }
        prewarmNewestPreview()
        let mainMs = (CACurrentMediaTime() - mainStart) * 1000
        let totalMs = (CACurrentMediaTime() - totalStart) * 1000
        let mem = Diag.memoryFootprintMB().map { ", mem \($0) MB" } ?? ""
        Diag.log(.perf, String(format: "load: %d shots, %d trash in %.1f ms (scan %.1f ms, recipes %.1f ms, main %.1f ms, settled %d, migrated %d, develop %d%@)",
                               shots.count, trash.count, totalMs, result.scanMs, result.recipeMs, mainMs,
                               result.settledCount, result.migratedCount, toDevelop.count, mem))
    }

    /// Undoes the film-engine migration: every shot with a backup gets its grade from before
    /// the update back (and re-renders), and migration is switched off so it isn't redone.
    /// Returns how many grades were restored.
    @discardableResult
    func restorePreMigrationGrades() -> Int {
        UserDefaults.standard.set(false, forKey: FilmMigration.enabledKey)
        var restored = 0
        for shot in shots + trash {
            let metaDir = metadataDir(shot.id)
            let backup = metaDir.appendingPathComponent(FilmMigration.backupName)
            guard let data = try? Data(contentsOf: backup), let r = EditRecipe.decodeSaved(data) else { continue }
            let url = metaDir.appendingPathComponent("recipe.json")
            do {
                try data.write(to: url, options: .atomic)
                try FileManager.default.removeItem(at: backup)
            } catch {
                Diag.error(.editor, "couldn't restore the grade of \(shot.id.uuidString.prefix(8))", error)
                continue
            }
            recipes[shot.id] = r
            restored += 1
            if shots.contains(where: { $0.id == shot.id }) { develop(shot.id) }
        }
        Diag.log(.editor, "restored \(restored) grades from before the film-engine update; migration off")
        return restored
    }

    /// How many shots have a grade backed up from before the film-engine update.
    func preMigrationBackupCount() -> Int {
        (shots + trash).filter {
            FileManager.default.fileExists(atPath: metadataDir($0.id).appendingPathComponent(FilmMigration.backupName).path)
        }.count
    }

    /// Back in the foreground: shots whose graded preview never got rendered (the app was
    /// backgrounded mid-render, where the GPU isn't available) are developed again.
    /// File checks run off the main thread so returning to the app with 200+ photos never stalls UI.
    func redevelopMissing() {
        guard isLoaded else { return }
        let candidates: [(UUID, URL)] = shots.compactMap { shot in
            guard !developing.contains(shot.id) else { return nil }
            return (shot.id, dir(shot.id).appendingPathComponent("preview.jpg"))
        }
        guard !candidates.isEmpty else { return }
        Task {
            let missing = await Task.detached(priority: .utility) { () -> [UUID] in
                let fm = FileManager.default
                return candidates.compactMap { id, url in
                    fm.fileExists(atPath: url.path) ? nil : id
                }
            }.value
            for id in missing where shotIndexByID[id] != nil && !developing.contains(id) {
                develop(id)
            }
        }
    }

    /// Folders with no readable record that are over an hour old: a capture that failed
    /// mid-write. Removed so their DNGs don't fill the phone unseen.
    private nonisolated static func sweepOrphans(in root: URL, keeping ids: Set<UUID>) {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for dir in dirs {
            guard let id = UUID(uuidString: dir.lastPathComponent), !ids.contains(id) else { continue }
            // Only folders that never got a record. One whose record exists but didn't
            // decode (a future format, a read error) is left alone: never delete a real shot.
            if fm.fileExists(atPath: dir.appendingPathComponent("shot.json").path) { continue }
            let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            if Date().timeIntervalSince(modified) > 3600 {
                try? fm.removeItem(at: dir)
                Diag.error(.roll, "removed an incomplete shot folder \(id.uuidString.prefix(8))")
            }
        }
    }

    /// Checks whether the user manually dragged any tracked RAW between `Permanent/`,
    /// `Temporary/`, and `Recently Deleted/` in the iOS Files app while Point & Shoot was
    /// suspended. Runs on `ioQueue` so any in-flight async moves finish first, and MUST run
    /// before `applyRetention` on foreground return so a manual move to `Permanent/` is never
    /// overridden by a stale 30-day sweep.
    func reconcileFilesAppChanges(now: Date = Date()) async {
        guard isLoaded else { return }
        let snapshot = (shots + trash).map { (shot: $0, metadataDir: metadataDir($0.id)) }
        guard !snapshot.isEmpty else { return }
        let documentsRoot = self.documentsRoot
        let reconciled: [(before: Shot, after: Shot)] = await withCheckedContinuation { cont in
            ioQueue.async {
                let fm = FileManager.default
                let encoder = JSONEncoder()
                var changed: [(Shot, Shot)] = []
                for item in snapshot {
                    let latest = Self.latestDiskPath(for: item.shot, sidecarDir: item.metadataDir)
                    var s = item.shot
                    s.storedPath = latest.storedPath
                    s.original = latest.original
                    if let bucket = Self.reconcileBucketMove(&s, documentsRoot: documentsRoot, now: now, fm: fm) {
                        let url = item.metadataDir.appendingPathComponent("shot.json")
                        if let data = try? encoder.encode(s) {
                            try? data.write(to: url, options: .atomic)
                        }
                        Diag.log(.roll, "reconciled \(s.id.uuidString.prefix(8)) moved to \(bucket.rawValue) in Files")
                        changed.append((item.shot, s))
                    }
                }
                cont.resume(returning: changed)
            }
        }
        guard !reconciled.isEmpty else { return }
        var byID: [UUID: Shot] = Dictionary(minimumCapacity: shots.count + trash.count)
        for s in shots + trash { byID[s.id] = s }
        var appliedAny = false
        for (before, after) in reconciled {
            guard var current = byID[after.id] else { continue }
            // Only apply if the user didn't simultaneously mutate Keep/Trash in-app while reconciling.
            guard current.keep == before.keep && current.trashedAt == before.trashedAt else { continue }
            // Merge ONLY storage/bucket fields so concurrent revision/exportedAt updates aren't lost.
            current.storedPath = after.storedPath
            current.original = after.original
            current.keep = after.keep
            current.trashedAt = after.trashedAt
            current.restoredAt = after.restoredAt
            byID[after.id] = current
            appliedAny = true
        }
        guard appliedAny else { return }
        let all = Array(byID.values)
        shots = all.filter { $0.trashedAt == nil }.sorted { $0.captured > $1.captured }
        trash = all.filter { $0.trashedAt != nil }.sorted { $0.trashedAt! > $1.trashedAt! }
        rebuildDerived()
    }

    // MARK: Adding

    /// Stores a capture (or import) and starts rendering its graded preview. Returns as soon
    /// as the files are written: the shot shows (with the camera's preview) right away.
    @discardableResult
    func add(original: Data, fileExtension: String, kind: Shot.Kind, capturePreview: Data?,
             recipe: EditRecipe, captured: Date = Date(),
             id: UUID = UUID(), keep: Bool? = nil, exposureCheck: RawExposureCheck? = nil,
             group: (id: UUID, zoom: Double)? = nil,
             // An archived photo from the retired Stacked RAW: kept so it develops the same.
             stackUnderexposure: Double? = nil, shadowBiasStops: Double? = nil) async throws -> Shot {
        var shot = Shot(id: id, captured: captured, kind: kind, original: "original.\(fileExtension)")
        shot.added = Date()
        shot.keep = keep ?? keepsNewPhotos
        shot.rawClipped = exposureCheck?.clipped
        shot.rawStopsUnder = exposureCheck?.medianStopsUnder
        shot.stackUnderexposure = stackUnderexposure
        shot.shadowBiasStops = shadowBiasStops
        shot.groupID = group?.id
        shot.groupZoom = group?.zoom
        // A grade made with older film math (an imported archive, a Default Grade) moves to
        // today's, looking the same (`FilmMigration`).
        let recipe = FilmMigration.migrate(recipe, developsFromRAW: kind != .processed && recipe.useRAW).recipe
        let cacheDir = self.dir(id)
        let metaDir = self.metadataDir(id)
        let documentsRoot = self.documentsRoot
        let initialRecord = shot
        let record = try await Task.detached(priority: .userInitiated) { () -> Shot in
            var record = initialRecord
            // Parsing a 25–75 MB DNG's EXIF/GPS properties stays off the main thread.
            record.readMetadata(from: original)
            let fm = FileManager.default
            Self.ensureBuckets(in: documentsRoot, fm: fm)
            let filename = Self.reserveUniqueVisibleFilename(in: documentsRoot, captured: record.captured,
                                                             fileExtension: fileExtension, fm: fm)
            defer { Self.releaseReservedFilename(filename, in: documentsRoot) }
            let relPath = "\(record.targetBucket.rawValue)/\(filename)"
            let visibleURL = documentsRoot.appendingPathComponent(relPath)
            record.original = filename
            record.storedPath = relPath
            var wroteVisible = false
            do {
                // O_CREAT | O_EXCL: kernel refuses to overwrite any existing RAW even under races.
                try original.write(to: visibleURL, options: .withoutOverwriting)
                wroteVisible = true
                try? fm.setAttributes([.creationDate: record.captured, .modificationDate: record.captured],
                                      ofItemAtPath: visibleURL.path)
                try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: metaDir, withIntermediateDirectories: true)
                // The camera's quick preview; for a RAW without one (Lock Screen, imports) the
                // DNG's own embedded preview, so there's always an image and a brightness
                // reference for film looks.
                if let preview = capturePreview ?? (record.isRAW ? ShotRenderer.embeddedPreview(of: original) : nil) {
                    try preview.write(to: cacheDir.appendingPathComponent("capture.jpg"))
                }
                try JSONEncoder().encode(recipe).write(to: metaDir.appendingPathComponent("recipe.json"))
                // Last and atomic: a folder is only a shot once its record is complete.
                try JSONEncoder().encode(record).write(to: metaDir.appendingPathComponent("shot.json"), options: .atomic)
            } catch {
                // Only delete `visibleURL` if THIS call created it — never delete a pre-existing file!
                if wroteVisible { try? fm.removeItem(at: visibleURL) }
                try? fm.removeItem(at: cacheDir)
                try? fm.removeItem(at: metaDir)
                throw error
            }
            return record
        }.value
        recipes[id] = recipe
        shots.removeAll { $0.id == id }
        trash.removeAll { $0.id == id }
        shots.insert(record, at: 0)
        shots.sort { $0.captured > $1.captured }
        rebuildDerived()
        Diag.log(.save, "stored \(id.uuidString.prefix(8)) \(kind.rawValue) \(original.count / 1024) KB")
        develop(id)
        return record
    }

    // MARK: Grades

    func recipe(for id: UUID) -> EditRecipe {
        if let r = recipes[id] { return r }
        let url = metadataDir(id).appendingPathComponent("recipe.json")
        let r = (try? Data(contentsOf: url)).flatMap(EditRecipe.decodeSaved) ?? EditRecipe()
        recipes[id] = r
        return r
    }

    /// Saves a new grade and re-renders the shot's preview and thumbnail. False if it
    /// couldn't be written (the editor says so instead of "Saved").
    @discardableResult
    func setRecipe(_ recipe: EditRecipe, for id: UUID) -> Bool {
        var r = recipe
        r.freezeFilmTuning()
        // A film grade develops its RAW at the fixed exposure for its RAW type (picking a
        // look leaves it to the photo), the same as the editor showed.
        if let shot = shot(id) {
            r = r.withFilmDevelopExposure(for: shot)
            // A pasted grade from older film math moves to today's, looking the same.
            r = FilmMigration.migrate(r, developsFromRAW: shot.isRAW && r.useRAW).recipe
        }
        let metaDir = metadataDir(id)
        let url = metaDir.appendingPathComponent("recipe.json")
        do {
            try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
            try JSONEncoder().encode(r).write(to: url, options: .atomic)
        } catch {
            Diag.error(.editor, "couldn't save the grade of \(id.uuidString.prefix(8))", error)
            return false
        }
        recipes[id] = r
        Diag.log(.editor, "grade stored \(id.uuidString.prefix(8)) (\(shot(id)?.kind.rawValue ?? "?")): \(r.developSummary)")
        // Settle the RAW develop too (a shot edited before its first develop finished needs
        // its noise reduction). Brightness is never changed: it comes from the grade.
        develop(id)
        return true
    }

    // MARK: Edit Versions

    private func versionsURL(for id: UUID) -> URL {
        metadataDir(id).appendingPathComponent("versions.json")
    }

    private func normalizedRecipe(_ recipe: EditRecipe, for id: UUID) -> EditRecipe {
        var r = recipe
        r.freezeFilmTuning()
        if let shot = shot(id) {
            r = r.withFilmDevelopExposure(for: shot)
            r = FilmMigration.migrate(r, developsFromRAW: shot.isRAW && r.useRAW).recipe
        }
        return r
    }

    /// All saved alternate edit versions for a shot (excluding its main grade).
    func versions(for id: UUID) -> [EditVersion] {
        if let cached = versionsCache[id] { return cached }
        let url = versionsURL(for: id)
        let loaded = (try? Data(contentsOf: url)).map(EditVersion.decodeList) ?? []
        versionsCache[id] = loaded
        if loaded.isEmpty {
            versionCounts.removeValue(forKey: id)
        } else {
            versionCounts[id] = loaded.count
        }
        return loaded
    }

    @discardableResult
    private func persistVersions(_ list: [EditVersion], for id: UUID) -> Bool {
        let url = versionsURL(for: id)
        let shotDir = dir(id)
        if list.isEmpty {
            try? FileManager.default.removeItem(at: url)
            versionsCache[id] = []
            versionCounts.removeValue(forKey: id)
            ioQueue.async {
                Self.pruneVersionCache(in: shotDir, keepingPrefixes: [])
            }
            return true
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try EditVersion.encodeList(list).write(to: url, options: .atomic)
        } catch {
            Diag.error(.editor, "couldn't save versions of \(id.uuidString.prefix(8))", error)
            return false
        }
        versionsCache[id] = list
        versionCounts[id] = list.count
        let validPrefixes = Set(list.map { "\($0.id.uuidString)-r\($0.revision)-" })
        ioQueue.async {
            Self.pruneVersionCache(in: shotDir, keepingPrefixes: validPrefixes)
        }
        return true
    }

    /// Saves a new alternate edit version for `id`, sharing its RAW original.
    @discardableResult
    func addVersion(for id: UUID, recipe: EditRecipe, name: String? = nil) -> EditVersion? {
        guard shot(id) != nil else { return nil }
        var list = versions(for: id)
        let normalized = normalizedRecipe(recipe, for: id)
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (trimmed?.isEmpty == false ? trimmed! : nil)
            ?? EditVersion.defaultName(for: normalized, existingNames: list.map(\.name))
        let version = EditVersion(name: finalName, recipe: normalized)
        list.append(version)
        guard persistVersions(list, for: id) else { return nil }
        Diag.log(.editor, "version added \(id.uuidString.prefix(8)) “\(version.name)”: \(normalized.developSummary)")
        return version
    }

    /// Updates an existing alternate version's recipe and/or name (bumping its revision).
    @discardableResult
    func updateVersion(_ versionID: UUID, for id: UUID, recipe: EditRecipe? = nil, name: String? = nil) -> EditVersion? {
        var list = versions(for: id)
        guard let idx = list.firstIndex(where: { $0.id == versionID }) else { return nil }
        if let recipe {
            list[idx].recipe = normalizedRecipe(recipe, for: id)
            list[idx].revision &+= 1
        }
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { list[idx].name = trimmed }
        }
        guard persistVersions(list, for: id) else { return nil }
        return list[idx]
    }

    /// Deletes an alternate edit version and returns it (for Undo).
    @discardableResult
    func deleteVersion(_ versionID: UUID, for id: UUID) -> EditVersion? {
        var list = versions(for: id)
        guard let idx = list.firstIndex(where: { $0.id == versionID }) else { return nil }
        let removed = list.remove(at: idx)
        guard persistVersions(list, for: id) else { return nil }
        Diag.log(.editor, "version deleted \(id.uuidString.prefix(8)) “\(removed.name)”")
        return removed
    }

    /// Restores a previously deleted alternate version (for Undo).
    func restoreVersion(_ version: EditVersion, for id: UUID) {
        guard shot(id) != nil else { return }
        var list = versions(for: id)
        guard !list.contains(where: { $0.id == version.id }) else { return }
        list.append(version)
        list.sort { $0.created < $1.created }
        _ = persistVersions(list, for: id)
    }

    /// Promotes an alternate version to become the shot's Main grade, preserving the previous
    /// Main grade in that version's slot so nothing is lost.
    @discardableResult
    func promoteVersionToMain(_ versionID: UUID, for id: UUID) -> Bool {
        var list = versions(for: id)
        guard let idx = list.firstIndex(where: { $0.id == versionID }) else { return false }
        let previousMain = recipe(for: id)
        let promoted = list[idx].recipe
        let otherNames = list.enumerated().compactMap { $0.offset == idx ? nil : $0.element.name }
        let archivedName = EditVersion.defaultName(for: previousMain, existingNames: otherNames)
        guard setRecipe(promoted, for: id) else { return false }
        list[idx] = EditVersion(id: list[idx].id, name: archivedName, recipe: previousMain,
                                created: list[idx].created, revision: list[idx].revision &+ 1)
        guard persistVersions(list, for: id) else { return false }
        Diag.log(.editor, "promoted version \(versionID.uuidString.prefix(8)) to main for \(id.uuidString.prefix(8))")
        return true
    }

    // MARK: Favorites & albums

    /// Hearts photos (into Favorites) or takes the heart off. Hearting also keeps them:
    /// a favorite is never moved to the Trash by the 30-day sweep. Taking it off keeps Keep.
    func setFavorite(_ on: Bool, for ids: [UUID]) {
        let changing = ids.filter { shot($0).map { $0.favorite != on } ?? false }
        guard !changing.isEmpty else { return }
        let documentsRoot = self.documentsRoot
        var updatedShots = shots
        var updatedTrash = trash
        var mutations: [BucketMutation] = []
        mutations.reserveCapacity(changing.count)
        var liveChanged: [Shot] = []
        var trashChanged = false
        for id in changing {
            if let i = shotIndexByID[id], i < updatedShots.count, updatedShots[i].id == id {
                updatedShots[i].favorite = on
                if on { updatedShots[i].keep = true }
                liveChanged.append(updatedShots[i])
                mutations.append(BucketMutation(shot: updatedShots[i], metadataDir: metadataDir(id), cacheDir: dir(id)))
            } else if let i = trashIndexByID[id], i < updatedTrash.count, updatedTrash[i].id == id {
                updatedTrash[i].favorite = on
                if on { updatedTrash[i].keep = true }
                trashChanged = true
                mutations.append(BucketMutation(shot: updatedTrash[i], metadataDir: metadataDir(id), cacheDir: dir(id)))
            }
        }
        if !liveChanged.isEmpty {
            shots = updatedShots
            for s in liveChanged { syncUpdatedLiveShot(s) }
        }
        if trashChanged { trash = updatedTrash }
        if !mutations.isEmpty {
            ioQueue.async { [weak self] in
                let synced = Self.executeBucketMutations(mutations, documentsRoot: documentsRoot)
                Task { @MainActor [weak self] in
                    self?.applySyncedStoragePaths(synced)
                }
            }
        }
        Diag.log(.roll, "\(on ? "favorite" : "unfavorite") \(changing.count)")
    }

    /// In-app albums, Favorites first, with their tries (`albums.json` next to the shots).
    private(set) var albums: [Album] = [Album.favorites()]

    nonisolated static let albumsFile = "albums.json"

    nonisolated static func readAlbums(at url: URL) -> [Album] {
        var list = (try? Data(contentsOf: url)).map(AlbumCodec.decode) ?? []
        if let i = list.firstIndex(where: \.isFavorites) {
            let favorites = list.remove(at: i)
            list.insert(favorites, at: 0)
        } else {
            list.insert(.favorites(), at: 0)
        }
        return list
    }

    private func saveAlbums() {
        let metaRoot = self.metadataRoot
        let url = metaRoot.appendingPathComponent(Self.albumsFile)
        let data: Data
        do { data = try AlbumCodec.encode(albums) } catch {
            Diag.error(.roll, "couldn't encode albums", error)
            return
        }
        ioQueue.async {
            do {
                try FileManager.default.createDirectory(at: metaRoot, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                Diag.error(.roll, "couldn't save albums", error)
            }
        }
    }

    /// Merges imported albums & tries (e.g. from a `ShotArchive` ZIP) without overwriting
    /// existing albums or tries.
    func mergeAlbums(_ incoming: [Album]) {
        guard !incoming.isEmpty else { return }
        let merged = LibraryTransfer.mergeAlbums(existing: albums, incoming: incoming)
        guard merged != albums else { return }
        albums = merged
        saveAlbums()
    }

    func album(_ id: UUID) -> Album? { albums.first { $0.id == id } }

    private func updateAlbum(_ id: UUID, _ change: (inout Album) -> Void) {
        guard let i = albums.firstIndex(where: { $0.id == id }) else { return }
        change(&albums[i])
        saveAlbums()
    }

    /// Number of live (non-trashed) photos in `album`, without sorting or allocating `[Shot]`.
    func memberCount(of album: Album) -> Int {
        if album.isFavorites {
            return shots.reduce(0) { $0 + ($1.favorite ? 1 : 0) }
        }
        var n = 0
        for id in album.shotIDs {
            if let i = shotIndexByID[id], i < shots.count, shots[i].id == id { n += 1 }
        }
        return n
    }

    /// An album's photos that are in the library (not in the Trash), oldest first like the grid.
    func members(of album: Album) -> [Shot] {
        let live: [Shot]
        if album.isFavorites {
            live = shots.filter(\.favorite)
        } else {
            live = album.shotIDs.compactMap { id in
                guard let i = shotIndexByID[id], i < shots.count, shots[i].id == id else { return nil }
                return shots[i]
            }
        }
        return live.sorted { $0.captured < $1.captured }
    }

    @discardableResult
    func createAlbum(named name: String, with ids: [UUID] = []) -> Album {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var album = Album(name: trimmed.isEmpty ? "Album" : trimmed)
        _ = album.add(ids)
        albums.append(album)
        saveAlbums()
        Diag.log(.roll, "album created with \(ids.count) photo(s)")
        return album
    }

    /// Adds photos to an album (to Favorites: hearts them). Returns how many were new to it.
    @discardableResult
    func addToAlbum(_ albumID: UUID, ids: [UUID]) -> Int {
        if albumID == Album.favoritesID {
            let new = ids.filter { shot($0)?.favorite == false }
            setFavorite(true, for: new)
            return new.count
        }
        var added = 0
        updateAlbum(albumID) { added = $0.add(ids) }
        return added
    }

    /// Takes photos out of an album (out of Favorites: takes the heart off). Their edits stay.
    func removeFromAlbum(_ albumID: UUID, ids: [UUID]) {
        if albumID == Album.favoritesID {
            setFavorite(false, for: ids)
            return
        }
        let gone = Set(ids)
        updateAlbum(albumID) { $0.shotIDs.removeAll { gone.contains($0) } }
    }

    func renameAlbum(_ albumID: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, albumID != Album.favoritesID else { return }
        updateAlbum(albumID) { $0.name = trimmed }
    }

    /// Deletes an album and its tries' edits. Its photos stay in the library.
    func deleteAlbum(_ albumID: UUID) {
        guard albumID != Album.favoritesID, let album = album(albumID) else { return }
        for t in album.tries { deleteTryVersions(t.id, of: album) }
        albums.removeAll { $0.id == albumID }
        saveAlbums()
        Diag.log(.roll, "album deleted (\(album.tries.count) tries)")
    }

    /// A new try on every photo of the album, from a look or a copied grade.
    @discardableResult
    func addTry(to albumID: UUID, source: AlbumTry.Source, name: String? = nil) -> AlbumTry? {
        guard let album = album(albumID) else { return nil }
        let attempt = AlbumTry(name: album.uniqueTryName(name ?? AlbumTry.defaultName(for: source)), source: source)
        updateAlbum(albumID) { $0.tries.append(attempt) }
        let members = members(of: album)
        for shot in members { _ = tryVersion(attempt, for: shot.id) }
        Diag.log(.editor, "try “\(attempt.name)” on \(members.count) photo(s)")
        return attempt
    }

    /// A photo's edit in a try: its version tagged with the try, made from the try's source
    /// the first time (a photo added to the album after the try was made).
    @discardableResult
    func tryVersion(_ attempt: AlbumTry, for shotID: UUID) -> EditVersion? {
        var list = versions(for: shotID)
        if let existing = list.first(where: { $0.tryID == attempt.id }) { return existing }
        guard shot(shotID) != nil else { return nil }
        let version = EditVersion(name: attempt.name, recipe: normalizedRecipe(attempt.apply(to: recipe(for: shotID)), for: shotID),
                                  tryID: attempt.id)
        list.append(version)
        guard persistVersions(list, for: shotID) else { return nil }
        return version
    }

    /// The version already made for a photo in a try, without making one.
    func existingTryVersion(_ tryID: UUID, for shotID: UUID) -> EditVersion? {
        versions(for: shotID).first { $0.tryID == tryID }
    }

    /// Back to the try's starting edit for one photo (drops its per-photo tweaks).
    func resetTryVersion(_ attempt: AlbumTry, for shotID: UUID) {
        guard let v = existingTryVersion(attempt.id, for: shotID) else { return }
        updateVersion(v.id, for: shotID, recipe: attempt.apply(to: recipe(for: shotID)))
    }

    func renameTry(_ tryID: UUID, in albumID: UUID, to name: String) {
        guard let album = album(albumID), let t = album.tryNamed(tryID) else { return }
        let others = Album(id: album.id, name: album.name, shotIDs: [], tries: album.tries.filter { $0.id != tryID })
        let unique = others.uniqueTryName(name)
        guard unique != t.name else { return }
        updateAlbum(albumID) { a in
            if let i = a.tries.firstIndex(where: { $0.id == tryID }) { a.tries[i].name = unique }
        }
        for shot in members(of: album) {
            if let v = existingTryVersion(tryID, for: shot.id) { updateVersion(v.id, for: shot.id, name: unique) }
        }
    }

    /// Deletes a try and every photo's edit in it. Main edits are untouched.
    func deleteTry(_ tryID: UUID, in albumID: UUID) {
        guard let album = album(albumID) else { return }
        deleteTryVersions(tryID, of: album)
        updateAlbum(albumID) { $0.tries.removeAll { $0.id == tryID } }
        Diag.log(.editor, "try deleted")
    }

    private func deleteTryVersions(_ tryID: UUID, of album: Album) {
        let ids = Set(members(of: album).map(\.id)).union(album.shotIDs)
        for id in ids {
            let list = versions(for: id)
            guard list.contains(where: { $0.tryID == tryID }) else { continue }
            persistVersions(list.filter { $0.tryID != tryID }, for: id)
        }
    }

    /// Makes a try every photo's Main edit (its versions stay, so the try is unchanged).
    @discardableResult
    func applyTryToMain(_ attempt: AlbumTry, in albumID: UUID, only subset: Set<UUID>? = nil) -> Int {
        guard let album = album(albumID) else { return 0 }
        var applied = 0
        for shot in members(of: album) where subset?.contains(shot.id) ?? true {
            guard let v = tryVersion(attempt, for: shot.id) else { continue }
            if setRecipe(v.recipe, for: shot.id) { applied += 1 }
        }
        Diag.log(.editor, "try “\(attempt.name)” made Main on \(applied)")
        return applied
    }

    private struct InFlightVersionPreview {
        let token: UUID
        let task: Task<UIImage?, Never>
        var waiters: Int
    }

    nonisolated static func versionPreviewTier(for maxSide: CGFloat) -> Int {
        if maxSide <= 480 { return 360 }
        if maxSide <= 1000 { return 900 }
        return 1800
    }

    nonisolated static func versionCacheDir(in shotDir: URL) -> URL {
        shotDir.appendingPathComponent("versions", isDirectory: true)
    }

    nonisolated static func versionCacheURL(in shotDir: URL, versionID: UUID, revision: Int, tier: Int) -> URL {
        versionCacheDir(in: shotDir)
            .appendingPathComponent("\(versionID.uuidString)-r\(revision)-s\(tier).jpg")
    }

    func versionCacheURL(shotID: UUID, versionID: UUID, revision: Int, maxSide: CGFloat) -> URL {
        Self.versionCacheURL(in: dir(shotID), versionID: versionID, revision: revision,
                             tier: Self.versionPreviewTier(for: maxSide))
    }

    private func versionCache(for tier: Int) -> NSCache<NSString, UIImage> {
        tier <= 360 ? versionThumbCache : versionPreviewCache
    }

    private func versionPreviewKey(shotID: UUID, versionID: UUID, revision: Int, tier: Int) -> NSString {
        "\(shotID.uuidString)-\(versionID.uuidString)-r\(revision)-s\(tier)" as NSString
    }

    func cachedVersionPreview(shotID: UUID, versionID: UUID, revision: Int, maxSide: CGFloat = 1280) -> UIImage? {
        let tier = Self.versionPreviewTier(for: maxSide)
        return versionCache(for: tier).object(forKey: versionPreviewKey(shotID: shotID, versionID: versionID,
                                                                        revision: revision, tier: tier))
    }

    /// Removes cached version JPEGs in `Shots/<id>/versions/` that no longer match any active
    /// `(versionID, revision)`. Deletes the folder when no versions remain.
    private nonisolated static func pruneVersionCache(in shotDir: URL, keepingPrefixes: Set<String>) {
        let fm = FileManager.default
        let cacheDir = versionCacheDir(in: shotDir)
        guard fm.fileExists(atPath: cacheDir.path) else { return }
        if keepingPrefixes.isEmpty {
            try? fm.removeItem(at: cacheDir)
            return
        }
        guard let entries = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            if !keepingPrefixes.contains(where: { name.hasPrefix($0) }) {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// Decodes a cached version JPEG from disk if available (exact tier, or downsampled from a
    /// larger cached tier of the same `(versionID, revision)` so switching from full-screen to
    /// grid never re-develops the RAW).
    private nonisolated static func readCachedVersionImage(in shotDir: URL, versionID: UUID,
                                                           revision: Int, tier: Int) -> UIImage? {
        let fm = FileManager.default
        let exact = versionCacheURL(in: shotDir, versionID: versionID, revision: revision, tier: tier)
        if fm.fileExists(atPath: exact.path), let raw = UIImage(contentsOfFile: exact.path) {
            return raw.preparingForDisplay() ?? raw
        }
        let higherTiers: [Int] = tier == 360 ? [900, 1800] : (tier == 900 ? [1800] : [])
        for larger in higherTiers {
            let url = versionCacheURL(in: shotDir, versionID: versionID, revision: revision, tier: larger)
            if fm.fileExists(atPath: url.path),
               let downsampled = decodeDownsampled(url: url, maxPixelSize: tier) {
                return downsampled
            }
        }
        return nil
    }

    private nonisolated static func writeCachedVersionJPEG(_ image: CIImage, to url: URL, quality: Double,
                                                           metadataDir: URL) {
        let fm = FileManager.default
        // Never resurrect a purged shot directory if a render finished late, while still
        // allowing fresh-reinstall try previews to cache before main `preview.jpg` exists.
        guard fm.fileExists(atPath: metadataDir.appendingPathComponent("shot.json").path) else { return }
        var cacheDir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: cacheDir.path) {
            try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? cacheDir.setResourceValues(rv)
        }
        let q = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = EditPipeline.context.jpegRepresentation(of: image,
                                                                 colorSpace: EditPipeline.displayColorSpace,
                                                                 options: [q: quality]) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Returns a graded preview image for an alternate edit version / album try.
    /// Lookup order: split RAM cache (`versionThumbCache` / `versionPreviewCache`) → persistent
    /// disk JPEG cache (`Shots/<id>/versions/<versionID>-r<rev>-s<tier>.jpg`, or downsampled from
    /// a larger cached tier) → off-main RAW render (capped at 2 concurrent) that writes back to
    /// disk (plus a 360 px thumb alongside any larger render).
    func versionPreview(shot: Shot, version: EditVersion, maxSide: CGFloat = 1280) async -> UIImage? {
        let tier = Self.versionPreviewTier(for: maxSide)
        let key = versionPreviewKey(shotID: shot.id, versionID: version.id, revision: version.revision, tier: tier)
        let ramCache = versionCache(for: tier)
        if let hit = ramCache.object(forKey: key) { return hit }
        if var existing = inFlightVersionPreviews[key] {
            existing.waiters += 1
            inFlightVersionPreviews[key] = existing
            let token = existing.token
            let task = existing.task
            return await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.releaseVersionPreviewWaiter(for: key, token: token)
                }
            }
        }

        let currentShot = self.shot(shot.id) ?? shot
        let shotDir = dir(currentShot.id)
        let metaDir = metadataDir(currentShot.id)
        let recipe = normalizedRecipe(version.recipe, for: currentShot.id)
        let versionID = version.id
        let revision = version.revision
        let targetSide = CGFloat(tier)
        let token = UUID()
        let task = Task<UIImage?, Never> { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard !Task.isCancelled else { return nil }
                // Fast disk cache hit: never waits behind slow RAW renders.
                if let diskHit = Self.readCachedVersionImage(in: shotDir, versionID: versionID,
                                                             revision: revision, tier: tier) {
                    return diskHit
                }
                guard !Task.isCancelled else { return nil }
                guard await Self.versionPreviewLimiter.acquire() else { return nil }
                defer { Task { await Self.versionPreviewLimiter.release() } }
                guard !Task.isCancelled else { return nil }
                // Re-check disk in case a larger tier just wrote our thumb while we waited.
                if let diskHit = Self.readCachedVersionImage(in: shotDir, versionID: versionID,
                                                             revision: revision, tier: tier) {
                    return diskHit
                }
                let r = (recipe.rawInitialized || !currentShot.isRAW) ? recipe
                    : ShotRenderer.prepare(recipe, shot: currentShot, in: shotDir)
                guard !Task.isCancelled,
                      let ci = ShotRenderer.render(currentShot, in: shotDir, recipe: r, maxSide: targetSide),
                      !Task.isCancelled,
                      let cg = EditPipeline.context.createCGImage(ci, from: ci.extent, format: .RGBA8,
                                                                  colorSpace: EditPipeline.displayColorSpace)
                else { return nil }
                let img = UIImage(cgImage: cg)
                let ready = img.preparingForDisplay() ?? img
                guard !Task.isCancelled else { return ready }
                // Persist to disk so repeat visits, app restarts, and RAM evictions are instant.
                let exactURL = Self.versionCacheURL(in: shotDir, versionID: versionID, revision: revision, tier: tier)
                let quality: Double = tier <= 360 ? 0.85 : (tier <= 900 ? 0.88 : 0.90)
                Self.writeCachedVersionJPEG(ci, to: exactURL, quality: quality, metadataDir: metaDir)
                if tier > 360 {
                    let thumbURL = Self.versionCacheURL(in: shotDir, versionID: versionID, revision: revision, tier: 360)
                    if !FileManager.default.fileExists(atPath: thumbURL.path) {
                        let thumb = ShotRenderer.scaled(ci, maxSide: 360)
                        Self.writeCachedVersionJPEG(thumb, to: thumbURL, quality: 0.85, metadataDir: metaDir)
                    }
                }
                return ready
            }
            let rendered = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard let self else { return rendered }
            if self.inFlightVersionPreviews[key]?.token == token {
                self.inFlightVersionPreviews.removeValue(forKey: key)
            }
            // If the version was edited or deleted while rendering, drop the stale files and skip RAM cache.
            let currentVersions = self.versions(for: currentShot.id)
            guard currentVersions.contains(where: { $0.id == versionID && $0.revision == revision }) else {
                let validPrefixes = Set(currentVersions.map { "\($0.id.uuidString)-r\($0.revision)-" })
                self.ioQueue.async {
                    Self.pruneVersionCache(in: shotDir, keepingPrefixes: validPrefixes)
                }
                return nil
            }
            if let rendered {
                let cost = Self.bitmapByteCost(rendered)
                self.versionCache(for: tier).setObject(rendered, forKey: key, cost: cost)
            }
            return rendered
        }
        inFlightVersionPreviews[key] = InFlightVersionPreview(token: token, task: task, waiters: 1)
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releaseVersionPreviewWaiter(for: key, token: token)
            }
        }
    }

    private func releaseVersionPreviewWaiter(for key: NSString, token: UUID) {
        guard var entry = inFlightVersionPreviews[key], entry.token == token else { return }
        entry.waiters -= 1
        if entry.waiters <= 0 {
            inFlightVersionPreviews.removeValue(forKey: key)
            entry.task.cancel()
        } else {
            inFlightVersionPreviews[key] = entry
        }
    }

    /// Pre-renders / pre-decodes neighboring try previews (±1, then ±2) in the background so
    /// swiping in an album's full-screen pager or Compare lands on already-cached images.
    func prefetchTryPreviews(shots: [Shot], around shotID: UUID?, attempts: [AlbumTry],
                             maxSide: CGFloat = 1280, radius: Int = 2) {
        tryPrewarmTask?.cancel()
        tryPrewarmTask = nil
        versionPrefetchTask?.cancel()
        guard let shotID, !attempts.isEmpty,
              let index = shots.firstIndex(where: { $0.id == shotID }), shots.count > 1 else { return }
        var neighbors: [Shot] = []
        neighbors.reserveCapacity(radius * 2)
        for d in 1...radius {
            if index + d < shots.count { neighbors.append(shots[index + d]) }
            if index - d >= 0 { neighbors.append(shots[index - d]) }
        }
        guard !neighbors.isEmpty else { return }
        versionPrefetchTask = Task(priority: .utility) { [weak self] in
            for shot in neighbors {
                for attempt in attempts {
                    guard !Task.isCancelled, let self else { return }
                    guard let version = self.tryVersion(attempt, for: shot.id) else { continue }
                    if self.cachedVersionPreview(shotID: shot.id, versionID: version.id,
                                                 revision: version.revision, maxSide: maxSide) != nil {
                        continue
                    }
                    _ = await self.versionPreview(shot: shot, version: version, maxSide: maxSide)
                }
            }
        }
    }

    /// Quietly warms grid thumbnails for an album try into disk + RAM cache after visible tiles
    /// have had first dibs, so scrolling or reopening the try later is instant.
    func prewarmTryThumbs(shots: [Shot], attempt: AlbumTry) {
        versionPrefetchTask?.cancel()
        versionPrefetchTask = nil
        tryPrewarmTask?.cancel()
        guard !shots.isEmpty else { return }
        tryPrewarmTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            // Batch disk-existence checks in a single background pass for already-materialized
            // versions so we avoid hundreds of MainActor ↔ detached task hops.
            var diskChecks: [(shotID: UUID, thumbPath: String, previewPath: String)] = []
            var candidates: [Shot] = []
            candidates.reserveCapacity(shots.count)
            for shot in shots {
                if let version = self.existingTryVersion(attempt.id, for: shot.id) {
                    if self.cachedVersionPreview(shotID: shot.id, versionID: version.id,
                                                 revision: version.revision, maxSide: 360) != nil {
                        continue
                    }
                    let thumbURL = self.versionCacheURL(shotID: shot.id, versionID: version.id,
                                                        revision: version.revision, maxSide: 360)
                    let previewURL = self.versionCacheURL(shotID: shot.id, versionID: version.id,
                                                          revision: version.revision, maxSide: 1280)
                    diskChecks.append((shot.id, thumbURL.path, previewURL.path))
                }
                candidates.append(shot)
            }
            let cachedOnDisk: Set<UUID>
            if diskChecks.isEmpty {
                cachedOnDisk = []
            } else {
                let checkWork = Task.detached(priority: .utility) { () -> Set<UUID> in
                    let fm = FileManager.default
                    var hits: Set<UUID> = []
                    for item in diskChecks {
                        if Task.isCancelled { break }
                        if fm.fileExists(atPath: item.thumbPath) || fm.fileExists(atPath: item.previewPath) {
                            hits.insert(item.shotID)
                        }
                    }
                    return hits
                }
                cachedOnDisk = await withTaskCancellationHandler {
                    await checkWork.value
                } onCancel: {
                    checkWork.cancel()
                }
            }
            for shot in candidates where !cachedOnDisk.contains(shot.id) {
                guard !Task.isCancelled else { return }
                guard let version = self.tryVersion(attempt, for: shot.id) else { continue }
                if self.cachedVersionPreview(shotID: shot.id, versionID: version.id,
                                             revision: version.revision, maxSide: 360) != nil {
                    continue
                }
                _ = await self.versionPreview(shot: shot, version: version, maxSide: 360)
                await Task.yield()
            }
        }
    }

    func cancelTryPrefetch() {
        versionPrefetchTask?.cancel()
        versionPrefetchTask = nil
        tryPrewarmTask?.cancel()
        tryPrewarmTask = nil
    }

    /// Renders the graded preview and thumbnail, one shot at a time. The grade is settled
    /// first (RAW noise reduction where it has none, a film look's fixed exposure).
    /// Arms a 20-second watchdog so a stalled ML/RAW bake exposes safe recovery controls instead
    /// of leaving the shot stuck in "Developing…" forever.
    private func develop(_ id: UUID) {
        guard let shot = shot(id) else { return }
        pendingRenders[id, default: 0] += 1
        developing.insert(id)
        stuckDeveloping.remove(id)
        let gen = (developGeneration[id] ?? 0) &+ 1
        developGeneration[id] = gen
        let epoch = developEpoch[id] ?? 0
        let cacheDir = self.dir(id)
        let metaDir = self.metadataDir(id)
        let recipe = recipe(for: id)
        Task {
            let result = await Self.renderPreviews(shot: shot, dir: cacheDir, recipe: recipe, onStart: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.developGeneration[id] == gen, self.developing.contains(id) else { return }
                    self.armDevelopWatchdog(id, generation: gen)
                }
            })
            // Abandoned by a recovery: its preview is still a fresh one, but the spinner and
            // the count belong to whatever ran since.
            guard (self.developEpoch[id] ?? 0) == epoch else {
                bumpRevision(id)
                return
            }
            // Only if the grade hasn't changed meanwhile: an edit saved while this shot was
            // still developing must never be overwritten by the capture's own settle. A newer
            // develop of the same shot still counts down here: returning early left the count
            // above zero and the photo on "Developing…" for good.
            if let settled = result, settled != recipe, recipes[id] == recipe {
                recipes[id] = settled
                let url = metaDir.appendingPathComponent("recipe.json")
                do {
                    try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
                    try JSONEncoder().encode(settled).write(to: url, options: .atomic)
                } catch {
                    Diag.error(.editor, "couldn't save the settled grade of \(id.uuidString.prefix(8))", error)
                }
            }
            bumpRevision(id)
            let left = (pendingRenders[id] ?? 1) - 1
            pendingRenders[id] = left > 0 ? left : nil
            if left <= 0 {
                developing.remove(id)
                stuckDeveloping.remove(id)
                developWatchdogs[id]?.cancel()
                developWatchdogs[id] = nil
                if newest?.id == id { prewarmNewestPreview() }
            }
        }
    }

    private func armDevelopWatchdog(_ id: UUID, generation gen: Int, timeoutSeconds: Int = 20) {
        developWatchdogs[id]?.cancel()
        developWatchdogs[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            guard !Task.isCancelled, let self,
                  self.developGeneration[id] == gen,
                  self.developing.contains(id) else { return }
            self.stuckDeveloping.insert(id)
            Diag.error(.bake, "developing \(id.uuidString.prefix(8)) exceeded \(timeoutSeconds) s — safe recovery enabled")
        }
    }

    /// Safely recovers a shot stuck in "Developing…" without touching its RAW file or saved grade.
    /// - `retryWithoutML == true`: clears the stuck job and re-renders `preview.jpg`/`thumb.jpg` on
    ///   an independent recovery queue with CoreML & heavy GPU upsampling disabled (Classic fallback).
    /// - `retryWithoutML == false`: immediately clears the stuck spinner so the user can view or edit.
    func recoverStuckDevelop(_ id: UUID, retryWithoutML: Bool) {
        let gen = (developGeneration[id] ?? 0) &+ 1
        developGeneration[id] = gen
        developEpoch[id] = (developEpoch[id] ?? 0) &+ 1
        developWatchdogs[id]?.cancel()
        developWatchdogs[id] = nil
        pendingRenders[id] = nil
        stuckDeveloping.remove(id)

        guard retryWithoutML, let shot = shot(id) else {
            developing.remove(id)
            bumpRevision(id)
            Diag.log(.bake, "recovered stuck develop \(id.uuidString.prefix(8)) (dismissed spinner)")
            return
        }

        Diag.log(.bake, "recovering stuck develop \(id.uuidString.prefix(8)) via fast non-ML fallback")
        developing.insert(id)
        armDevelopWatchdog(id, generation: gen, timeoutSeconds: 15)
        let dir = self.dir(id)
        let metaDir = self.metadataDir(id)
        let recipe = recipe(for: id)
        var safeOpts = MaskEngineOptions()
        safeOpts.selectBackend = .classic
        safeOpts.samEnabled = false
        safeOpts.depthMLEnabled = false
        safeOpts.gpuEdgeUpsample = false
        safeOpts.visionInstances = false

        Task {
            let (ok, settled) = await withCheckedContinuation { (cont: CheckedContinuation<(Bool, EditRecipe), Never>) in
                Self.recoveryQueue.async {
                    let start = Date()
                    let r = ShotRenderer.prepare(recipe, shot: shot, in: dir)
                    guard let preview = ShotRenderer.render(shot, in: dir, recipe: r,
                                                            maxSide: ShotRenderer.previewSide,
                                                            maskOptions: safeOpts) else {
                        Diag.error(.bake, "recovery render failed for \(id.uuidString.prefix(8))")
                        cont.resume(returning: (false, r))
                        return
                    }
                    do {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try ShotRenderer.writeJPEG(preview, to: dir.appendingPathComponent("preview.jpg"), quality: 0.9)
                        let thumb = ShotRenderer.scaled(preview, maxSide: ShotRenderer.thumbSide)
                        try ShotRenderer.writeJPEG(thumb, to: dir.appendingPathComponent("thumb.jpg"), quality: 0.85)
                        Diag.log(.bake, "recovered \(id.uuidString.prefix(8)) in \(Int(Date().timeIntervalSince(start) * 1000)) ms (non-ML fallback)")
                        cont.resume(returning: (true, r))
                    } catch {
                        Diag.error(.bake, "recovery write failed for \(id.uuidString.prefix(8))", error)
                        cont.resume(returning: (false, r))
                    }
                }
            }
            guard self.developGeneration[id] == gen else { return }
            // The abandoned develop's settle never got saved: save this one, as `develop`
            // would (only if the grade wasn't edited meanwhile), so the editor and later
            // renders start from the grade this preview shows.
            if settled != recipe, self.recipes[id] == recipe {
                self.recipes[id] = settled
                do {
                    try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
                    try JSONEncoder().encode(settled).write(to: metaDir.appendingPathComponent("recipe.json"), options: .atomic)
                } catch {
                    Diag.error(.editor, "couldn't save the settled grade of \(id.uuidString.prefix(8))", error)
                }
            }
            self.developWatchdogs[id]?.cancel()
            self.developWatchdogs[id] = nil
            self.developing.remove(id)
            self.stuckDeveloping.remove(id)
            self.bumpRevision(id)
            if !ok {
                Diag.error(.bake, "recovery fallback couldn't write preview for \(id.uuidString.prefix(8)) — unlocked photo for manual edit")
            }
        }
    }

    private nonisolated static func renderPreviews(shot: Shot, dir: URL, recipe: EditRecipe,
                                                   onStart: (@Sendable () -> Void)? = nil) async -> EditRecipe? {
        let box = RecipeBox()
        await BakeQueue.shared.run {
            onStart?()
            let start = Date()
            let r = ShotRenderer.prepare(recipe, shot: shot, in: dir)
            // Kept even if the render below fails (backgrounded).
            box.value = r
            guard let preview = ShotRenderer.render(shot, in: dir, recipe: r, maxSide: ShotRenderer.previewSide) else {
                Diag.error(.bake, "couldn't render \(shot.id.uuidString.prefix(8))")
                return
            }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try ShotRenderer.writeJPEG(preview, to: dir.appendingPathComponent("preview.jpg"), quality: 0.9)
                let thumb = ShotRenderer.scaled(preview, maxSide: ShotRenderer.thumbSide)
                try ShotRenderer.writeJPEG(thumb, to: dir.appendingPathComponent("thumb.jpg"), quality: 0.85)
                Diag.log(.bake, "rendered \(shot.id.uuidString.prefix(8)) (\(shot.kind.rawValue)) in \(Int(Date().timeIntervalSince(start) * 1000)) ms: \(r.developSummary)")
            } catch {
                Diag.error(.bake, "couldn't write the preview of \(shot.id.uuidString.prefix(8))", error)
            }
        }
        return box.value
    }

    private func bumpRevision(_ id: UUID) {
        update(id) { $0.revision += 1 }
    }

    // MARK: Changing shots

    private func update(_ id: UUID, _ change: (inout Shot) -> Void) {
        if let i = shotIndexByID[id], i < shots.count, shots[i].id == id {
            change(&shots[i])
            syncUpdatedLiveShot(shots[i])
            persist(shots[i])
        } else if let i = trashIndexByID[id], i < trash.count, trash[i].id == id {
            change(&trash[i])
            persist(trash[i])
        }
    }

    private func batchUpdate(_ ids: [UUID], _ change: (inout Shot) -> Void) {
        guard !ids.isEmpty else { return }
        if ids.count == 1 {
            update(ids[0], change)
            return
        }
        var updatedShots = shots
        var updatedTrash = trash
        var liveChanged: [Shot] = []
        var trashChanged = false
        for id in ids {
            if let i = shotIndexByID[id], i < updatedShots.count, updatedShots[i].id == id {
                change(&updatedShots[i])
                liveChanged.append(updatedShots[i])
                persist(updatedShots[i])
            } else if let i = trashIndexByID[id], i < updatedTrash.count, updatedTrash[i].id == id {
                change(&updatedTrash[i])
                trashChanged = true
                persist(updatedTrash[i])
            }
        }
        if !liveChanged.isEmpty {
            shots = updatedShots
            for s in liveChanged { syncUpdatedLiveShot(s) }
        }
        if trashChanged { trash = updatedTrash }
    }

    private func persist(_ shot: Shot) {
        let metaDir = metadataDir(shot.id)
        let url = metaDir.appendingPathComponent("shot.json")
        ioQueue.sync {
            // Preserve the latest authoritative disk path written by any preceding async bucket
            // move so `bumpRevision` or `markExported` can never clobber a moved/renamed path.
            let latest = Self.latestDiskPath(for: shot, sidecarDir: metaDir)
            var s = shot
            s.storedPath = latest.storedPath
            s.original = latest.original
            try? FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
            Self.writeShot(s, to: url)
        }
    }

    private nonisolated static func writeShot(_ shot: Shot, to url: URL) {
        do { try JSONEncoder().encode(shot).write(to: url, options: .atomic) } catch {
            Diag.error(.roll, "couldn't save \(shot.id.uuidString.prefix(8))", error)
        }
    }

    private struct StoragePathSync: Sendable {
        var id: UUID
        var storedPath: String?
        var original: String
    }

    private func applySyncedStoragePaths(_ updates: [StoragePathSync]) {
        guard !updates.isEmpty else { return }
        var liveUpdated = shots
        var trashUpdated = trash
        var liveChanged: [Shot] = []
        var trashChanged = false
        for u in updates {
            if let i = shotIndexByID[u.id], i < liveUpdated.count, liveUpdated[i].id == u.id {
                if liveUpdated[i].storedPath != u.storedPath || liveUpdated[i].original != u.original {
                    liveUpdated[i].storedPath = u.storedPath
                    liveUpdated[i].original = u.original
                    liveChanged.append(liveUpdated[i])
                }
            } else if let i = trashIndexByID[u.id], i < trashUpdated.count, trashUpdated[i].id == u.id {
                if trashUpdated[i].storedPath != u.storedPath || trashUpdated[i].original != u.original {
                    trashUpdated[i].storedPath = u.storedPath
                    trashUpdated[i].original = u.original
                    trashChanged = true
                }
            }
        }
        if !liveChanged.isEmpty {
            shots = liveUpdated
            for s in liveChanged { syncUpdatedLiveShot(s) }
        }
        if trashChanged { trash = trashUpdated }
    }

    func setKeep(_ keep: Bool, for ids: [UUID]) {
        guard !ids.isEmpty else { return }
        let documentsRoot = self.documentsRoot
        Diag.measure("setKeep(\(ids.count))", slowThresholdMs: 25) {
            var updatedShots = shots
            var updatedTrash = trash
            var mutations: [BucketMutation] = []
            mutations.reserveCapacity(ids.count)
            var liveChanged: [Shot] = []
            var trashChanged = false
            for id in ids {
                if let i = shotIndexByID[id], i < updatedShots.count, updatedShots[i].id == id {
                    updatedShots[i].keep = keep
                    liveChanged.append(updatedShots[i])
                    mutations.append(BucketMutation(shot: updatedShots[i], metadataDir: metadataDir(id), cacheDir: dir(id)))
                } else if let i = trashIndexByID[id], i < updatedTrash.count, updatedTrash[i].id == id {
                    updatedTrash[i].keep = keep
                    trashChanged = true
                    mutations.append(BucketMutation(shot: updatedTrash[i], metadataDir: metadataDir(id), cacheDir: dir(id)))
                }
            }
            if !liveChanged.isEmpty {
                shots = updatedShots
                for s in liveChanged { syncUpdatedLiveShot(s) }
            }
            if trashChanged { trash = updatedTrash }
            guard !mutations.isEmpty else { return }
            let synced: [StoragePathSync] = ioQueue.sync {
                Self.executeBucketMutations(mutations, documentsRoot: documentsRoot)
            }
            applySyncedStoragePaths(synced)
        }
        Diag.log(.roll, "\(keep ? "keep" : "unkeep") \(ids.count)")
    }

    func markExported(_ ids: [UUID]) {
        let now = Date()
        batchUpdate(ids) { $0.exportedAt = now }
    }

    private struct BucketMutation: Sendable {
        var shot: Shot
        var metadataDir: URL
        var cacheDir: URL
    }

    private nonisolated static func executeBucketMutations(_ mutations: [BucketMutation],
                                                           documentsRoot: URL) -> [StoragePathSync] {
        var synced: [StoragePathSync] = []
        synced.reserveCapacity(mutations.count)
        for item in mutations {
            let latest = latestDiskPath(for: item.shot, sidecarDir: item.metadataDir)
            var s = item.shot
            s.storedPath = latest.storedPath
            s.original = latest.original
            moveOriginalToTargetBucket(&s, sidecarDir: item.cacheDir, documentsRoot: documentsRoot)
            try? FileManager.default.createDirectory(at: item.metadataDir, withIntermediateDirectories: true)
            writeShot(s, to: item.metadataDir.appendingPathComponent("shot.json"))
            synced.append(StoragePathSync(id: s.id, storedPath: s.storedPath, original: s.original))
        }
        return synced
    }

    /// Moves shots to the trash synchronously (undoable; purged after `ShotRetention.trashDays`).
    func moveToTrash(_ ids: [UUID], now: Date = Date()) {
        let moved = detachForTrash(ids, now: now)
        guard !moved.isEmpty else { return }
        let documentsRoot = self.documentsRoot
        let synced: [StoragePathSync] = ioQueue.sync {
            Self.executeBucketMutations(moved, documentsRoot: documentsRoot)
        }
        applySyncedStoragePaths(synced)
        Diag.log(.delete, "trashed \(moved.count)")
    }

    /// Removes shots from the roll immediately so the user can keep working through it,
    /// persists the trash metadata and moves the visible RAW to `Recently Deleted/` asynchronously
    /// on `ioQueue`, and invokes `onComplete` on the main actor once finished.
    func moveToTrashAsync(_ ids: [UUID], now: Date = Date(), onComplete: (@MainActor () -> Void)? = nil) {
        let moved = detachForTrash(ids, now: now)
        guard !moved.isEmpty else { return }
        let start = CACurrentMediaTime()
        let documentsRoot = self.documentsRoot
        ioQueue.async { [weak self] in
            let synced = Self.executeBucketMutations(moved, documentsRoot: documentsRoot)
            let ms = Int((CACurrentMediaTime() - start) * 1000)
            Diag.log(.delete, "trashed \(moved.count) async in \(ms) ms")
            Task { @MainActor [weak self] in
                self?.applySyncedStoragePaths(synced)
                onComplete?()
            }
        }
    }

    private func detachForTrash(_ ids: [UUID], now: Date) -> [BucketMutation] {
        let set = Set(ids)
        var moved = shots.filter { set.contains($0.id) }
        guard !moved.isEmpty else { return [] }
        shots.removeAll { set.contains($0.id) }
        var writes: [BucketMutation] = []
        writes.reserveCapacity(moved.count)
        for i in moved.indices {
            moved[i].trashedAt = now
            writes.append(BucketMutation(shot: moved[i], metadataDir: metadataDir(moved[i].id), cacheDir: dir(moved[i].id)))
        }
        trash.insert(contentsOf: moved, at: 0)
        rebuildDerived()
        return writes
    }

    func restore(_ ids: [UUID], now: Date = Date()) {
        let back = detachForRestore(ids, now: now)
        guard !back.isEmpty else { return }
        let documentsRoot = self.documentsRoot
        let synced: [StoragePathSync] = ioQueue.sync {
            Self.executeBucketMutations(back, documentsRoot: documentsRoot)
        }
        applySyncedStoragePaths(synced)
        Diag.log(.delete, "restored \(back.count)")
    }

    /// Restores trashed shots back into the roll immediately and moves their visible RAWs back
    /// from `Recently Deleted/` on `ioQueue` (FIFO-ordered after any in-flight `moveToTrashAsync`).
    func restoreAsync(_ ids: [UUID], now: Date = Date(), onComplete: (@MainActor () -> Void)? = nil) {
        let back = detachForRestore(ids, now: now)
        guard !back.isEmpty else { return }
        let documentsRoot = self.documentsRoot
        ioQueue.async { [weak self] in
            let synced = Self.executeBucketMutations(back, documentsRoot: documentsRoot)
            Diag.log(.delete, "restored \(back.count) async")
            Task { @MainActor [weak self] in
                self?.applySyncedStoragePaths(synced)
                onComplete?()
            }
        }
    }

    private func detachForRestore(_ ids: [UUID], now: Date) -> [BucketMutation] {
        let set = Set(ids)
        var back = trash.filter { set.contains($0.id) }
        guard !back.isEmpty else { return [] }
        trash.removeAll { set.contains($0.id) }
        var writes: [BucketMutation] = []
        writes.reserveCapacity(back.count)
        for i in back.indices {
            back[i].trashedAt = nil
            // Only a shot already past its 30 days gets a fresh 30 from now (or the next
            // sweep would trash it again); an Undo keeps the days it had.
            if !ShotRetention.dueForTrash([back[i]], now: now).isEmpty {
                back[i].restoredAt = now
            }
            writes.append(BucketMutation(shot: back[i], metadataDir: metadataDir(back[i].id), cacheDir: dir(back[i].id)))
        }
        shots.append(contentsOf: back)
        shots.sort { $0.captured > $1.captured }
        rebuildDerived()
        return writes
    }

    private struct DeleteTarget: Sendable {
        var metadataDir: URL
        var cacheDir: URL
        var shot: Shot?
    }

    private nonisolated static func executeDeletes(_ targets: [DeleteTarget], documentsRoot: URL) {
        let fm = FileManager.default
        for target in targets {
            // Always read the latest on-disk `shot.json` before deleting so a prior async move
            // or collision rename on `ioQueue` is reflected accurately and we never touch any
            // other shot's file or leak a migrated RAW.
            let recordURL = target.metadataDir.appendingPathComponent("shot.json")
            let diskShot = (try? Data(contentsOf: recordURL)).flatMap { try? JSONDecoder().decode(Shot.self, from: $0) }
            // Only the file at the shot's own path: `shot.json` is rewritten after every move,
            // so that's where the app put it. A same-named file somewhere else is one the person
            // moved in the Files app (say, rescued from Recently Deleted into Permanent before
            // the app noticed): deleting it would destroy the RAW they just chose to keep.
            if let shot = diskShot ?? target.shot, let rel = shot.storedPath, !rel.isEmpty {
                let own = documentsRoot.appendingPathComponent(rel)
                if fm.fileExists(atPath: own.path) {
                    try? fm.removeItem(at: own)
                } else if let moved = resolveVisibleURL(for: shot, documentsRoot: documentsRoot, fm: fm) {
                    Diag.log(.delete, "kept \(moved.deletingLastPathComponent().lastPathComponent)/\(moved.lastPathComponent): "
                             + "moved in Files since \(shot.id.uuidString.prefix(8)) was deleted")
                }
            }
            // Remove both durable metadata folder and private cache folder.
            try? fm.removeItem(at: target.metadataDir)
            try? fm.removeItem(at: target.cacheDir)
        }
    }

    /// Deletes for good synchronously: both the visible RAW file and sidecar folder are removed.
    func deleteForever(_ ids: [UUID]) {
        let targets = detachForDeleteForever(ids)
        guard !targets.isEmpty else { return }
        let documentsRoot = self.documentsRoot
        ioQueue.sync { Self.executeDeletes(targets, documentsRoot: documentsRoot) }
        Diag.log(.delete, "deleted \(targets.count) for good")
    }

    /// Removes from memory immediately and deletes both visible RAWs and sidecar folders on `ioQueue`.
    func deleteForeverAsync(_ ids: [UUID], onComplete: (@MainActor () -> Void)? = nil) {
        let targets = detachForDeleteForever(ids)
        guard !targets.isEmpty else { return }
        let start = CACurrentMediaTime()
        let documentsRoot = self.documentsRoot
        ioQueue.async {
            Self.executeDeletes(targets, documentsRoot: documentsRoot)
            let ms = Int((CACurrentMediaTime() - start) * 1000)
            Diag.log(.delete, "deleted \(targets.count) for good async in \(ms) ms")
            if let onComplete {
                Task { @MainActor in onComplete() }
            }
        }
    }

    private func detachForDeleteForever(_ ids: [UUID]) -> [DeleteTarget] {
        guard !ids.isEmpty else { return [] }
        let set = Set(ids)
        var byID: [UUID: Shot] = Dictionary(minimumCapacity: ids.count)
        for s in shots where set.contains(s.id) { byID[s.id] = s }
        for s in trash where set.contains(s.id) { byID[s.id] = s }
        shots.removeAll { set.contains($0.id) }
        trash.removeAll { set.contains($0.id) }
        var targets: [DeleteTarget] = []
        targets.reserveCapacity(ids.count)
        for id in ids {
            recipes[id] = nil
            versionsCache[id] = nil
            versionCounts[id] = nil
            targets.append(DeleteTarget(metadataDir: metadataDir(id), cacheDir: dir(id), shot: byID[id]))
        }
        rebuildDerived()
        return targets
    }

    func emptyTrash() { deleteForever(trash.map(\.id)) }
    func emptyTrashAsync(onComplete: (@MainActor () -> Void)? = nil) {
        deleteForeverAsync(trash.map(\.id), onComplete: onComplete)
    }

    /// The 30-day sweep: unkept shots to the trash, old trash deleted. `storeNewForever` is
    /// the Store New Photos Forever setting: it's kept in step (`keepsNewPhotos`), and the
    /// first sweep with it on after the update gives its grace (`graceForStoreForever`).
    func applyRetention(storeNewForever: Bool, now: Date = Date(), defaults: UserDefaults = .standard) {
        keepsNewPhotos = storeNewForever
        graceForStoreForever(settingOn: storeNewForever, now: now, defaults: defaults)
        Diag.measure("applyRetention(\(shots.count))", slowThresholdMs: 25) {
            let toTrash = ShotRetention.dueForTrash(shots, now: now)
            if !toTrash.isEmpty { moveToTrash(toTrash, now: now) }
            let toPurge = ShotRetention.dueForPurge(trash, now: now)
            if !toPurge.isEmpty { deleteForever(toPurge) }
        }
    }

    /// Before 2026-12-17 Store Forever switched the 30-day sweep off for the whole library,
    /// so photos taken while it was on were never tagged Keep. Once, on the first sweep after
    /// the library loads in this version: with the setting on, unkept photos already past
    /// their 30 days get a fresh 30 (`restoredAt`) instead of going to the Trash at once.
    /// Every other photo keeps its countdown.
    static let storeForeverGraceKey = "retention.storeForeverGrace.v1"

    func graceForStoreForever(settingOn: Bool, now: Date = Date(), defaults: UserDefaults = .standard) {
        guard isLoaded, !defaults.bool(forKey: Self.storeForeverGraceKey) else { return }
        defaults.set(true, forKey: Self.storeForeverGraceKey)
        guard settingOn else { return }
        let due = ShotRetention.dueForTrash(shots, now: now)
        guard !due.isEmpty else { return }
        batchUpdate(due) { $0.restoredAt = now }
        Diag.log(.roll, "store forever now covers new photos only: \(due.count) unkept photos past 30 days get a fresh 30")
    }

    // MARK: Images

    enum ImageKind: String { case thumb, preview }

    private func cache(for kind: ImageKind) -> NSCache<NSString, UIImage> {
        kind == .thumb ? thumbCache : previewCache
    }

    private static func cacheKey(_ shot: Shot, _ kind: ImageKind) -> NSString {
        "\(shot.id.uuidString)-\(shot.revision)-\(kind.rawValue)" as NSString
    }

    private nonisolated static func bitmapByteCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage { return max(1, cg.bytesPerRow * cg.height) }
        let w = Int(image.size.width * image.scale)
        let h = Int(image.size.height * image.scale)
        return max(1, w * h * 4)
    }

    /// Downsampled decode for thumbnail fallbacks (`preview.jpg` / `capture.jpg`) so we never
    /// decode a 12 MB 2048 px image just to fill a 36 pt filmstrip or grid cell.
    private nonisolated static func decodeDownsampled(url: URL, maxPixelSize: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
              ] as CFDictionary) else { return nil }
        let img = UIImage(cgImage: cg)
        return img.preparingForDisplay() ?? img
    }

    /// The graded render (the camera's quick preview until it exists). Cached per revision
    /// with byte-cost limits and in-flight deduplication; all disk I/O and decoding run off main.
    func image(_ shot: Shot, _ kind: ImageKind) async -> UIImage? {
        let key = Self.cacheKey(shot, kind)
        let storeCache = cache(for: kind)
        if let cached = storeCache.object(forKey: key) { return cached }
        if let existing = inFlightImages[key] { return await existing.value }

        let dir = self.dir(shot.id)
        let original = self.originalURL(for: shot)
        let shortID = String(shot.id.uuidString.prefix(8))
        let thumbLimit = Int(ShotRenderer.thumbSide)
        let previewLimit = Int(ShotRenderer.previewSide)
        let task = Task<UIImage?, Never> { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) { () -> (image: UIImage, exact: Bool, cost: Int, ms: Double)? in
                let start = CACurrentMediaTime()
                let exactName = "\(kind.rawValue).jpg"
                let candidates = kind == .thumb
                    ? ["thumb.jpg", "preview.jpg", "capture.jpg"]
                    : ["preview.jpg", "capture.jpg"]
                for name in candidates {
                    let url = dir.appendingPathComponent(name)
                    let isExact = (name == exactName)
                    let img: UIImage?
                    if kind == .thumb && !isExact {
                        img = Self.decodeDownsampled(url: url, maxPixelSize: thumbLimit)
                    } else if let raw = UIImage(contentsOfFile: url.path) {
                        img = raw.preparingForDisplay() ?? raw
                    } else {
                        img = nil
                    }
                    if let img {
                        let ms = (CACurrentMediaTime() - start) * 1000
                        return (img, isExact, Self.bitmapByteCost(img), ms)
                    }
                }
                // Cold-cache fallback (e.g. right after reinstalling and reconnecting an external
                // library while previews are still regenerating): pull a fast downsampled embedded
                // thumbnail straight from the original file so grid/viewer never look blank.
                if let img = Self.decodeDownsampled(url: original,
                                                    maxPixelSize: kind == .thumb ? thumbLimit : previewLimit) {
                    let ms = (CACurrentMediaTime() - start) * 1000
                    return (img, false, Self.bitmapByteCost(img), ms)
                }
                return nil
            }.value
            guard let self else { return decoded?.image }
            self.inFlightImages.removeValue(forKey: key)
            if let decoded {
                if decoded.exact {
                    storeCache.setObject(decoded.image, forKey: key, cost: decoded.cost)
                }
                if decoded.ms >= 45 {
                    let pxW = Int(decoded.image.size.width * decoded.image.scale)
                    let pxH = Int(decoded.image.size.height * decoded.image.scale)
                    Diag.log(.perf, String(format: "slow %@ decode %@: %.1f ms (%d×%d)", kind.rawValue, shortID, decoded.ms, pxW, pxH))
                }
                return decoded.image
            }
            return nil
        }
        inFlightImages[key] = task
        return await task.value
    }

    /// Synchronous cache lookup (no disk), for first frames.
    func cachedImage(_ shot: Shot, _ kind: ImageKind) -> UIImage? {
        cache(for: kind).object(forKey: Self.cacheKey(shot, kind))
    }

    /// Decodes adjacent viewer previews (±1 first, then ±2) in the background so swiping lands
    /// on already-decoded bitmaps instead of reading and decoding 2048 px JPEGs mid-swipe.
    func prefetchPreviews(around orderedIndex: Int, radius: Int = 2) {
        prefetchTask?.cancel()
        let count = orderedShots.count
        guard count > 1, orderedIndex >= 0, orderedIndex < count else { return }
        var targets: [Shot] = []
        targets.reserveCapacity(radius * 2)
        for d in 1...radius {
            if orderedIndex - d >= 0 { targets.append(orderedShots[orderedIndex - d]) }
            if orderedIndex + d < count { targets.append(orderedShots[orderedIndex + d]) }
        }
        let missing = targets.filter { cachedImage($0, .preview) == nil }
        guard !missing.isEmpty else { return }
        prefetchTask = Task(priority: .medium) { [weak self] in
            for shot in missing {
                guard !Task.isCancelled, let self else { return }
                _ = await self.image(shot, .preview)
            }
        }
    }

    /// Pre-decodes the newest shot's viewer preview in the background so tapping the camera
    /// thumbnail opens the viewer immediately without a ~100 ms cold JPEG decode stall.
    func prewarmNewestPreview() {
        guard let shot = newest, !developing.contains(shot.id),
              cachedImage(shot, .preview) == nil else { return }
        prewarmNewestTask?.cancel()
        prewarmNewestTask = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled, let self else { return }
            _ = await self.image(shot, .preview)
        }
    }

    func cancelPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
    }
}

/// Bounds concurrent `versionPreview` RAW renders so scrolling an album try grid never sparks
/// dozens of simultaneous 25–75 MB DNG decodes. Waiters exit promptly on task cancellation.
private actor VersionPreviewLimiter {
    private var available: Int
    private var waiters: [(id: UUID, cont: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.available = max(1, limit) }

    func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if available > 0 {
            available -= 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if Task.isCancelled {
                    cont.resume(returning: false)
                    return
                }
                if available > 0 {
                    available -= 1
                    cont.resume(returning: true)
                    return
                }
                waiters.append((id, cont))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: idx).cont.resume(returning: false)
        }
    }

    func release() {
        if !waiters.isEmpty {
            waiters.removeFirst().cont.resume(returning: true)
        } else {
            available += 1
        }
    }
}

/// Carries a settled grade out of a `BakeQueue` job.
private final class RecipeBox: @unchecked Sendable {
    var value: EditRecipe?
}
