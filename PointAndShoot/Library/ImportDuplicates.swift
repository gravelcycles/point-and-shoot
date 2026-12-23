import UIKit

/// A photo being imported that's already in the library, held in a temporary file until the
/// "Add duplicates?" answer at the end of the import (default: don't add).
struct HeldDuplicate: Equatable, Sendable {
    let file: URL
    let fileExtension: String
    let captured: Date
}

extension ShotStore {
    /// The library photo an import is a copy of: taken within a second of `captured` (EXIF
    /// keeps whole seconds) with an original of exactly `size` bytes.
    func duplicate(ofSize size: Int, captured: Date) -> Shot? {
        shots.first { shot in
            abs(shot.captured.timeIntervalSince(captured)) < 1.5
                && (try? originalURL(for: shot).resourceValues(forKeys: [.fileSizeKey]).fileSize) == size
        }
    }
}

@MainActor
enum ImportDuplicates {
    private static var folder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ImportDuplicates", isDirectory: true)
    }

    private static func heldURL(_ fileExtension: String) -> URL {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
    }

    static func hold(data: Data, fileExtension: String, captured: Date) -> HeldDuplicate? {
        let url = heldURL(fileExtension)
        do { try data.write(to: url) } catch { return nil }
        return HeldDuplicate(file: url, fileExtension: fileExtension, captured: captured)
    }

    static func hold(moving file: URL, captured: Date) -> HeldDuplicate? {
        let ext = file.pathExtension.lowercased()
        let url = heldURL(ext)
        do { try FileManager.default.moveItem(at: file, to: url) } catch { return nil }
        return HeldDuplicate(file: url, fileExtension: ext, captured: captured)
    }

    /// Asks "Add duplicates?" over whatever is on screen (`summary` says what the import did),
    /// then adds them or throws them away. Returns how many were added.
    @discardableResult
    static func resolve(_ held: [HeldDuplicate], summary: String? = nil,
                        store: ShotStore, grade: EditRecipe) async -> Int {
        guard !held.isEmpty else { return 0 }
        let add = await ask(count: held.count, summary: summary)
        var added = 0
        if add { added = await self.add(held, store: store, grade: grade) }
        for item in held { try? FileManager.default.removeItem(at: item.file) }
        Diag.log(.importer, "duplicates: \(held.count) found, \(add ? "added \(added)" : "not added")")
        return added
    }

    static func add(_ held: [HeldDuplicate], store: ShotStore, grade: EditRecipe) async -> Int {
        var added = 0
        for item in held {
            guard let data = try? Data(contentsOf: item.file, options: .mappedIfSafe) else { continue }
            do {
                try await store.add(original: data, fileExtension: item.fileExtension, kind: .imported,
                                    capturePreview: nil, recipe: grade, captured: item.captured)
                added += 1
            } catch {
                Diag.error(.importer, "couldn't add a duplicate", error)
            }
        }
        return added
    }

    static func message(count: Int, summary: String?) -> String {
        let line = count == 1 ? "1 photo is already in Point & Shoot."
                              : "\(count) photos are already in Point & Shoot."
        return [summary, line].compactMap { $0 }.joined(separator: "\n\n")
    }

    private static func ask(count: Int, summary: String?) async -> Bool {
        guard !TestHooks.isUnitTestHost, let top = topViewController(), !(top is UIAlertController) else { return false }
        return await withCheckedContinuation { cont in
            let alert = UIAlertController(title: count == 1 ? "Add Duplicate?" : "Add Duplicates?",
                                          message: message(count: count, summary: summary), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: count == 1 ? "Add It" : "Add Them", style: .default) { _ in
                cont.resume(returning: true)
            })
            let no = UIAlertAction(title: "Don't Add", style: .cancel) { _ in cont.resume(returning: false) }
            alert.addAction(no)
            alert.preferredAction = no
            alert.view.accessibilityIdentifier = "import.duplicates"
            top.present(alert, animated: true)
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
