import Foundation
import UniformTypeIdentifiers

/// RAWs shared to Point & Shoot from Photos or Files (the share extension) wait here, in a
/// folder both the extension and the app can reach (an App Group), until the app next comes
/// to the front and imports them (`SharedImport`). Sharing needs no Photos permission.
enum ShareInbox {
    /// `group.<app bundle id>`, from the `PSAppGroup` Info.plist key (app and share extension).
    static var groupID: String? {
        Bundle.main.object(forInfoDictionaryKey: "PSAppGroup") as? String
    }

    static var folder: URL? {
        guard let groupID,
              let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { return nil }
        return root.appendingPathComponent("Inbox", isDirectory: true)
    }

    static func isRAW(typeIdentifier: String) -> Bool {
        UTType(typeIdentifier)?.conforms(to: .rawImage) == true
    }

    static func isRAW(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension
        return !ext.isEmpty && UTType(filenameExtension: ext)?.conforms(to: .rawImage) == true
    }

    /// The inbox name for a shared file: unique, keeping the original name and a RAW extension.
    /// `suggested` may come without an extension (Photos gives "IMG_1234").
    static func inboxName(suggested: String?, typeIdentifier: String?, unique: String = UUID().uuidString) -> String {
        var base = (suggested ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
        if base.isEmpty { base = "Shared" }
        if !isRAW(fileName: base) {
            let ext = typeIdentifier.flatMap { UTType($0) }
                .flatMap { $0.conforms(to: .rawImage) ? $0.preferredFilenameExtension : nil } ?? "dng"
            base += "." + ext
        }
        return "\(unique.prefix(8))-\(base)"
    }
}
