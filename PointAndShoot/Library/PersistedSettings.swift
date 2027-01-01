import Foundation

/// Portable, human-readable app settings saved to `<libraryRoot>/Library/settings.json` so
/// camera preferences, the Default Grade, mask engine choices, and editor preferences survive
/// deleting/reinstalling the app (or moving the library folder to another phone).
///
/// Device-local plumbing (intro seen, local Photos album IDs, Lock Screen dedup IDs) stays
/// in `UserDefaults` and is intentionally excluded here.
struct PersistedSettings: Equatable, Sendable {
    var version: Int = 1
    var updatedAt: Date = Date()
    var camera: CameraSettings = CameraSettings()
    var maskEngine: MaskEngineOptions = MaskEngineOptions()
    var editorLookSet: String = "all"
    var editorShowHistogram: Bool = false
    var editorHiddenExtras: String = ""
}

enum PersistedSettingsStore {
    static let fileName = "settings.json"
    static let editorLookSetKey = "editor.lookSet"
    static let editorShowHistogramKey = "editor.showHistogram"

    private static let writeQueue = DispatchQueue(label: "io.github.gravelcycles.pointandshoot.settingsIO", qos: .utility)

    nonisolated static func fileURL(in libraryRoot: URL) -> URL {
        ShotStore.metadataRoot(in: libraryRoot).appendingPathComponent(fileName)
    }

    /// Snapshots all durable settings currently stored in `defaults`.
    nonisolated static func snapshot(defaults: UserDefaults = .standard, updatedAt: Date? = nil) -> PersistedSettings {
        let camera: CameraSettings = {
            guard let data = defaults.data(forKey: CameraSettings.storageKey) else { return CameraSettings() }
            return CameraSettings.decodeSaved(data) ?? CameraSettings()
        }()
        let ts = defaults.double(forKey: CameraSettings.updatedAtKey)
        let effectiveUpdatedAt = updatedAt ?? (ts > 0 ? Date(timeIntervalSince1970: ts) : Date())
        return PersistedSettings(
            version: 1,
            updatedAt: effectiveUpdatedAt,
            camera: camera,
            maskEngine: MaskEngineOptions.load(defaults),
            editorLookSet: defaults.string(forKey: editorLookSetKey) ?? "all",
            editorShowHistogram: defaults.bool(forKey: editorShowHistogramKey),
            editorHiddenExtras: defaults.string(forKey: EditorExtra.storageKey) ?? ""
        )
    }

    /// Hydrates `UserDefaults` from a decoded `PersistedSettings` file (without triggering a
    /// redundant write-back loop).
    nonisolated static func applyToDefaults(_ bundle: PersistedSettings, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(bundle.camera) {
            defaults.set(data, forKey: CameraSettings.storageKey)
            defaults.set(bundle.updatedAt.timeIntervalSince1970, forKey: CameraSettings.updatedAtKey)
        }
        bundle.maskEngine.saveToDefaultsOnly(defaults)
        defaults.set(bundle.editorLookSet, forKey: editorLookSetKey)
        defaults.set(bundle.editorShowHistogram, forKey: editorShowHistogramKey)
        defaults.set(bundle.editorHiddenExtras, forKey: EditorExtra.storageKey)
    }

