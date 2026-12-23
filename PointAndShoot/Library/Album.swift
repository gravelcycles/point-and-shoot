import Foundation

/// A named set of photos inside Point & Shoot (not a Photos album), holding named **tries**:
/// alternate edits across all its photos, side by side with each photo's Main edit.
/// Favorites is the built-in album: its photos are the ones with the heart on
/// (`Shot.favorite`), and it keeps its tries like any other album.
///
/// A try's edit of each photo is that photo's `EditVersion` tagged with the try's id, so it
/// shows in the photo's Versions too, and there's one place an edit lives. Photos added to
/// the album later get the try from its `source` the first time it's shown.
struct Album: Identifiable, Equatable, Sendable {
    static let favoritesID = UUID(uuidString: "FA7E0000-0000-4000-8000-000000000001")!

    var id: UUID
    var name: String
    var created: Date
    /// In the order added. Ignored for Favorites (its photos are the hearted ones).
    var shotIDs: [UUID]
    var tries: [AlbumTry]

    var isFavorites: Bool { id == Self.favoritesID }

    init(id: UUID = UUID(), name: String, created: Date = Date(), shotIDs: [UUID] = [], tries: [AlbumTry] = []) {
        self.id = id
        self.name = name
        self.created = created
        self.shotIDs = shotIDs
        self.tries = tries
    }

    static func favorites() -> Album { Album(id: favoritesID, name: "Favorites") }

    func tryNamed(_ id: UUID) -> AlbumTry? { tries.first { $0.id == id } }

    /// A name not already used by one of this album's tries: "Portra 400", then "Portra 400 2".
    func uniqueTryName(_ base: String) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let wanted = trimmed.isEmpty ? "Try" : trimmed
        let taken = Set(tries.map { $0.name.lowercased() })
        if !taken.contains(wanted.lowercased()) { return wanted }
        var n = 2
        while taken.contains("\(wanted) \(n)".lowercased()) { n += 1 }
        return "\(wanted) \(n)"
    }

    /// Adds photos not already in it, keeping the order they were added in.
    mutating func add(_ ids: [UUID]) -> Int {
        var seen = Set(shotIDs)
        var added = 0
        for id in ids where seen.insert(id).inserted {
            shotIDs.append(id)
            added += 1
        }
        return added
    }
}

/// One try: a grade put onto every photo of an album as a second edit, under a name.
struct AlbumTry: Identifiable, Equatable, Sendable {
    enum Source: Equatable, Sendable {
        /// A look picked from the list (each photo's own crop and RAW develop kept).
        case look(String)
        /// A copied grade pasted on (each photo's own crop and RAW develop kept).
        case grade(EditRecipe)
    }

    var id: UUID
    var name: String
    var created: Date
    var source: Source

    init(id: UUID = UUID(), name: String, created: Date = Date(), source: Source) {
        self.id = id
        self.name = name
        self.created = created
        self.source = source
    }

    /// This try's starting edit of a photo, from the photo's Main edit.
    func apply(to main: EditRecipe) -> EditRecipe {
        switch source {
        case .look(let id):
            guard let look = Look.named(id) else { return main }
            return main.withLook(look)
        case .grade(let grade):
            return grade.look(appliedTo: main)
        }
    }

    /// What a new try from this source is called before it's renamed.
    static func defaultName(for source: Source) -> String {
        switch source {
        case .look(let id): Look.named(id)?.name ?? "Try"
        case .grade(let grade): Look.displayName(grade.look) ?? "Copied Grade"
        }
    }
}

/// Which edit of an album's photos is showing: their Main edits or one of the tries.
enum AlbumEdit: Hashable {
    case main
    case attempt(UUID)
}

/// `albums.json`: written whole, read tolerantly. A grade goes through `EditRecipe.decodeSaved`
/// (new recipe fields never break an old file); an album or try that can't be read is
/// dropped alone, never the file.
enum AlbumCodec {
    static func encode(_ albums: [Album]) throws -> Data {
        let list: [[String: Any]] = try albums.map { album -> [String: Any] in
            [
                "id": album.id.uuidString,
                "name": album.name,
                "created": album.created.timeIntervalSinceReferenceDate,
                "shotIDs": album.shotIDs.map(\.uuidString),
                "tries": try album.tries.map(encodeTry),
            ]
        }
        return try JSONSerialization.data(withJSONObject: ["version": 1, "albums": list], options: [.sortedKeys])
    }

    private static func encodeTry(_ t: AlbumTry) throws -> [String: Any] {
        var out: [String: Any] = [
            "id": t.id.uuidString,
            "name": t.name,
            "created": t.created.timeIntervalSinceReferenceDate,
        ]
        switch t.source {
        case .look(let id):
            out["look"] = id
        case .grade(let grade):
            out["grade"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(grade))
        }
        return out
    }

    static func decode(_ data: Data) -> [Album] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["albums"] as? [[String: Any]] else { return [] }
        return list.compactMap { dict -> Album? in
            guard let id = (dict["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            let name = (dict["name"] as? String) ?? "Album"
            let created = (dict["created"] as? Double).map(Date.init(timeIntervalSinceReferenceDate:)) ?? Date()
            let shots = (dict["shotIDs"] as? [String] ?? []).compactMap(UUID.init(uuidString:))
            let tries = (dict["tries"] as? [[String: Any]] ?? []).compactMap(decodeTry)
            return Album(id: id, name: name, created: created, shotIDs: shots, tries: tries)
        }
    }

    private static func decodeTry(_ dict: [String: Any]) -> AlbumTry? {
        guard let id = (dict["id"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        let source: AlbumTry.Source
        if let look = dict["look"] as? String {
            source = .look(look)
        } else if let obj = dict["grade"], JSONSerialization.isValidJSONObject(obj),
                  let data = try? JSONSerialization.data(withJSONObject: obj),
                  let grade = EditRecipe.decodeSaved(data) {
            source = .grade(grade)
        } else {
            return nil
        }
        let name = (dict["name"] as? String) ?? AlbumTry.defaultName(for: source)
        let created = (dict["created"] as? Double).map(Date.init(timeIntervalSinceReferenceDate:)) ?? Date()
        return AlbumTry(id: id, name: name, created: created, source: source)
    }
}
