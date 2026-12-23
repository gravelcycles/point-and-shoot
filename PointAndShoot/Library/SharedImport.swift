import Foundation

/// Brings in the RAWs the share extension left in `ShareInbox` (shared from Photos with All
/// Photos Data on, or from Files), each with the starting look, like Import RAW. Runs when
/// the app comes to the front; a file is deleted from the inbox once it's in the library.
@MainActor
enum SharedImport {
    private static var running = false

    struct Outcome: Equatable {
        var imported = 0
        /// Already in the library: held for "Add duplicates?".
        var duplicates: [HeldDuplicate] = []
    }

    /// What came in (nothing: none waiting, or an import is already running).
    @discardableResult
    static func importInbox(store: ShotStore = .shared, folder: URL? = ShareInbox.folder) async -> Outcome {
        var outcome = Outcome()
        guard !running, let folder else { return outcome }
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { return outcome }
        running = true
        defer { running = false }
        // At launch the library may still be loading.
        for _ in 0..<50 where !store.isLoaded { try? await Task.sleep(for: .milliseconds(200)) }
        let grade = CameraSettings.load().startingGrade ?? EditRecipe()
        for file in files {
            guard ShareInbox.isRAW(fileName: file.lastPathComponent) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
                Diag.error(.importer, "couldn't read shared RAW \(file.lastPathComponent)")
                continue
            }
            let captured = ShotArchive.captureDate(of: data)
                ?? (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate)
                ?? Date()
            if store.duplicate(ofSize: data.count, captured: captured) != nil {
                if let held = ImportDuplicates.hold(moving: file, captured: captured) {
                    outcome.duplicates.append(held)
                }
                continue
            }
            do {
                try await store.add(original: data, fileExtension: file.pathExtension.lowercased(), kind: .imported,
                                    capturePreview: nil, recipe: grade, captured: captured)
                try? FileManager.default.removeItem(at: file)
                outcome.imported += 1
            } catch {
                Diag.error(.importer, "couldn't import shared RAW \(file.lastPathComponent)", error)
            }
        }
        Diag.log(.importer, "shared RAWs: \(outcome.imported) of \(files.count) imported, "
                 + "\(outcome.duplicates.count) duplicate(s)")
        return outcome
    }

    static func toast(_ count: Int) -> String {
        count == 1 ? "1 shared photo added" : "\(count) shared photos added"
    }
}
