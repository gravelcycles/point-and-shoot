import Foundation
import LockedCameraCapture

/// Photos shot from the Lock Screen wait in a system-managed folder; they're moved into the
/// app's own library (`ShotStore`) the next time the app opens.
///
/// Runs one import at a time (launch fires both onAppear and scenePhase .active, which used
/// to import every parked shot twice) and remembers what it imported, so a shot that's
/// been imported and then deleted never comes back if its parked file couldn't be removed.
@MainActor
enum LockedCaptureImporter {
    private static var running = false
    private static let importedKey = "lockedCapture.imported"
    /// Maps parked media filename → imported Shot UUID for this app session, so a Lock Screen
    /// "Edit" handoff can jump straight to the photo the user was looking at even if import
    /// already ran on `.active`.
    private static var sessionMap: [String: UUID] = [:]

    static func importedShotID(forFileName fileName: String) -> UUID? {
        sessionMap[fileName]
    }

    @discardableResult
    static func importPending() async -> [String: UUID] {
        guard #available(iOS 18.0, *), !running else { return sessionMap }
        running = true
        defer { running = false }

        var imported = Set(UserDefaults.standard.stringArray(forKey: importedKey) ?? [])
        let manager = LockedCameraCaptureManager.shared
        let settings = CameraSettings.load()
        for folder in manager.sessionContentURLs {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey], options: [.skipsHiddenFiles])) ?? []
            var everythingImported = true
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let ext = file.pathExtension.lowercased()
                guard ["heic", "jpg", "jpeg", "dng"].contains(ext) else { continue }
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
                    imported.insert(key)
                    UserDefaults.standard.set(Array(imported.suffix(500)), forKey: importedKey)
                    try? FileManager.default.removeItem(at: file)
                    try? FileManager.default.removeItem(at: metaURL)
                    try? FileManager.default.removeItem(at: previewURL)
                    Diag.log(.importer, "imported Lock Screen shot \(file.lastPathComponent) (\(kind.rawValue))")
                } catch {
                    Diag.error(.importer, "couldn't import Lock Screen shot \(file.lastPathComponent)", error)
                    everythingImported = false
                }
            }
            if everythingImported {
                try? await manager.invalidateSessionContent(at: folder)
            }
        }
        return sessionMap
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
