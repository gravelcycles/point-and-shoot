import Foundation
import LockedCameraCapture

/// Photos shot from the Lock Screen wait in a system-managed folder; they're moved into the
/// app's own library (`ShotStore`) as soon as iOS makes the folder available.
///
/// Important iOS 18+ behavior: `LockedCameraCaptureManager.shared.sessionContentURLs` can be
/// empty right after the app returns from background or receives `NSUserActivity` — new
/// session folders arrive asynchronously via `sessionContentUpdates` (`.initial` / `.added`).
/// `startObserving()` keeps a persistent listener running for the lifetime of the app.
@MainActor
enum LockedCaptureImporter {
    private static let importedKey = "lockedCapture.imported"
    private static var observerTask: Task<Void, Never>?
    private static var activeImport: Task<Void, Never>?
    private static var needsAnotherPass = false
    /// Known folders reported by `sessionContentUpdates` (in addition to `sessionContentURLs`).
    private static var knownFolders: Set<URL> = []
    /// Maps parked media filename → imported Shot UUID for this app session, so a Lock Screen
    /// "Edit" handoff can jump straight to the photo the user was looking at.
    private static var sessionMap: [String: UUID] = [:]
    /// Continuations waiting for a newly imported Lock Screen shot (from `waitForImport`).
    private static var waiters: [UUID: () -> Void] = [:]

    static func importedShotID(forFileName fileName: String) -> UUID? {
        sessionMap[fileName]
    }

    /// Starts observing `LockedCameraCaptureManager.shared.sessionContentUpdates` once at launch.
    static func startObserving() {
        guard #available(iOS 18.0, *), observerTask == nil else { return }
        Diag.log(.importer, "observing Lock Screen sessionContentUpdates")
        observerTask = Task { @MainActor in
            for await update in LockedCameraCaptureManager.shared.sessionContentUpdates {
                switch update {
                case .initial(let urls):
                    Diag.log(.importer, "sessionContentUpdates initial: \(urls.count) folder(s)")
                    knownFolders.formUnion(urls)
                    await importPending(extraFolders: urls)
                case .added(let url):
                    Diag.log(.importer, "sessionContentUpdates added: \(url.lastPathComponent)")
                    knownFolders.insert(url)
                    await importPending(extraFolders: [url])
                case .removed(let url):
                    Diag.log(.importer, "sessionContentUpdates removed: \(url.lastPathComponent)")
                    knownFolders.remove(url)
                @unknown default:
                    break
                }
            }
        }
    }

    @discardableResult
    static func importPending(extraFolders: [URL] = []) async -> [String: UUID] {
        guard #available(iOS 18.0, *) else { return sessionMap }
        knownFolders.formUnion(extraFolders)
        if let active = activeImport {
            // Another import is already running: wait for it, then run one more pass in case
            // new folders or files arrived while it was in flight.
            needsAnotherPass = true
            await active.value
            if let next = activeImport { await next.value }
            return sessionMap
        }
        let task = Task { @MainActor in
            repeat {
                needsAnotherPass = false
                await runImportPass()
            } while needsAnotherPass
        }
        activeImport = task
        await task.value
        activeImport = nil
        return sessionMap
    }

