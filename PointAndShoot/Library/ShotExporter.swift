import CoreLocation
import Foundation
import Photos

/// Gets shots out of the app: rendered with their grade into the iOS photo library (only
/// add access is needed) or as files for the share sheet.
@MainActor
enum ShotExporter {
    struct Options: Equatable {
        var format: ShotRenderer.ExportFormat = .heif
        /// Longest side; nil = the photo's own size.
        var maxSide: CGFloat? = 2880
        var quality: Double = 1

        init(format: ShotRenderer.ExportFormat = .heif, maxSide: CGFloat? = 2880, quality: Double = 1) {
            self.format = format
            self.maxSide = maxSide
            self.quality = quality
        }

        init(_ s: CameraSettings) {
            format = s.exportFormat
            maxSide = s.exportMaxSide > 0 ? CGFloat(s.exportMaxSide) : nil
            quality = min(max(s.exportQuality, 0.1), 1)
        }
    }

    enum ExportError: LocalizedError {
        case couldNotRender
        var errorDescription: String? { "Couldn't render the photo." }
    }

    /// One rendered export target: a shot paired with the exact grade to render (either its
    /// saved main grade, a saved version, or a temporary batch draft).
    struct Item {
        let shot: Shot
        let recipe: EditRecipe
        /// Optional short suffix for share filenames (e.g. a version name).
        var label: String? = nil
    }

