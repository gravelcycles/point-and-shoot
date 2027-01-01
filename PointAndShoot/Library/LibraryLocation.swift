import Foundation
import Observation

/// Manages where the durable library lives: either the app's own `Documents/` folder
/// (`On My iPhone → Point & Shoot`) or a user-picked external folder in Files (e.g. a folder
/// created directly under `On My iPhone`, `iCloud Drive`, or an external drive) that iOS does
/// NOT delete when the app is uninstalled.
///
/// Inside whichever root is active, the layout is identical:
///   Permanent/                   Kept RAW originals
///   Temporary/                   Unkept RAW originals
///   Recently Deleted/            Trashed RAW originals
///   Library/
///     settings.json              CameraSettings, MaskEngineOptions, editor preferences
///     albums.json                In-app albums (including Favorites) and their tries
///     Shots/<uuid>/
///       shot.json                Per-shot metadata (favorite, keep, EXIF, storedPath, …)
///       recipe.json              Main EditRecipe
///       versions.json            Alternate edits and album-try edits
///
/// Regenerable caches (`preview.jpg`, `thumb.jpg`, `people.mask`, `capture.jpg`, version
/// previews) stay in private `Application Support/Shots/` and are excluded from backups.
@MainActor
@Observable
final class LibraryLocation {
    static let shared = LibraryLocation()

    static let bookmarkKey = "library.folderBookmark.v1"
    static let folderNameKey = "library.folderName.v1"
    static let relativeSubpathKey = "library.folderSubpath.v1"
    static let suggestedFolderName = "Point & Shoot Library"
    static let defaultDisplayName = "App Folder"

    nonisolated static var defaultDocumentsRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private(set) var activeRoot: URL
    private(set) var isExternal: Bool = false
    private(set) var displayName: String = defaultDisplayName
    /// Non-nil when a saved external folder bookmark couldn't be accessed at launch (e.g.
    /// folder removed or external drive unplugged). The saved bookmark is kept so the user
    /// can reconnect without losing settings or accidentally overwriting anything.
    private(set) var unavailableFolderName: String?

    @ObservationIgnored private var accessedURL: URL?
    @ObservationIgnored private var didBootstrap = false

    private init() {
        let fallback = Self.defaultDocumentsRoot
        self.activeRoot = fallback
        ShotRenderer.documentsRoot = fallback
    }

