import AVFoundation
import CoreLocation
import OSLog
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

enum PhotoLibraryError: LocalizedError {
    case notAuthorized
    case albumNotFound
    case invalidAlbumName

    var errorDescription: String? {
        switch self {
        case .notAuthorized: "Photo library access is off. Enable it in Settings."
        case .albumNotFound: "Couldn't find that album in Photos."
        case .invalidAlbumName: "Enter an album name first."
        }
    }
}

enum PhotoLibrary {
    static func ensureAddAccess() async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch status {
        case .authorized, .limited: return
        case .notDetermined:
            let s = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            if s == .authorized || s == .limited { return }
            throw PhotoLibraryError.notAuthorized
        default:
            throw PhotoLibraryError.notAuthorized
        }
    }

    static func requestReadWrite() async -> PHAuthorizationStatus {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            return await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        return status
    }

    static func ensureReadWriteAccess() async throws {
        let status = await requestReadWrite()
        guard status == .authorized || status == .limited else {
            throw PhotoLibraryError.notAuthorized
        }
    }

    /// Holds the new asset's identifier out of the change block.
    private final class IDBox { var value: String? }

    /// Saves a photo and returns its library identifier. When `rawCompanion` is given,
    /// Photos stores it as a RAW+HEIF/JPEG pair.
    @discardableResult
    static func savePhoto(primary: Data, rawCompanion: Data?, location: CLLocation? = nil) async throws -> String? {
        try await ensureAddAccess()
        // Photos rejects a RAW .alternatePhoto handed over as Data (PHPhotosErrorDomain
        // 3300, seen on device for every RAW+HEIF pair); from a file URL it's accepted,
        // which is what Apple's AVCam sample does. Write the DNG to a temp file and let
        // Photos move it in.
        var rawURL: URL?
        if let rawCompanion {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension("dng")
            try rawCompanion.write(to: url)
            rawURL = url
        }
        defer { if let rawURL { try? FileManager.default.removeItem(at: rawURL) } }

        let box = IDBox()
        do {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.location = location
            request.addResource(with: .photo, data: primary, options: nil)
            if let rawURL {
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = true
                request.addResource(with: .alternatePhoto, fileURL: rawURL, options: options)
            }
            box.value = request.placeholderForCreatedAsset?.localIdentifier
        }
        } catch {
            Diag.error(.save, "Photos save failed (\(primary.count / 1024) KB\(rawCompanion.map { " + RAW \($0.count / 1024) KB" } ?? ""))", error)
            throw error
        }
        return box.value
    }

    /// Saves a RAW file on its own (Archive RAW), labelled as a RAW for Photos and for
    /// every app that imports from it. Handed over as bytes with no type or name, Photos
    /// can file a DNG as a plain TIFF; RAW importers (Chromagraph's "Import RAW", our own)
    /// then find no RAW in it and fail. So: a `.dng` file, typed com.adobe.raw-image, with
    /// a camera-style file name and the shot's date and place.
    @discardableResult
    static func saveRAW(_ data: Data, fileExtension: String = "dng", name: String,
                        created: Date? = nil, location: CLLocation? = nil) async throws -> String? {
        try await ensureAddAccess()
        let ext = fileExtension.lowercased()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let type = UTType(filenameExtension: ext).flatMap { $0.conforms(to: .rawImage) ? $0 : nil }
            ?? UTType("com.adobe.raw-image")!
        let box = IDBox()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.location = location
                if let created { request.creationDate = created }
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = type.identifier
                options.originalFilename = "\(name).\(ext.uppercased())"
                options.shouldMoveFile = true
                request.addResource(with: .photo, fileURL: url, options: options)
                box.value = request.placeholderForCreatedAsset?.localIdentifier
            }
        } catch {
            Diag.error(.save, "Photos RAW save failed (\(data.count / 1024) KB, \(type.identifier))", error)
            throw error
        }
        return box.value
    }

    @discardableResult
    static func saveCopy(data: Data, location: CLLocation? = nil,
                         toAlbum album: PHAssetCollection? = nil) async throws -> String? {
        if album == nil {
            try await ensureAddAccess()
        } else {
            try await ensureReadWriteAccess()
        }
        let box = IDBox()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.location = location
            request.addResource(with: .photo, data: data, options: nil)
            if let placeholder = request.placeholderForCreatedAsset {
                box.value = placeholder.localIdentifier
                if let album {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                }
            }
        }
        return box.value
    }

    // MARK: Albums

    /// A user-created album in the iOS Photos library.
    struct AlbumInfo: Identifiable, Equatable, Hashable {
        let id: String
        let title: String
        let count: Int
        /// When its newest photo was taken (nil: empty album).
        var newest: Date? = nil
    }

    /// Photos albums this app saved to, most recent first (local identifiers).
    private static let recentAlbumsKey = "photos.recentAlbums"

    static var recentAlbumIDs: [String] {
        UserDefaults.standard.stringArray(forKey: recentAlbumsKey) ?? []
    }

    static func noteAlbumUsed(_ id: String) {
        let ids = [id] + recentAlbumIDs.filter { $0 != id }
        UserDefaults.standard.set(Array(ids.prefix(10)), forKey: recentAlbumsKey)
    }

    /// The picker's Recent section: albums this app saved to last, then (Photos doesn't tell
    /// apps which albums you used last) the albums holding your newest photos.
    static func recentAlbums(_ albums: [AlbumInfo], savedTo: [String], limit: Int = 5) -> [AlbumInfo] {
        let byID = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var picked = savedTo.compactMap { byID[$0] }
        let newestFirst = albums.filter { $0.newest != nil }.sorted { $0.newest! > $1.newest! }
        for album in newestFirst where !picked.contains(album) { picked.append(album) }
        return Array(picked.prefix(limit))
    }

    /// Where an album export saves: an existing Photos album, or a new one to create.
    enum AlbumTarget: Equatable {
        case existing(id: String, title: String)
        case create(title: String)

        /// Display title (trimmed).
        var title: String {
            switch self {
            case .existing(_, let title): title
            case .create(let title): title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    /// Lists user-created regular albums in Photos, sorted alphabetically. Requires read-write
    /// access (iOS add-only permission cannot read albums).
    static func userAlbums() async throws -> [AlbumInfo] {
        try await ensureReadWriteAccess()
        return await Task.detached(priority: .userInitiated) {
            let fetched = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            var albums: [AlbumInfo] = []
            albums.reserveCapacity(fetched.count)
            fetched.enumerateObjects { collection, _, _ in
                guard let title = collection.localizedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty else { return }
                let count = PHAsset.fetchAssets(in: collection, options: nil).count
                let newestOnly = PHFetchOptions()
                newestOnly.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                newestOnly.fetchLimit = 1
                let newest = PHAsset.fetchAssets(in: collection, options: newestOnly).firstObject?.creationDate
                albums.append(AlbumInfo(id: collection.localIdentifier, title: title, count: count, newest: newest))
            }
            return albums.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        }.value
    }

    /// Finds an existing album or creates a new one in Photos, ready to receive saved exports.
    static func resolveAlbum(_ target: AlbumTarget) async throws -> PHAssetCollection {
        try await ensureReadWriteAccess()
        switch target {
        case .existing(let id, _):
            guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else {
                throw PhotoLibraryError.albumNotFound
            }
            noteAlbumUsed(id)
            return collection
        case .create(let rawTitle):
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw PhotoLibraryError.invalidAlbumName }
            // Reuse an existing regular album with the same name rather than creating duplicates.
            let existing = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            var match: PHAssetCollection?
            existing.enumerateObjects { collection, _, stop in
                if let existingTitle = collection.localizedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                   existingTitle.caseInsensitiveCompare(title) == .orderedSame {
                    match = collection
                    stop.pointee = true
                }
            }
            if let match {
                noteAlbumUsed(match.localIdentifier)
                return match
            }

            let box = IDBox()
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                box.value = request.placeholderForCreatedAssetCollection.localIdentifier
            }
            guard let id = box.value,
                  let created = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else {
                throw PhotoLibraryError.albumNotFound
            }
            Diag.log(.save, "created Photos album \"\(title)\"")
            noteAlbumUsed(id)
            return created
        }
    }

    static func toggleFavorite(_ asset: PHAsset) async throws {
        let newValue = !asset.isFavorite
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: asset).isFavorite = newValue
        }
    }

    /// iOS shows its own "Delete Photo?" confirmation.
    static func delete(_ asset: PHAsset) async throws {
        try await delete([asset])
    }

    /// One system "Delete N Photos?" confirmation for the whole batch.
    ///
    /// Always asks Photos to delete exactly what was tapped; it never silently skips (a
    /// pre-check that wrongly reported photos as already gone made Delete do nothing). Only
    /// if Photos refuses does it look for items deleted elsewhere meanwhile and retry with
    /// the rest.
    /// What happened to a delete, in words the user can screenshot. Every path is visible:
    /// a delete that silently did nothing on device (twice) is what this is for.
    enum DeleteOutcome {
        case deleted
        /// The user tapped Don't Allow on iOS's prompt.
        case kept
        case failed(String)
    }

    /// Deletes and reports the outcome. A "cancelled" error that comes back too fast for a
    /// person to have answered means iOS never showed its prompt: reported as a failure.
    ///
    /// On device (iOS 18, Limited Photos access) iOS sometimes never answers a delete: no
    /// prompt, no callback, and later Photos requests stall too (also reported on Apple's
    /// forums). So: one delete at a time (a second tap used to stack more stuck requests),
    /// and `onStall` fires if iOS hasn't answered after `stallAfter` seconds.
    @MainActor
    static func deleteReporting(_ assets: [PHAsset], stallAfter: Double = 8,
                                onStall: @escaping @MainActor () -> Void = {}) async -> DeleteOutcome {
        let ids = assets.map { String($0.localIdentifier.prefix(8)) }.joined(separator: ",")
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue
        Diag.log(.delete, "delete \(assets.count) [\(ids)] · \(Diag.permissionSummary())")
        guard !assets.isEmpty else { return .failed("Nothing to delete") }
        guard !deleteInFlight else {
            Diag.error(.delete, "ignored: iOS hasn't answered the previous delete yet")
            return .failed("iOS hasn't answered the previous delete yet")
        }
        deleteInFlight = true
        defer { deleteInFlight = false }
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: .seconds(stallAfter))
            guard !Task.isCancelled else { return }
            Diag.error(.delete, "no answer from iOS after \(Int(stallAfter)) s (the delete request hasn't returned) · \(Diag.permissionSummary())")
            onStall()
        }
        defer { watchdog.cancel() }
        let start = Date()
        do {
            try await delete(assets)
            Diag.log(.delete, "deleted \(assets.count) in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
            return .deleted
        } catch {
            let ns = error as NSError
            let elapsed = Date().timeIntervalSince(start)
            Diag.error(.delete, "delete failed after \(Int(elapsed * 1000)) ms: \(ns.localizedDescription) (\(ns.domain) \(ns.code))")
            if isUserCancel(error) && elapsed > 0.8 { return .kept }
            let access = ["not asked", "restricted", "denied", "full", "limited"][min(max(status, 0), 4)]
            let what = isUserCancel(error) ? "iOS didn't show its delete prompt" : ns.localizedDescription
            return .failed("\(what) (\(ns.domain) \(ns.code), Photos access: \(access))")
        }
    }

    /// Limited Photos access: iOS's own picker for which photos the app may see. Shown from
    /// the topmost screen; the roll's change observer picks up the new selection.
    @MainActor
    static func chooseLimitedPhotos() {
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController }).first else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        Diag.log(.perms, "showing the limited-library picker")
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top) { ids in
            Diag.log(.perms, "limited-library picker closed: \(ids.count) newly chosen")
        }
    }

    /// A delete is waiting for iOS (main actor).
    @MainActor private static var deleteInFlight = false

    static func delete(_ assets: [PHAsset]) async throws {
        guard !assets.isEmpty else { return }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                Diag.log(.delete, "change block ran (asking iOS to delete \(assets.count))")
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            }
        } catch where !isUserCancel(error) {
            let live = assets.filter { !isGone($0) }
            guard !live.isEmpty, live.count < assets.count else { throw error }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(live as NSArray)
            }
        }
    }

    /// True when the asset no longer exists in the library (deleted here, in Photos, on
    /// another device, or moved to Recently Deleted).
    /// Only consulted after an operation fails, never to decide whether to try.
    static func isGone(_ asset: PHAsset) -> Bool {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        return PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: options).count == 0
    }

    /// The user tapping "Don't Allow"/"Cancel" on the system confirmation isn't an error.
    static func isUserCancel(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == PHPhotosErrorDomain && ns.code == PHPhotosError.userCancelled.rawValue
    }

    /// Exports originals for several assets (for one share sheet).
    static func exportForSharing(_ assets: [PHAsset]) async -> [URL] {
        var urls: [URL] = []
        for asset in assets {
            if let url = await exportForSharing(asset) { urls.append(url) }
        }
        return urls
    }

    static func hasRAW(_ asset: PHAsset) -> Bool {
        PHAssetResource.assetResources(for: asset).contains(where: isRAWResource)
    }

    /// The RAW half of a RAW+processed pair always sits in the `.alternatePhoto` slot; a
    /// RAW-only asset is recognised by its type (Photos doesn't label every DNG
    /// "com.adobe.raw-image": the CI test DNG came back with another UTI).
    static func isRAWResource(_ r: PHAssetResource) -> Bool {
        if r.type == .alternatePhoto { return true }
        if UTType(r.uniformTypeIdentifier)?.conforms(to: .rawImage) == true { return true }
        let uti = r.uniformTypeIdentifier.lowercased()
        return uti.contains("raw-image") || uti.contains("dng")
    }

    /// Writes the original file (HEIC/JPEG/DNG, full quality and metadata) to a temp
    /// URL for the share sheet.
    static func exportForSharing(_ asset: PHAsset) async -> URL? {
        let result: (Data, String)? = await withCheckedContinuation { cont in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .current
            options.deliveryMode = .highQualityFormat
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, uti, _, _ in
                if let data, let uti { cont.resume(returning: (data, uti)) } else { cont.resume(returning: nil) }
            }
        }
        guard let result else { return nil }
        let (data, uti) = result
        let ext = UTType(uti)?.preferredFilenameExtension ?? "jpg"
        let name = (PHAssetResource.assetResources(for: asset).first?.originalFilename as NSString?)?
            .deletingPathExtension ?? "Photo"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).\(ext)")
        try? FileManager.default.removeItem(at: url)
        do {
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    /// The RAW behind an asset: the RAW half of a RAW+JPEG/HEIF pair, or a RAW-only asset's
    /// own file (also the original under an edit made in Photos).
    static func rawResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first { $0.type == .alternatePhoto } ?? resources.first(where: isRAWResource)
    }

    /// The untouched original processed photo resource (`.photo`: HEIC/JPEG) behind an asset,
    /// preserving embedded iPhone Portrait / Next-Gen Portrait disparity maps and mattes.
    static func primaryPhotoResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first { $0.type == .photo }
    }

    /// Fetches the bytes of a Photos resource (downloading from iCloud if needed).
    static func data(for resource: PHAssetResource) async -> Data? {
        await withCheckedContinuation { cont in
            var data = Data()
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            PHAssetResourceManager.default().requestData(for: resource, options: options) { chunk in
                data.append(chunk)
            } completionHandler: { error in
                if let error {
                    Diag.error(.importer, "couldn't read Photos resource \(resource.uniformTypeIdentifier)", error)
                    cont.resume(returning: nil)
                } else {
                    cont.resume(returning: data)
                }
            }
        }
    }

    /// Fetches the RAW (DNG) bytes behind an asset if it has any.
    static func rawData(for asset: PHAsset) async -> Data? {
        guard let rawResource = rawResource(for: asset) else { return nil }
        return await data(for: rawResource)
    }
}