    /// Waits for a specific Lock Screen handoff shot (`fileName`) to finish arriving via
    /// `sessionContentUpdates` and importing into `ShotStore`.
    static func waitForImport(fileName: String, timeout: Duration = .seconds(4)) async -> UUID? {
        guard #available(iOS 18.0, *) else { return nil }
        startObserving()
        _ = await importPending()
        if let id = sessionMap[fileName] { return id }

        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let remaining = deadline - ContinuousClock.now
            let step = min(remaining, .milliseconds(500))
            if step <= .zero { break }
            await waitForNextImportSignal(maxWait: step)
            if let id = sessionMap[fileName] { return id }
            _ = await importPending()
            if let id = sessionMap[fileName] { return id }
        }
        return sessionMap[fileName]
    }

    private static func waitForNextImportSignal(maxWait: Duration) async {
        let token = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var resumed = false
            let resumeOnce: @MainActor () -> Void = {
                guard !resumed else { return }
                resumed = true
                waiters.removeValue(forKey: token)
                continuation.resume()
            }
            waiters[token] = resumeOnce
            Task { @MainActor in
                try? await Task.sleep(for: maxWait)
                resumeOnce()
            }
        }
    }

    private static func notifyWaiters() {
        let callbacks = Array(waiters.values)
        for cb in callbacks { cb() }
    }

    @available(iOS 18.0, *)
    private static func runImportPass() async {
        var imported = Set(UserDefaults.standard.stringArray(forKey: importedKey) ?? [])
        let manager = LockedCameraCaptureManager.shared
        let folders = Array(Set(manager.sessionContentURLs).union(knownFolders))
            .sorted { $0.path < $1.path }
        Diag.log(.importer, "import check: \(folders.count) folder(s) (live=\(manager.sessionContentURLs.count), tracked=\(knownFolders.count))")
        guard !folders.isEmpty else { return }

        let settings = CameraSettings.load()
        var importedAnyInPass = false

        for folder in folders {
            guard FileManager.default.fileExists(atPath: folder.path) else {
                knownFolders.remove(folder)
                continue
            }
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey], options: [.skipsHiddenFiles])) ?? []
            let mediaFiles = files
                .filter { ["heic", "jpg", "jpeg", "dng"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            Diag.log(.importer, "folder \(folder.lastPathComponent): \(mediaFiles.count) media file(s), \(files.count) total")

            if mediaFiles.isEmpty {
                // Don't invalidate an empty folder that might still be receiving files or
                // sidecars from a live extension session.
                let hasSidecars = files.contains { $0.lastPathComponent.hasSuffix(".meta.json") || $0.pathExtension == "preview" }
                if !hasSidecars,
                   let created = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate),
                   Date().timeIntervalSince(created) > 60 {
                    try? await manager.invalidateSessionContent(at: folder)
                    knownFolders.remove(folder)
                }
                continue
            }

            var everythingImported = true
            for file in mediaFiles {
                let ext = file.pathExtension.lowercased()
                let metaURL = LockedShotSidecar.metaURL(for: file)
                let previewURL = LockedShotSidecar.previewURL(for: file)
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let key = "\(file.lastPathComponent)|\(size)"
                if imported.contains(key) {
                    try? FileManager.default.removeItem(at: file)
                    try? FileManager.default.removeItem(at: metaURL)
                    try? FileManager.default.removeItem(at: previewURL)
                    continue
                }
                guard let data = try? Data(contentsOf: file) else {
                    Diag.error(.importer, "couldn't read Lock Screen shot \(file.lastPathComponent)")
                    // Keep the folder: invalidating it would destroy this shot.
                    everythingImported = false
                    continue
                }
                let sidecar = (try? Data(contentsOf: metaURL)).flatMap { try? JSONDecoder().decode(LockedShotSidecar.self, from: $0) }
                let preview = try? Data(contentsOf: previewURL)
                let kind = Self.resolvedKind(fileExtension: ext, sidecar: sidecar)
                let recipe = Self.resolvedRecipe(sidecar: sidecar, settings: settings)
                let date = sidecar?.captured
                    ?? (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate)
                    ?? Date()
                do {
                    let shot = try await ShotStore.shared.add(original: data,
                                                              fileExtension: ext == "jpeg" ? "jpg" : ext,
                                                              kind: kind,
                                                              capturePreview: preview,
                                                              recipe: recipe,
                                                              captured: date)
                    sessionMap[file.lastPathComponent] = shot.id
                    importedAnyInPass = true
                    imported.insert(key)
                    UserDefaults.standard.set(Array(imported.suffix(500)), forKey: importedKey)
                    try? FileManager.default.removeItem(at: file)
                    try? FileManager.default.removeItem(at: metaURL)
                    try? FileManager.default.removeItem(at: previewURL)
                    Diag.log(.importer, "imported Lock Screen shot \(file.lastPathComponent) (\(kind.rawValue)) → \(shot.id.uuidString.prefix(8))")
                } catch {
                    Diag.error(.importer, "couldn't import Lock Screen shot \(file.lastPathComponent)", error)
                    everythingImported = false
                }
            }
            if everythingImported {
                try? await manager.invalidateSessionContent(at: folder)
                knownFolders.remove(folder)
            }
        }
        if importedAnyInPass {
            notifyWaiters()
        }
    }

    /// Pure resolution helpers (unit-tested).
    static func resolvedKind(fileExtension ext: String, sidecar: LockedShotSidecar?) -> Shot.Kind {
        if let raw = sidecar?.kindRaw, let k = Shot.Kind(rawValue: raw) { return k }
        return ext.lowercased() == "dng" ? .bayerRAW : .processed
    }

    static func resolvedRecipe(sidecar: LockedShotSidecar?, settings: CameraSettings) -> EditRecipe {
        if let sidecar, sidecar.hasCaptureLook {
            var s = settings
            s.captureLook = sidecar.captureLook
            return s.startingGrade ?? EditRecipe()
        }
        return settings.startingGrade ?? EditRecipe()
    }
}
