import Foundation

/// One alternate non-destructive edit of a `Shot`, stored alongside its main `recipe.json`
/// in `Application Support/Shots/<uuid>/versions.json`. Shares the shot's single RAW original
/// on disk (zero extra RAW storage).
struct EditVersion: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    /// Short label shown on version pills, compare tiles, and share filenames (e.g. "Noir", "Edit 2").
    var name: String
    var recipe: EditRecipe
    var created: Date
    /// Bumped whenever this version's recipe is edited, so cached preview images refresh.
    var revision: Int
    /// Set when this version is a photo's edit in an album's try (`AlbumTry.id`).
    var tryID: UUID?

    init(id: UUID = UUID(), name: String, recipe: EditRecipe, created: Date = Date(), revision: Int = 0,
         tryID: UUID? = nil) {
        self.id = id
        self.name = name
        self.recipe = recipe
        self.created = created
        self.revision = revision
        self.tryID = tryID
    }

    /// Picks a clean default name for a new version: the look's name if one is active
    /// (with a numeric suffix on collision), otherwise "Edit 2", "Edit 3", …
    static func defaultName(for recipe: EditRecipe, existingNames: [String]) -> String {
        let taken = Set(existingNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        if let lookName = Look.displayName(recipe.look), !lookName.isEmpty {
            if !taken.contains(lookName.lowercased()) { return lookName }
            var n = 2
            while taken.contains("\(lookName) \(n)".lowercased()) { n += 1 }
            return "\(lookName) \(n)"
        }
        var n = max(2, existingNames.count + 2)
        while taken.contains("edit \(n)") { n += 1 }
        return "Edit \(n)"
    }

    /// Encodes a list of versions for `versions.json`.
    static func encodeList(_ versions: [EditVersion]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(versions)
    }

    /// Tolerantly decodes `versions.json`: each entry's `recipe` goes through
    /// `EditRecipe.decodeSaved` so new recipe fields never break older saved versions, and
    /// one corrupt entry is skipped rather than losing the whole list.
    static func decodeList(_ data: Data) -> [EditVersion] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        let iso = ISO8601DateFormatter()
        var out: [EditVersion] = []
        out.reserveCapacity(array.count)
        for dict in array {
            guard let recipeObj = dict["recipe"],
                  JSONSerialization.isValidJSONObject(recipeObj),
                  let recipeData = try? JSONSerialization.data(withJSONObject: recipeObj),
                  let recipe = EditRecipe.decodeSaved(recipeData) else { continue }
            let id = (dict["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
            let rawName = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = rawName.isEmpty ? "Edit \(out.count + 2)" : rawName
            let created: Date
            if let str = dict["created"] as? String, let parsed = iso.date(from: str) {
                created = parsed
            } else if let seconds = dict["created"] as? Double {
                created = Date(timeIntervalSinceReferenceDate: seconds)
            } else {
                created = Date()
            }
            let revision = (dict["revision"] as? Int) ?? 0
            let tryID = (dict["tryID"] as? String).flatMap(UUID.init(uuidString:))
            out.append(EditVersion(id: id, name: name, recipe: recipe, created: created, revision: revision,
                                   tryID: tryID))
        }
        return out
    }
}

/// Pure layout rules for multi-version comparison (2, 3, 4+ edits of the same photo).
enum VersionCompareLayout {
    /// Number of columns for the compare grid:
    /// - 2 edits: 1 column stacked upright (big previews), 2 columns side-by-side sideways.
    /// - 3+ edits: 2 columns upright, 3 columns sideways (4 columns when 7+ sideways).
    static func columns(count: Int, sideways: Bool) -> Int {
        guard count > 1 else { return 1 }
        if count == 2 { return sideways ? 2 : 1 }
        if sideways { return count >= 7 ? 4 : 3 }
        return 2
    }
}