    /// Restores any saved external library folder bookmark. Call once at startup before
    /// `CameraController` loads settings or `ShotStore.shared.load()` scans disk.
    func bootstrap(defaults: UserDefaults = .standard) {
        guard !didBootstrap else { return }
        didBootstrap = true
        if TestHooks.isUnitTestHost || TestHooks.isUITest {
            let fallback = Self.defaultDocumentsRoot
            activeRoot = fallback
            isExternal = false
            displayName = Self.defaultDisplayName
            unavailableFolderName = nil
            ShotRenderer.documentsRoot = fallback
            return
        }
        guard let bookmark = defaults.data(forKey: Self.bookmarkKey) else {
            let fallback = Self.defaultDocumentsRoot
            activeRoot = fallback
            isExternal = false
            displayName = Self.defaultDisplayName
            unavailableFolderName = nil
            ShotRenderer.documentsRoot = fallback
            return
        }
        let savedName = defaults.string(forKey: Self.folderNameKey) ?? "External Folder"
        let savedSubpath = defaults.string(forKey: Self.relativeSubpathKey)
        do {
            var isStale = false
            let bookmarkURL = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                                      bookmarkDataIsStale: &isStale)
            let started = bookmarkURL.startAccessingSecurityScopedResource()
            let resolvedURL: URL = {
                if let sub = savedSubpath, !sub.isEmpty {
                    return bookmarkURL.appendingPathComponent(sub, isDirectory: true)
                }
                return bookmarkURL
            }()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), isDir.boolValue else {
                if started { bookmarkURL.stopAccessingSecurityScopedResource() }
                markUnavailable(name: savedName, reason: "folder no longer exists at \(resolvedURL.path)")
                return
            }
            if isStale, let refreshed = try? Self.makeBookmark(for: bookmarkURL) {
                defaults.set(refreshed, forKey: Self.bookmarkKey)
            }
            if started { accessedURL = bookmarkURL }
            activeRoot = resolvedURL
            isExternal = true
            displayName = resolvedURL.lastPathComponent.isEmpty ? savedName : resolvedURL.lastPathComponent
            unavailableFolderName = nil
            ShotRenderer.documentsRoot = resolvedURL
            Diag.log(.roll, "library folder: external “\(displayName)”")
        } catch {
            markUnavailable(name: savedName, reason: error.localizedDescription)
        }
    }

    private func markUnavailable(name: String, reason: String) {
        let fallback = Self.defaultDocumentsRoot
        activeRoot = fallback
        isExternal = false
        displayName = Self.defaultDisplayName
        unavailableFolderName = name
        ShotRenderer.documentsRoot = fallback
        Diag.error(.roll, "external library folder “\(name)” unavailable (\(reason)); using default app folder")
    }

    /// Strips characters that aren't safe in a folder name and trims whitespace.
    nonisolated static func sanitizedFolderName(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned == "." || cleaned == ".." { return "" }
        return cleaned
    }

    /// Saves a persistent security-scoped bookmark to `bookmarkURL` (the exact URL returned by
    /// the iOS folder picker) and activates `bookmarkURL` (or `bookmarkURL/<subpath>` when
    /// creating/opening a named subfolder inside the picked parent folder).
    @discardableResult
    func activateExternalFolder(_ bookmarkURL: URL, subpath: String? = nil,
                                defaults: UserDefaults = .standard) throws -> URL {
        let started = bookmarkURL.startAccessingSecurityScopedResource()
        let cleanSubpath = subpath.map(Self.sanitizedFolderName).flatMap { $0.isEmpty ? nil : $0 }
        let targetURL = cleanSubpath.map { bookmarkURL.appendingPathComponent($0, isDirectory: true) } ?? bookmarkURL
        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
        } catch {
            if started { bookmarkURL.stopAccessingSecurityScopedResource() }
            throw error
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDir), isDir.boolValue else {
            if started { bookmarkURL.stopAccessingSecurityScopedResource() }
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: targetURL.path])
        }
        let bookmark: Data
        do {
            bookmark = try Self.makeBookmark(for: bookmarkURL)
        } catch {
            if started { bookmarkURL.stopAccessingSecurityScopedResource() }
            throw error
        }
        // Release prior external folder access only if it's a different bookmark URL.
        if let old = accessedURL, old.standardizedFileURL != bookmarkURL.standardizedFileURL {
            old.stopAccessingSecurityScopedResource()
            accessedURL = nil
        }
        if started { accessedURL = bookmarkURL }
        let name = targetURL.lastPathComponent.isEmpty ? "Library" : targetURL.lastPathComponent
        defaults.set(bookmark, forKey: Self.bookmarkKey)
        defaults.set(name, forKey: Self.folderNameKey)
        if let cleanSubpath {
            defaults.set(cleanSubpath, forKey: Self.relativeSubpathKey)
        } else {
            defaults.removeObject(forKey: Self.relativeSubpathKey)
        }
        activeRoot = targetURL
        isExternal = true
        displayName = name
        unavailableFolderName = nil
        ShotRenderer.documentsRoot = targetURL
        Diag.log(.roll, "activated external library folder “\(name)”\(cleanSubpath.map { " (subpath \($0))" } ?? "")")
        return targetURL
    }

    /// Switches back to the app's default `Documents/` folder and clears the saved bookmark.
    func resetToDefaultFolder(defaults: UserDefaults = .standard) {
        if let old = accessedURL {
            old.stopAccessingSecurityScopedResource()
            accessedURL = nil
        }
        defaults.removeObject(forKey: Self.bookmarkKey)
        defaults.removeObject(forKey: Self.folderNameKey)
        defaults.removeObject(forKey: Self.relativeSubpathKey)
        let fallback = Self.defaultDocumentsRoot
        activeRoot = fallback
        isExternal = false
        displayName = Self.defaultDisplayName
        unavailableFolderName = nil
        ShotRenderer.documentsRoot = fallback
        Diag.log(.roll, "switched library folder back to default app folder")
    }

    private static func makeBookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }
}