    nonisolated static func encode(_ bundle: PersistedSettings) throws -> Data {
        let cameraObj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(bundle.camera))
        let maskObj: [String: Any] = [
            "selectBackend": bundle.maskEngine.selectBackend.rawValue,
            "samEnabled": bundle.maskEngine.samEnabled,
            "depthMLEnabled": bundle.maskEngine.depthMLEnabled,
            "depthPreference": bundle.maskEngine.depthPreference.rawValue,
            "gpuEdgeUpsample": bundle.maskEngine.gpuEdgeUpsample,
            "visionInstances": bundle.maskEngine.visionInstances,
        ]
        let editorObj: [String: Any] = [
            "lookSet": bundle.editorLookSet,
            "showHistogram": bundle.editorShowHistogram,
            "hiddenExtras": bundle.editorHiddenExtras,
        ]
        let root: [String: Any] = [
            "version": bundle.version,
            "updatedAt": ISO8601DateFormatter().string(from: bundle.updatedAt),
            "camera": cameraObj,
            "maskEngine": maskObj,
            "editor": editorObj,
        ]
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    /// Tolerant decode: missing or obsolete fields take defaults; a corrupt subsection is
    /// skipped rather than losing the whole file.
    nonisolated static func decode(_ data: Data) -> PersistedSettings? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var out = PersistedSettings()
        if let v = root["version"] as? Int { out.version = v }
        if let str = root["updatedAt"] as? String, let parsed = ISO8601DateFormatter().date(from: str) {
            out.updatedAt = parsed
        } else if let ts = root["updatedAt"] as? Double {
            out.updatedAt = Date(timeIntervalSince1970: ts)
        }
        if let cameraObj = root["camera"], JSONSerialization.isValidJSONObject(cameraObj),
           let cameraData = try? JSONSerialization.data(withJSONObject: cameraObj),
           let decoded = CameraSettings.decodeSaved(cameraData) {
            out.camera = decoded
        }
        if let maskObj = root["maskEngine"] as? [String: Any] {
            var m = MaskEngineOptions()
            if let raw = maskObj["selectBackend"] as? String, let b = MaskSelectBackend(rawValue: raw) {
                m.selectBackend = b
            }
            if let v = maskObj["samEnabled"] as? Bool { m.samEnabled = v }
            if let v = maskObj["depthMLEnabled"] as? Bool { m.depthMLEnabled = v }
            if let raw = maskObj["depthPreference"] as? String, let p = DepthSourcePreference(rawValue: raw) {
                m.depthPreference = p
            }
            if let v = maskObj["gpuEdgeUpsample"] as? Bool { m.gpuEdgeUpsample = v }
            if let v = maskObj["visionInstances"] as? Bool { m.visionInstances = v }
            out.maskEngine = m
        }
        if let editorObj = root["editor"] as? [String: Any] {
            if let v = editorObj["lookSet"] as? String { out.editorLookSet = v }
            if let v = editorObj["showHistogram"] as? Bool { out.editorShowHistogram = v }
            if let v = editorObj["hiddenExtras"] as? String { out.editorHiddenExtras = v }
        }
        return out
    }

    nonisolated static func read(from libraryRoot: URL) -> PersistedSettings? {
        let url = fileURL(in: libraryRoot)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    @discardableResult
    nonisolated static func writeSync(_ bundle: PersistedSettings, to libraryRoot: URL,
                                      fm: FileManager = .default) -> Bool {
        let dir = ShotStore.metadataRoot(in: libraryRoot)
        let url = dir.appendingPathComponent(fileName)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try encode(bundle)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            Diag.error(.roll, "couldn't write settings.json", error)
            return false
        }
    }

    /// Runs once at app launch (after `LibraryLocation.shared.bootstrap()`):
    /// - If `<libraryRoot>/Library/settings.json` exists and either `UserDefaults` is empty
    ///   (fresh reinstall) or the file is newer, hydrates `UserDefaults` from the file.
    /// - Otherwise (existing phone upgrading to file-backed settings), exports current
    ///   `UserDefaults` into `settings.json` so it's immediately persisted on disk.
    @discardableResult
    nonisolated static func bootstrap(libraryRoot: URL, defaults: UserDefaults = .standard) -> Bool {
        if let disk = read(from: libraryRoot) {
            let hasLocal = defaults.data(forKey: CameraSettings.storageKey) != nil
            let localTS = defaults.double(forKey: CameraSettings.updatedAtKey)
            let diskIsNewer = localTS <= 0 || disk.updatedAt.timeIntervalSince1970 > localTS + 0.5
            if !hasLocal || diskIsNewer {
                applyToDefaults(disk, defaults: defaults)
                Diag.log(.roll, "restored settings from Library/settings.json")
                return true
            }
        }
        let current = snapshot(defaults: defaults)
        writeSync(current, to: libraryRoot)
        return false
    }

    /// Asynchronously mirrors the current durable settings in `UserDefaults` to the active
    /// library folder's `Library/settings.json`. Safe to call from any thread.
    nonisolated static func saveCurrent(libraryRoot: URL? = nil, defaults: UserDefaults = .standard,
                                        updatedAt: Date? = nil) {
        if libraryRoot == nil, TestHooks.isUnitTestHost || TestHooks.isUITest { return }
        let root = libraryRoot ?? ShotRenderer.documentsRoot
        let bundle = snapshot(defaults: defaults, updatedAt: updatedAt)
        writeQueue.async {
            _ = writeSync(bundle, to: root)
        }
    }

    /// Waits for any queued `settings.json` writes to hit disk (used before switching folders).
    nonisolated static func flush() {
        writeQueue.sync {}
    }
}
