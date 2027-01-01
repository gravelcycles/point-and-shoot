import CoreLocation
import Foundation
import ImageIO
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Getting RAWs in and out of the library:
/// - **Archive RAW** to Photos (the original DNGs, no grades) or to a zip that also carries
///   each shot's grade and record, for backup or moving to another phone.
/// - **Import Archive**: brings such a zip back; shots already in the library are skipped.
/// - **Import RAW Photos**: copies RAWs picked from Photos into the library (asks for
///   Photos access when reading the RAW half of a pair or an edited RAW); the originals stay
///   where they are.
@MainActor
enum ShotArchive {
    /// Files of one shot that go into an archive.
    static let archivedFiles = ["shot.json", "recipe.json", "versions.json", "capture.jpg"]

    // MARK: Archive

    /// The shots' original RAW files into Photos, as plain RAW photos.
    @discardableResult
    static func archiveToPhotos(_ shots: [Shot], store: ShotStore,
                                progress: (Int, Int) -> Void = { _, _ in }) async throws -> Int {
        await store.flushIO()
        var n = 0
        progress(0, shots.count)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        for shot in shots {
            let current = store.shot(shot.id) ?? shot
            let url = ShotRenderer.originalURL(for: current, in: store.dir(current.id))
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let location = shot.latitude.flatMap { lat in shot.longitude.map { CLLocation(latitude: lat, longitude: $0) } }
            if shot.isRAW {
                try await PhotoLibrary.saveRAW(data, fileExtension: url.pathExtension.isEmpty ? "dng" : url.pathExtension,
                                               name: "PS_" + formatter.string(from: shot.captured),
                                               created: shot.captured, location: location)
            } else {
                // A processed original (no RAW was possible): saved as the photo it is.
                try await PhotoLibrary.savePhoto(primary: data, rawCompanion: nil, location: location)
            }
            n += 1
            progress(n, shots.count)
        }
        Diag.log(.save, "archived \(n) RAW to Photos")
        return n
    }