/// Summary of what already exists inside a candidate library folder, used to decide whether
/// picking it should move, connect & restore, create a subfolder, or offer merge choices.
struct LibraryFolderSummary: Equatable, Sendable {
    var shotCount: Int = 0
    var rawFileCount: Int = 0
    var hasAlbums: Bool = false
    var hasSettings: Bool = false
    /// True when the picked folder has no visible files or subfolders at all (so using it
    /// directly without creating a nested subfolder is clean).
    var isEmpty: Bool = true
    /// Non-nil when the user picked a parent folder (e.g. `On My iPhone`) that already contains
    /// a Point & Shoot library subfolder (such as `Point & Shoot Library`).
    var detectedSubpath: String?

    var hasExistingData: Bool {
        shotCount > 0 || rawFileCount > 0 || hasAlbums || hasSettings
    }

    /// Inspects `folder` off the main thread. If `folder` doesn't directly contain a library,
    /// checks immediate child folders (preferring `Point & Shoot Library`) so picking a parent
    /// folder during reinstall auto-discovers the existing library inside it.
    nonisolated static func inspect(at folder: URL, fm: FileManager = .default) -> LibraryFolderSummary {
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        let direct = inspectDirect(at: folder, fm: fm)
        if direct.hasExistingData { return direct }

        // Check `Point & Shoot Library` first, then any other immediate subfolder.
        let suggested = folder.appendingPathComponent(LibraryLocation.suggestedFolderName, isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: suggested.path, isDirectory: &isDir), isDir.boolValue {
            var nested = inspectDirect(at: suggested, fm: fm)
            if nested.hasExistingData {
                nested.detectedSubpath = LibraryLocation.suggestedFolderName
                return nested
            }
        }
        if let children = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) {
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard !child.lastPathComponent.hasPrefix(".") else { continue }
                let dirFlag = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard dirFlag else { continue }
                var nested = inspectDirect(at: child, fm: fm)
                if nested.hasExistingData {
                    nested.detectedSubpath = child.lastPathComponent
                    return nested
                }
            }
        }
        return direct
    }

    private nonisolated static func inspectDirect(at folder: URL, fm: FileManager) -> LibraryFolderSummary {
        var out = LibraryFolderSummary()
        let topEntries = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        out.isEmpty = topEntries.allSatisfy { $0.lastPathComponent.hasPrefix(".") }

        let metaRoot = ShotStore.metadataRoot(in: folder)
        out.hasAlbums = fm.fileExists(atPath: metaRoot.appendingPathComponent(ShotStore.albumsFile).path)
        out.hasSettings = fm.fileExists(atPath: metaRoot.appendingPathComponent(PersistedSettingsStore.fileName).path)
        let shotsRoot = ShotStore.metadataShotsRoot(in: folder)
        if let dirs = try? fm.contentsOfDirectory(at: shotsRoot, includingPropertiesForKeys: nil) {
            for d in dirs where UUID(uuidString: d.lastPathComponent) != nil {
                if fm.fileExists(atPath: d.appendingPathComponent("shot.json").path) {
                    out.shotCount += 1
                }
            }
        }
        for bucket in Shot.StorageBucket.allCases {
            let bDir = folder.appendingPathComponent(bucket.rawValue, isDirectory: true)
            if let files = try? fm.contentsOfDirectory(at: bDir, includingPropertiesForKeys: nil) {
                out.rawFileCount += files.filter { !$0.lastPathComponent.hasPrefix(".") }.count
            }
        }
        return out
    }
}