    /// Renders one shot with a specific grade to finished-photo bytes (off the main thread).
    static func render(_ shot: Shot, recipe: EditRecipe, store: ShotStore, options: Options,
                       waitForDevelop: Bool = false) async -> Data? {
        if waitForDevelop {
            // A fresh shot's grade is settled by its first develop (RAW noise reduction, a
            // film look's matched exposure): wait for it, up to a minute.
            for _ in 0..<600 where store.developing.contains(shot.id) {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        let shot = store.shot(shot.id) ?? shot
        let dir = store.dir(shot.id)
        var effective = recipe
        effective.freezeFilmTuning()
        effective = effective.withFilmDevelopExposure(for: shot)
        effective = FilmMigration.migrate(effective, developsFromRAW: shot.isRAW && effective.useRAW).recipe
        let start = Date()
        let data = await Task.detached(priority: .userInitiated) { () -> Data? in
            // Still unsettled (the develop timed out, or a draft recipe): settle it here, the same way.
            let r = (effective.rawInitialized || !shot.isRAW) ? effective
                : ShotRenderer.prepare(effective, shot: shot, in: dir)
            return ShotRenderer.exportData(shot, in: dir, recipe: r, format: options.format,
                                           maxSide: options.maxSide, quality: options.quality)
        }.value
        if let data {
            Diag.log(.save, "rendered export of \(shot.id.uuidString.prefix(8)) (\(shot.kind.rawValue)): \(data.count / 1024) KB in \(Int(Date().timeIntervalSince(start) * 1000)) ms: \(effective.developSummary)")
        } else {
            Diag.error(.save, "couldn't render export of \(shot.id.uuidString.prefix(8))")
        }
        return data
    }

    /// Renders one shot with its saved main grade to finished-photo bytes (off the main thread).
    static func render(_ shot: Shot, store: ShotStore, options: Options) async -> Data? {
        for _ in 0..<600 where store.developing.contains(shot.id) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let current = store.shot(shot.id) ?? shot
        let recipe = store.recipe(for: current.id)
        return await render(current, recipe: recipe, store: store, options: options, waitForDevelop: false)
    }

    /// Saves each `(shot, recipe)` item, rendered, to Photos — optionally into a new or existing album.
    /// Returns how many were saved.
    @discardableResult
    static func exportToPhotos(_ items: [Item], store: ShotStore, options: Options,
                               album: PhotoLibrary.AlbumTarget? = nil,
                               markExported: Bool = true,
                               progress: (Int, Int) -> Void = { _, _ in }) async throws -> Int {
        guard !items.isEmpty else { return 0 }
        let collection: PHAssetCollection?
        if let album {
            collection = try await PhotoLibrary.resolveAlbum(album)
        } else {
            try await PhotoLibrary.ensureAddAccess()
            collection = nil
        }
        var savedIDs: [UUID] = []
        var savedCount = 0
        for (index, item) in items.enumerated() {
            progress(index, items.count)
            guard let data = await render(item.shot, recipe: item.recipe, store: store, options: options) else {
                throw ExportError.couldNotRender
            }
            let location = item.shot.latitude.flatMap { lat in
                item.shot.longitude.map { CLLocation(latitude: lat, longitude: $0) }
            }
            try await PhotoLibrary.saveCopy(data: data, location: location, toAlbum: collection)
            savedCount += 1
            if !savedIDs.contains(item.shot.id) { savedIDs.append(item.shot.id) }
        }
        if markExported, !savedIDs.isEmpty { store.markExported(savedIDs) }
        let dest = album.map { "album \"\($0.title)\"" } ?? "Photos"
        Diag.log(.save, "exported \(savedCount) (\(options.format.label)) to \(dest)")
        return savedCount
    }

    /// Saves each shot (using its saved main grade), rendered, to Photos or an album.
    @discardableResult
    static func exportToPhotos(_ shots: [Shot], store: ShotStore, options: Options,
                               album: PhotoLibrary.AlbumTarget? = nil,
                               progress: (Int, Int) -> Void = { _, _ in }) async throws -> Int {
        guard !shots.isEmpty else { return 0 }
        let collection: PHAssetCollection?
        if let album {
            collection = try await PhotoLibrary.resolveAlbum(album)
        } else {
            try await PhotoLibrary.ensureAddAccess()
            collection = nil
        }
        var saved: [UUID] = []
        for (index, shot) in shots.enumerated() {
            progress(index, shots.count)
            guard let data = await render(shot, store: store, options: options) else { throw ExportError.couldNotRender }
            let location = shot.latitude.flatMap { lat in shot.longitude.map { CLLocation(latitude: lat, longitude: $0) } }
            try await PhotoLibrary.saveCopy(data: data, location: location, toAlbum: collection)
            saved.append(shot.id)
        }
        store.markExported(saved)
        let dest = album.map { "album \"\($0.title)\"" } ?? "Photos"
        Diag.log(.save, "exported \(saved.count) (\(options.format.label)) to \(dest)")
        return saved.count
    }

    /// Clean filename stem for sharing a rendered photo (pure, unit-tested).
    nonisolated static func shareFilename(captured: Date, index: Int, total: Int, label: String? = nil) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        var parts = ["PS-\(formatter.string(from: captured))"]
        if let label {
            let safe = label.trimmingCharacters(in: .whitespacesAndNewlines)
                .map { ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" }
            let collapsed = String(safe).replacingOccurrences(of: "--+", with: "-", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            if !collapsed.isEmpty { parts.append(String(collapsed.prefix(24))) }
        }
        if total > 1 { parts.append("\(index + 1)") }
        return parts.joined(separator: "-")
    }

    /// Rendered files in a temporary folder, for the share sheet, using each item's grade.
    static func shareFiles(_ items: [Item], store: ShotStore, options: Options,
                           progress: (Int, Int) -> Void = { _, _ in }) async -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Share", isDirectory: true)
        await Task.detached(priority: .userInitiated) {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }.value
        var urls: [URL] = []
        for (i, item) in items.enumerated() {
            progress(i, items.count)
            guard let data = await render(item.shot, recipe: item.recipe, store: store, options: options) else { continue }
            let name = shareFilename(captured: item.shot.captured, index: i, total: items.count, label: item.label)
            let url = dir.appendingPathComponent(name).appendingPathExtension(options.format.fileExtension)
            let wrote = await Task.detached(priority: .userInitiated) {
                (try? data.write(to: url)) != nil
            }.value
            if wrote { urls.append(url) }
        }
        return urls
    }

    /// Rendered files in a temporary folder, for the share sheet (saved main grades).
    static func shareFiles(_ shots: [Shot], store: ShotStore, options: Options,
                           progress: (Int, Int) -> Void = { _, _ in }) async -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Share", isDirectory: true)
        await Task.detached(priority: .userInitiated) {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }.value
        var urls: [URL] = []
        for (i, shot) in shots.enumerated() {
            progress(i, shots.count)
            guard let data = await render(shot, store: store, options: options) else { continue }
            let name = shareFilename(captured: shot.captured, index: i, total: shots.count)
            let url = dir.appendingPathComponent(name).appendingPathExtension(options.format.fileExtension)
            let wrote = await Task.detached(priority: .userInitiated) {
                (try? data.write(to: url)) != nil
            }.value
            if wrote { urls.append(url) }
        }
        return urls
    }

    /// Auto Export: once the shot's look has been developed, save it to Photos.
    static func autoExport(_ id: UUID, store: ShotStore, options: Options) async {
        for _ in 0..<600 where store.developing.contains(id) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // Not if it was trashed meanwhile.
        guard let shot = store.shots.first(where: { $0.id == id }) else { return }
        do {
            try await exportToPhotos([shot], store: store, options: options)
        } catch {
            Diag.error(.save, "auto export failed", error)
        }
    }
}