    /// A zip of the shots (original, grade, record, camera preview) in a temporary folder.
    static func makeZip(_ shots: [Shot], store: ShotStore,
                        progress: @escaping (Int, Int) -> Void = { _, _ in }) async throws -> URL {
        await store.flushIO()
        // Originals live in the Files app now, where one can be deleted or renamed: leave that
        // shot out (an archive without its RAW couldn't be imported anyway) rather than fail
        // the whole batch. Only when none is left is there nothing to archive.
        var present: [(shot: Shot, original: URL)] = []
        var missing: URL?
        for shot in shots {
            let current = store.shot(shot.id) ?? shot
            let url = ShotRenderer.originalURL(for: current, in: store.dir(current.id))
            if FileManager.default.fileExists(atPath: url.path) {
                present.append((current, url))
            } else {
                missing = url
                Diag.error(.save, "archive: left out \(current.id.uuidString.prefix(8)), its original is gone (\(current.storedPath ?? current.original))")
            }
        }
        if present.isEmpty, let missing {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: missing.path])
        }
        var files: [(path: String, source: URL)] = []
        var shotOfFile: [Int] = []      // how many shots are complete once each file is written
        for (i, item) in present.enumerated() {
            let current = item.shot
            let metaDir = store.metadataDir(current.id)
            let cacheDir = store.dir(current.id)
            files.append(("\(current.id.uuidString)/\(current.original)", item.original))
            shotOfFile.append(i)
            for name in archivedFiles {
                let sourceDir = (name == "capture.jpg") ? cacheDir : metaDir
                let candidate = sourceDir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    files.append(("\(current.id.uuidString)/\(name)", candidate))
                    shotOfFile.append(i)
                }
            }
            if !shotOfFile.isEmpty, shotOfFile.last == i { shotOfFile[shotOfFile.count - 1] = i + 1 }
        }
        // Include relevant albums & tries (`albums.json` at zip root) so restoring the archive
        // brings back custom albums, Favorites tries, and album try definitions too.
        let archivedIDs = Set(present.map { $0.shot.id })
        let relevantAlbums: [Album] = store.albums.compactMap { album in
            if album.isFavorites {
                let hasFavShot = present.contains { $0.shot.favorite }
                return (hasFavShot || !album.tries.isEmpty) ? album : nil
            }
            let matching = album.shotIDs.filter { archivedIDs.contains($0) }
            guard !matching.isEmpty else { return nil }
            var trimmed = album
            trimmed.shotIDs = matching
            return trimmed
        }
        var tempAlbumsURL: URL?
        if !relevantAlbums.isEmpty, let data = try? AlbumCodec.encode(relevantAlbums) {
            let tmpAlbums = FileManager.default.temporaryDirectory
                .appendingPathComponent("ps-archive-albums-\(UUID().uuidString).json")
            if (try? data.write(to: tmpAlbums)) != nil {
                tempAlbumsURL = tmpAlbums
                files.append((ShotStore.albumsFile, tmpAlbums))
                shotOfFile.append(present.count)
            }
        }
        defer { if let tempAlbumsURL { try? FileManager.default.removeItem(at: tempAlbumsURL) } }

        progress(0, present.count)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        // Earlier archives in tmp can be gigabytes: clear them out first.
        let tmp = FileManager.default.temporaryDirectory
        for old in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        where old.lastPathComponent.hasPrefix("Point & Shoot RAW") && old.pathExtension == "zip" {
            try? FileManager.default.removeItem(at: old)
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Point & Shoot RAW \(formatter.string(from: Date())) (\(present.count)).zip")
        try? FileManager.default.removeItem(at: url)
        let entries = files
        let done = shotOfFile
        let total = present.count
        try await Task.detached(priority: .userInitiated) {
            try ZipArchive.write(entries, to: url) { n in
                let shotsDone = done[n - 1]
                Task { @MainActor in progress(shotsDone, total) }
            }
        }.value
        Diag.log(.save, "archived \(present.count) to a zip")
        return url
    }

    // MARK: Import

    struct ImportResult: Equatable {
        var imported = 0
        var skipped = 0
        var notRAW = 0
        /// Picks whose RAW may sit behind a JPEG/HEIF, unreadable without Photos access.
        var needAccess = 0
        var failed = 0
        /// Already in the library: held until "Add duplicates?" (`ImportDuplicates.resolve`).
        var duplicates: [HeldDuplicate] = []

        var summary: String {
            var parts: [String] = []
            parts.append(imported == 1 ? "1 photo imported" : "\(imported) photos imported")
            if skipped > 0 { parts.append("\(skipped) already in the library") }
            if notRAW > 0 { parts.append("\(notRAW) not RAW") }
            if needAccess > 0 {
                parts.append(needAccess == 1
                             ? "1 needs Photos access (Settings → Point & Shoot → Photos)"
                             : "\(needAccess) need Photos access (Settings → Point & Shoot → Photos)")
            }
            if failed > 0 { parts.append("\(failed) couldn't be read") }
            return parts.joined(separator: " · ")
        }
    }

    /// Brings back a zip made by Archive RAW: each folder is one shot, keeping its id,
    /// date, Keep tag and grade. Shots already in the library (same id) are skipped.
    static func importZip(at url: URL, store: ShotStore,
                          progress: (Int, Int) -> Void = { _, _ in }) async throws -> ImportResult {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        // Parsing, inflating and checking DNGs is heavy: all of it off the main thread. The
        // archive is read (mapped) once.
        let (archive, groups, archivedAlbums) = try await Task.detached(priority: .userInitiated) { () -> (ArchiveData, [ArchivedFolder], [Album]) in
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let allEntries = try ZipArchive.entries(of: data)
            let groups = try Self.folders(in: data).map { ArchivedFolder(name: $0.key, files: $0.value) }
                .sorted { $0.name < $1.name }
            var albums: [Album] = []
            if let entry = allEntries.first(where: { $0.path == ShotStore.albumsFile || $0.path.hasSuffix("/\(ShotStore.albumsFile)") }),
               !entry.path.hasPrefix("__MACOSX/"),
               let albumsData = try? ZipArchive.extract(entry, from: data) {
                albums = AlbumCodec.decode(albumsData)
            }
            return (ArchiveData(data: data), groups, albums)
        }.value
        var result = ImportResult()
        for (index, group) in groups.enumerated() {
            progress(index, groups.count)
            do {
                let files = group.files
                // The small record first: shots already here are skipped without inflating
                // their DNGs.
                let record = await Task.detached(priority: .userInitiated) { () -> Shot? in
                    guard let entry = files["shot.json"],
                          let data = try? ZipArchive.extract(entry, from: archive.data) else { return nil }
                    return try? JSONDecoder().decode(Shot.self, from: data)
                }.value
                guard let record, files[record.original] != nil else {
                    Diag.error(.importer, "archive folder \(group.name.prefix(8)) has no shot record or original")
                    result.failed += 1
                    continue
                }
                if store.shots.contains(where: { $0.id == record.id }) {
                    result.skipped += 1
                    continue
                }
                if store.trash.contains(where: { $0.id == record.id }) {
                    // In the Trash here: restoring the backup means putting it back.
                    store.restore([record.id])
                    result.imported += 1
                    continue
                }
                let parsed = try await Task.detached(priority: .userInitiated) { () -> ParsedShot in
                    let data = archive.data
                    let original = try ZipArchive.extract(files[record.original]!, from: data)
                    let recipe = try files["recipe.json"].flatMap { EditRecipe.decodeSaved(try ZipArchive.extract($0, from: data)) }
                    let preview = try files["capture.jpg"].map { try ZipArchive.extract($0, from: data) }
                    let versions = try files["versions.json"].map { EditVersion.decodeList(try ZipArchive.extract($0, from: data)) } ?? []
                    return ParsedShot(record: record, original: original, recipe: recipe, preview: preview, versions: versions)
                }.value
                let ext = (record.original as NSString).pathExtension
                _ = try await store.add(original: parsed.original, fileExtension: ext.isEmpty ? "dng" : ext,
                                        kind: record.kind, capturePreview: parsed.preview,
                                        recipe: parsed.recipe ?? EditRecipe(), captured: record.captured,
                                        id: record.id,
                                        // Kept in the archive stays kept; otherwise Store New Photos Forever decides.
                                        keep: record.keep ? true : nil,
                                        group: record.groupID.map { (id: $0, zoom: record.groupZoom ?? 1) },
                                        stackUnderexposure: record.stackUnderexposure,
                                        shadowBiasStops: record.shadowBiasStops)
                if record.favorite {
                    store.setFavorite(true, for: [record.id])
                }
                for version in parsed.versions {
                    store.restoreVersion(version, for: record.id)
                }
                result.imported += 1
            } catch {
                Diag.error(.importer, "couldn't import archive folder \(group.name.prefix(8))", error)
                result.failed += 1
            }
        }
        if !archivedAlbums.isEmpty {
            store.mergeAlbums(archivedAlbums)
        }
        Diag.log(.importer, "archive import: \(result.summary)")
        return result
    }

    /// The archive's entries grouped by shot folder. Directory entries and the
    /// `__MACOSX` resource forks Finder adds when re-zipping are skipped.
    nonisolated static func folders(in data: Data) throws -> [String: [String: ZipArchive.Entry]] {
        var byShot: [String: [String: ZipArchive.Entry]] = [:]
        for e in try ZipArchive.entries(of: data) {
            if e.path.hasSuffix("/") || e.path.hasPrefix("__MACOSX/") || e.path.contains("/__MACOSX/") { continue }
            let parts = e.path.split(separator: "/").map(String.init)
            guard parts.count >= 2, !parts.last!.hasPrefix(".") else { continue }
            byShot[parts[parts.count - 2], default: [:]][parts.last!] = e
        }
        return byShot
    }

    /// RAWs picked in the system photo picker, copied into the library with the default
    /// grade. A pick without a RAW (a plain HEIF/JPEG) is skipped: the library is RAW only.
    ///
    /// The picker hands over only a photo's main file: for a RAW+JPEG/HEIF pair (how this
    /// app, Chromagraph and Halide save) that's the JPEG/HEIF, and for a RAW edited in Photos
    /// it can be the edit. Those come from the photo library instead, which needs read access.
    static func importPicked(_ results: [PHPickerResult], store: ShotStore, grade: EditRecipe,
                             progress: (Int, Int) -> Void = { _, _ in }) async -> ImportResult {
        var result = ImportResult()
        for (index, item) in results.enumerated() {
            progress(index, results.count)
            let provider = item.itemProvider
            let pickerRAW = provider.registeredTypeIdentifiers.first { id in
                UTType(id)?.conforms(to: .rawImage) == true
            }
            var picked: (data: Data, fileExtension: String, kind: Shot.Kind, fallbackDate: Date?)?
            if let type = pickerRAW, let data = await loadData(provider, type: type) {
                picked = (data, UTType(type)?.preferredFilenameExtension ?? "dng", .imported, nil)
            }
            if picked == nil, let id = item.assetIdentifier {
                switch await libraryRAW(assetID: id) {
                case .found(let data, let ext, let created):
                    picked = (data, ext, .imported, created)
                case .noAccess:
                    result.needAccess += 1; continue
                case .failed:
                    result.failed += 1; continue
                case .missing:
                    // Not a RAW — check if it's an iPhone Portrait / Next-Gen Portrait HEIC/JPEG
                    // with an embedded Apple hardware depth/disparity map.
                    if let depthPhoto = await libraryDepthPhoto(assetID: id) {
                        picked = (depthPhoto.data, depthPhoto.ext, .processed, depthPhoto.created)
                    }
                }
            }
            if picked == nil {
                // Fallback for picker items without assetIdentifier (e.g. limited picker):
                // check if the provided HEIC/JPEG carries an embedded iPhone depth map.
                let photoTypes = [UTType.heic.identifier, UTType.jpeg.identifier]
                if let type = photoTypes.first(where: { provider.hasItemConformingToTypeIdentifier($0) }),
                   let data = await loadData(provider, type: type),
                   PeopleMask.hasEmbeddedDepth(in: data) {
                    let ext = UTType(type)?.preferredFilenameExtension ?? "heic"
                    picked = (data, ext, .processed, nil)
                }
            }
            guard let picked else {
                if pickerRAW != nil {
                    result.failed += 1
                } else {
                    Diag.log(.importer, "pick has no RAW or iPhone depth map: \(provider.registeredTypeIdentifiers.joined(separator: ", "))")
                    result.notRAW += 1
                }
                continue
            }
            let captured = captureDate(of: picked.data) ?? picked.fallbackDate ?? Date()
            if store.duplicate(of: picked.data, captured: captured) != nil {
                if let held = ImportDuplicates.hold(data: picked.data, fileExtension: picked.fileExtension, captured: captured) {
                    result.duplicates.append(held)
                } else {
                    result.failed += 1
                }
                continue
            }
            do {
                try await store.add(original: picked.data, fileExtension: picked.fileExtension, kind: picked.kind,
                                    capturePreview: nil, recipe: grade, captured: captured)
                result.imported += 1
            } catch {
                Diag.error(.importer, "couldn't import photo from Photos", error)
                result.failed += 1
            }
        }
        Diag.log(.importer, "RAW import: \(result.summary)\(result.duplicates.isEmpty ? "" : " · \(result.duplicates.count) duplicate(s)")")
        return result
    }

    enum LibraryRAW: Equatable {
        case found(Data, String, created: Date?)
        /// The app can't read the photo library (or this photo, under limited access).
        case noAccess
        /// The photo has a RAW resource, but reading or downloading it from Photos failed.
        case failed
        case missing
    }

    /// The RAW behind a picked photo, read from the photo library (asks for access the first
    /// time): the RAW half of a pair, or the original under an edit.
    static func libraryRAW(assetID: String) async -> LibraryRAW {
        let status = await PhotoLibrary.requestReadWrite()
        guard status == .authorized || status == .limited else { return .noAccess }
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: options).firstObject else {
            return status == .limited ? .noAccess : .missing
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = PhotoLibrary.rawResource(for: asset) else {
            Diag.log(.importer, "library photo has no RAW: "
                     + resources.map { "\($0.type.rawValue):\($0.uniformTypeIdentifier)" }.joined(separator: ", "))
            return .missing
        }
        guard let data = await PhotoLibrary.data(for: resource) else { return .failed }
        let rawExt = (resource.originalFilename as NSString).pathExtension.lowercased()
        let utiExt = UTType(resource.uniformTypeIdentifier)
            .flatMap { $0.conforms(to: .rawImage) ? $0.preferredFilenameExtension : nil }
        let ext = (!rawExt.isEmpty && UTType(filenameExtension: rawExt)?.conforms(to: .rawImage) == true)
            ? rawExt
            : (utiExt ?? "dng")
        Diag.log(.importer, "RAW from the photo library (\(resource.type == .alternatePhoto ? "RAW+JPEG pair" : "RAW"), "
                 + "\(resource.uniformTypeIdentifier), \(data.count / 1024) KB)")
        return .found(data, ext, created: asset.creationDate)
    }

    /// Reads the untouched original HEIC/JPEG for an iPhone Portrait / Next-Gen Portrait asset
    /// when it contains an embedded Apple depth/disparity auxiliary map.
    static func libraryDepthPhoto(assetID: String) async -> (data: Data, ext: String, created: Date?)? {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: options).firstObject,
              let resource = PhotoLibrary.primaryPhotoResource(for: asset),
              let data = await PhotoLibrary.data(for: resource),
              PeopleMask.hasEmbeddedDepth(in: data) else {
            return nil
        }
        let rawExt = (resource.originalFilename as NSString).pathExtension.lowercased()
        let utiExt = UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension
        let ext = !rawExt.isEmpty ? rawExt : (utiExt ?? "heic")
        Diag.log(.importer, "iPhone depth photo from library (\(resource.uniformTypeIdentifier), \(data.count / 1024) KB)")
        return (data, ext, asset.creationDate)
    }

    private static func loadData(_ provider: NSItemProvider, type: String) async -> Data? {
        await withCheckedContinuation { cont in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                if let error { Diag.error(.importer, "picker file failed", error) }
                // The file only exists during this callback: read it now.
                cont.resume(returning: url.flatMap { try? Data(contentsOf: $0) })
            }
        }
    }

    /// EXIF DateTimeOriginal (the moment of capture), if the file has it.
    static func captureDate(of data: Data) -> Date? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
              let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any],
              let text = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: text)
    }
}

/// The archive's bytes (memory-mapped), shared read-only between the import's steps.
private struct ArchiveData: @unchecked Sendable {
    let data: Data
}

private struct ArchivedFolder: Sendable {
    let name: String
    let files: [String: ZipArchive.Entry]
}

private struct ParsedShot: @unchecked Sendable {
    let record: Shot
    let original: Data
    let recipe: EditRecipe?
    let preview: Data?
    let versions: [EditVersion]
}

/// The system photo picker, limited to images (uses the shared library so picks carry their
/// asset id for reading the RAW half of pairs or edited RAWs).
struct RAWPicker: UIViewControllerRepresentable {
    let onPick: ([PHPickerResult]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        // With the library, picks carry their asset id (for RAW+JPEG pairs, read from Photos).
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 0
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: ([PHPickerResult]) -> Void
        init(onPick: @escaping ([PHPickerResult]) -> Void) { self.onPick = onPick }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            onPick(results)
        }
    }
}
