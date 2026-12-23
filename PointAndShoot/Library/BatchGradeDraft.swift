import Foundation

/// Pure state for trying a Look or copied grade across a set of selected photos without
/// touching their saved Main recipes in `ShotStore`. Each photo holds its own draft
/// `EditRecipe` so you can preview the batch, tweak individual photos inside the batch,
/// and export, share, save to an album, save as Versions, or discard cleanly.
struct BatchGradeDraft: Equatable {
    enum Source: Equatable {
        case current
        case look(Look)
        case copiedGrade(EditRecipe)

        static func == (lhs: Source, rhs: Source) -> Bool {
            switch (lhs, rhs) {
            case (.current, .current): true
            case (.look(let a), .look(let b)): a.id == b.id
            case (.copiedGrade(let a), .copiedGrade(let b)): a == b
            default: false
            }
        }

        var displayName: String {
            switch self {
            case .current: "Current"
            case .look(let look): look.name
            case .copiedGrade(let recipe): Look.displayName(recipe.look) ?? "Copied Grade"
            }
        }

        /// Optional filename / version label (`nil` when keeping each photo's current grade).
        var exportLabel: String? {
            switch self {
            case .current: nil
            case .look, .copiedGrade: displayName
            }
        }

        var isCopiedGrade: Bool {
            if case .copiedGrade = self { return true }
            return false
        }

        func isLook(_ id: String) -> Bool {
            if case .look(let active) = self { return active.id == id }
            return false
        }

        func apply(to mainRecipe: EditRecipe) -> EditRecipe {
            switch self {
            case .current:
                mainRecipe
            case .look(let look):
                mainRecipe.withLook(look)
            case .copiedGrade(let copied):
                copied.look(appliedTo: mainRecipe)
            }
        }
    }

    struct Entry: Identifiable, Equatable {
        let shotID: UUID
        var recipe: EditRecipe
        /// True once the user made per-photo adjustments inside the batch.
        var tweaked = false
        /// Bumped on every edit so preview caches re-render.
        var revision = 0
        var id: UUID { shotID }
    }

    var source: Source
    var entries: [Entry]

    init(shots: [Shot], mainRecipes: [UUID: EditRecipe], source: Source) {
        self.source = source
        self.entries = shots.map { shot in
            let main = mainRecipes[shot.id] ?? EditRecipe()
            return Entry(shotID: shot.id, recipe: source.apply(to: main))
        }
    }

    var title: String {
        switch source {
        case .current: "Try Grade"
        case .look, .copiedGrade: "Try \(source.displayName)"
        }
    }

    func entry(for shotID: UUID) -> Entry? {
        entries.first { $0.shotID == shotID }
    }

    /// Updates one photo's draft recipe inside the batch without affecting Main.
    @discardableResult
    mutating func update(_ shotID: UUID, recipe: EditRecipe) -> Bool {
        guard let idx = entries.firstIndex(where: { $0.shotID == shotID }) else { return false }
        entries[idx].recipe = recipe
        entries[idx].tweaked = true
        entries[idx].revision &+= 1
        return true
    }

    /// Resets one tweaked photo back to the batch's base look/grade (on top of its Main crop/RAW).
    @discardableResult
    mutating func reset(_ shotID: UUID, mainRecipe: EditRecipe) -> Bool {
        guard let idx = entries.firstIndex(where: { $0.shotID == shotID }) else { return false }
        entries[idx].recipe = source.apply(to: mainRecipe)
        entries[idx].tweaked = false
        entries[idx].revision &+= 1
        return true
    }

    /// Switches the whole batch to a different Look while keeping each photo's crop and RAW develop.
    mutating func applyLookToAll(_ look: Look, mainRecipes: [UUID: EditRecipe]) {
        applySourceToAll(.look(look), mainRecipes: mainRecipes)
    }

    /// Applies a copied grade across the whole batch while keeping each photo's crop and RAW develop.
    mutating func applyCopiedGradeToAll(_ copied: EditRecipe, mainRecipes: [UUID: EditRecipe]) {
        applySourceToAll(.copiedGrade(copied), mainRecipes: mainRecipes)
    }

    /// Resets the whole batch back to each photo's current saved Main recipe.
    mutating func resetAllToCurrent(mainRecipes: [UUID: EditRecipe]) {
        applySourceToAll(.current, mainRecipes: mainRecipes)
    }

    private mutating func applySourceToAll(_ newSource: Source, mainRecipes: [UUID: EditRecipe]) {
        source = newSource
        for idx in entries.indices {
            let main = mainRecipes[entries[idx].shotID] ?? entries[idx].recipe
            entries[idx].recipe = newSource.apply(to: main)
            entries[idx].tweaked = false
            entries[idx].revision &+= 1
        }
    }

    /// Builds export items for the whole batch (when `only` is nil or empty) or a chosen subset.
    func exportItems(shotsByID: [UUID: Shot], only subset: Set<UUID>? = nil) -> [ShotExporter.Item] {
        let filter = (subset?.isEmpty == false) ? subset : nil
        return entries.compactMap { entry in
            if let filter, !filter.contains(entry.shotID) { return nil }
            guard let shot = shotsByID[entry.shotID] else { return nil }
            return ShotExporter.Item(shot: shot, recipe: entry.recipe, label: source.exportLabel)
        }
    }
}