/// Safe copy-and-verify library transfer between two library roots (`Documents/` ↔ external folder).
/// Never deletes a source file until every destination file has been written and verified by byte
/// count; any error leaves the source completely intact.
enum LibraryTransfer {
    enum Mode: Sendable {
        /// Copy everything from `source` to `destination` (for empty targets), verify every
        /// file's byte count, then optionally remove migrated files from `source`.
        case move(cleanSource: Bool)
        /// Copy only shots/RAWs not already present in `destination`, merge `albums.json` by
        /// album ID, and preserve `destination/Library/settings.json` if it already exists.
        case merge
    }

    struct Result: Equatable, Sendable {
        var copiedFiles: Int = 0
        var skippedFiles: Int = 0
        var mergedAlbums: Int = 0
        var cleanedSource: Bool = false
    }

    nonisolated static func transfer(from source: URL, to destination: URL, mode: Mode,
                                     fm: FileManager = .default,
                                     progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws -> Result {
        guard source.standardizedFileURL != destination.standardizedFileURL else {
            return Result()
        }
        let accessedSrc = source.startAccessingSecurityScopedResource()
        let accessedDst = destination.startAccessingSecurityScopedResource()
        defer {
            if accessedSrc { source.stopAccessingSecurityScopedResource() }
            if accessedDst { destination.stopAccessingSecurityScopedResource() }
        }

        ShotStore.ensureBuckets(in: destination, fm: fm)
        let srcMetaRoot = ShotStore.metadataRoot(in: source)
        let dstMetaRoot = ShotStore.metadataRoot(in: destination)
        let srcShotsRoot = ShotStore.metadataShotsRoot(in: source)
        let dstShotsRoot = ShotStore.metadataShotsRoot(in: destination)
        try fm.createDirectory(at: dstShotsRoot, withIntermediateDirectories: true)

        // 1) Collect all durable files to transfer: RAWs in the 3 buckets + per-shot JSONs.
        struct CopyItem {
            let src: URL
            let dst: URL
            let skipIfExists: Bool
        }
        var items: [CopyItem] = []
        let skipExisting: Bool = {
            if case .merge = mode { return true }
            return false
        }()

        for bucket in Shot.StorageBucket.allCases {
            let sDir = source.appendingPathComponent(bucket.rawValue, isDirectory: true)
            let dDir = destination.appendingPathComponent(bucket.rawValue, isDirectory: true)
            let files = (try? fm.contentsOfDirectory(at: sDir, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
            for f in files where !f.lastPathComponent.hasPrefix(".") {
                let isFile = (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true
                guard isFile else { continue }
                items.append(CopyItem(src: f, dst: dDir.appendingPathComponent(f.lastPathComponent),
                                      skipIfExists: skipExisting))
            }
        }

        let shotDirs = (try? fm.contentsOfDirectory(at: srcShotsRoot, includingPropertiesForKeys: nil)) ?? []
        for sShotDir in shotDirs where UUID(uuidString: sShotDir.lastPathComponent) != nil {
            let dShotDir = dstShotsRoot.appendingPathComponent(sShotDir.lastPathComponent, isDirectory: true)
            // In merge mode, never overwrite an existing shot's metadata folder in destination.
            if skipExisting, fm.fileExists(atPath: dShotDir.appendingPathComponent("shot.json").path) {
                continue
            }
            let files = (try? fm.contentsOfDirectory(at: sShotDir, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
            for f in files where !f.lastPathComponent.hasPrefix(".") {
                let isFile = (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true
                guard isFile else { continue }
                items.append(CopyItem(src: f, dst: dShotDir.appendingPathComponent(f.lastPathComponent),
                                      skipIfExists: skipExisting))
            }
        }

        // Settings file: in merge mode keep destination's settings if present.
        let srcSettings = srcMetaRoot.appendingPathComponent(PersistedSettingsStore.fileName)
        let dstSettings = dstMetaRoot.appendingPathComponent(PersistedSettingsStore.fileName)
        if fm.fileExists(atPath: srcSettings.path) {
            items.append(CopyItem(src: srcSettings, dst: dstSettings, skipIfExists: skipExisting))
        }

        let srcAlbums = srcMetaRoot.appendingPathComponent(ShotStore.albumsFile)
        let dstAlbums = dstMetaRoot.appendingPathComponent(ShotStore.albumsFile)
        let hasSrcAlbums = fm.fileExists(atPath: srcAlbums.path)
        let totalSteps = items.count + (hasSrcAlbums ? 1 : 0)
        progress(0, totalSteps)

        var result = Result()
        var copiedPairs: [(src: URL, dst: URL)] = []
        copiedPairs.reserveCapacity(items.count)

        for (i, item) in items.enumerated() {
            if item.skipIfExists && fm.fileExists(atPath: item.dst.path) {
                result.skippedFiles += 1
                progress(i + 1, totalSteps)
                continue
            }
            try fm.createDirectory(at: item.dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: item.dst.path) {
                try fm.removeItem(at: item.dst)
            }
            try fm.copyItem(at: item.src, to: item.dst)
            try verifySameSize(src: item.src, dst: item.dst, fm: fm)
            copiedPairs.append((item.src, item.dst))
            result.copiedFiles += 1
            progress(i + 1, totalSteps)
        }

        // 2) Albums: copy in move mode; merge cleanly by ID in merge mode.
        if hasSrcAlbums {
            if case .merge = mode, fm.fileExists(atPath: dstAlbums.path) {
                let srcList = ShotStore.readAlbums(at: srcAlbums)
                let dstList = ShotStore.readAlbums(at: dstAlbums)
                let merged = mergeAlbums(existing: dstList, incoming: srcList)
                let data = try AlbumCodec.encode(merged)
                try data.write(to: dstAlbums, options: .atomic)
                result.mergedAlbums = merged.count
            } else {
                if fm.fileExists(atPath: dstAlbums.path) { try fm.removeItem(at: dstAlbums) }
                try fm.copyItem(at: srcAlbums, to: dstAlbums)
                try verifySameSize(src: srcAlbums, dst: dstAlbums, fm: fm)
                copiedPairs.append((srcAlbums, dstAlbums))
                result.copiedFiles += 1
            }
            progress(totalSteps, totalSteps)
        }

        // 3) Optional cleanup of source AFTER every single file is copied and verified.
        if case .move(let cleanSource) = mode, cleanSource {
            for pair in copiedPairs {
                // Re-check destination still exists before removing the source copy.
                if fm.fileExists(atPath: pair.dst.path) {
                    try? fm.removeItem(at: pair.src)
                }
            }
            // Remove empty shot metadata folders left behind in source.
            for sShotDir in shotDirs where UUID(uuidString: sShotDir.lastPathComponent) != nil {
                let remaining = (try? fm.contentsOfDirectory(at: sShotDir, includingPropertiesForKeys: nil)) ?? []
                if remaining.isEmpty { try? fm.removeItem(at: sShotDir) }
            }
            result.cleanedSource = true
        }
        return result
    }

    private nonisolated static func verifySameSize(src: URL, dst: URL, fm: FileManager) throws {
        let srcSize = (try fm.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.int64Value ?? -1
        let dstSize = (try fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.int64Value ?? -2
        guard srcSize >= 0, srcSize == dstSize else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "Copied file size mismatch for \(src.lastPathComponent) (\(dstSize) vs \(srcSize))."
            ])
        }
    }

    /// Merges two album lists non-destructively: existing albums stay first, matching albums
    /// gain any new `shotIDs` and new tries (by try ID), and brand-new albums are appended.
    nonisolated static func mergeAlbums(existing: [Album], incoming: [Album]) -> [Album] {
        var out = existing
        for inc in incoming {
            if let idx = out.firstIndex(where: { $0.id == inc.id }) {
                _ = out[idx].add(inc.shotIDs)
                let knownTries = Set(out[idx].tries.map(\.id))
                for t in inc.tries where !knownTries.contains(t.id) {
                    out[idx].tries.append(t)
                }
            } else {
                out.append(inc)
            }
        }
        if let favIdx = out.firstIndex(where: \.isFavorites), favIdx != 0 {
            let fav = out.remove(at: favIdx)
            out.insert(fav, at: 0)
        }
        return out
    }
}
