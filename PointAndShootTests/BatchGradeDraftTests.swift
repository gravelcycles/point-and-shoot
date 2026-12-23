import CoreGraphics
import XCTest
@testable import PointAndShoot

/// Unit tests for `BatchGradeDraft`: applying a look or copied grade across a batch
/// without mutating Main, per-photo tweaks/resets, batch-wide look switches, and subset export.
final class BatchGradeDraftTests: XCTestCase {
    private func makeShot() -> Shot {
        Shot(kind: .processed, original: "original.jpg")
    }

    func testLookApplicationPreservesEachShotsCropAndNeverMutatesMain() throws {
        let a = makeShot()
        let b = makeShot()
        var recipeA = EditRecipe()
        recipeA.crop = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        recipeA.exposure = 15
        var recipeB = EditRecipe()
        recipeB.quarterTurns = 1
        let main = [a.id: recipeA, b.id: recipeB]

        let noir = try XCTUnwrap(Look.named("noir"))
        var draft = BatchGradeDraft(shots: [a, b], mainRecipes: main, source: .look(noir))

        XCTAssertEqual(draft.title, "Try Noir")
        XCTAssertEqual(draft.entries.count, 2)
        XCTAssertEqual(draft.entry(for: a.id)?.recipe.look, "noir")
        XCTAssertEqual(draft.entry(for: a.id)?.recipe.crop, recipeA.crop, "crop must be preserved")
        XCTAssertEqual(draft.entry(for: b.id)?.recipe.quarterTurns, 1, "rotation must be preserved")
        XCTAssertFalse(draft.entry(for: a.id)?.tweaked ?? true)

        // Per-photo adjustment inside the batch marks only that shot tweaked and bumps revision.
        var tweaked = try XCTUnwrap(draft.entry(for: a.id)?.recipe)
        tweaked.exposure = 28
        XCTAssertTrue(draft.update(a.id, recipe: tweaked))
        XCTAssertEqual(draft.entry(for: a.id)?.recipe.exposure, 28)
        XCTAssertTrue(draft.entry(for: a.id)?.tweaked ?? false)
        XCTAssertEqual(draft.entry(for: a.id)?.revision, 1)
        XCTAssertFalse(draft.entry(for: b.id)?.tweaked ?? true)

        // Resetting that shot restores the batch look on top of its Main crop.
        XCTAssertTrue(draft.reset(a.id, mainRecipe: recipeA))
        XCTAssertFalse(draft.entry(for: a.id)?.tweaked ?? true)
        XCTAssertEqual(draft.entry(for: a.id)?.recipe.look, "noir")
        XCTAssertEqual(draft.entry(for: a.id)?.recipe.crop, recipeA.crop)
        XCTAssertEqual(draft.entry(for: a.id)?.revision, 2)

        // Original main recipes dictionary is untouched.
        XCTAssertEqual(main[a.id]?.exposure, 15)
        XCTAssertNil(main[a.id]?.look)
    }

    func testCopiedGradeBatchAndSubsetExportItems() {
        let a = makeShot()
        let b = makeShot()
        let c = makeShot()
        var copied = EditRecipe()
        copied.contrast = 35
        copied.warmth = 18
        var draft = BatchGradeDraft(shots: [a, b, c], mainRecipes: [:], source: .copiedGrade(copied))

        let byID = [a.id: a, b.id: b, c.id: c]
        let allItems = draft.exportItems(shotsByID: byID)
        XCTAssertEqual(allItems.count, 3)
        XCTAssertEqual(allItems.map(\.recipe.contrast), [35, 35, 35])

        let subset = draft.exportItems(shotsByID: byID, only: [a.id, c.id])
        XCTAssertEqual(subset.map(\.shot.id), [a.id, c.id])

        // Switching the batch look updates every entry and clears tweaks.
        if let punch = Look.named("punch") {
            _ = draft.update(b.id, recipe: copied)
            XCTAssertTrue(draft.entry(for: b.id)?.tweaked ?? false)
            draft.applyLookToAll(punch, mainRecipes: [:])
            XCTAssertEqual(draft.entries.map(\.recipe.look), ["punch", "punch", "punch"])
            XCTAssertFalse(draft.entries.contains { $0.tweaked })
        }
    }

    func testCurrentSourceAndLiveSwitching() throws {
        let a = makeShot()
        let b = makeShot()
        var mainA = EditRecipe()
        mainA.exposure = 12
        var mainB = EditRecipe()
        mainB.warmth = -10
        let mains = [a.id: mainA, b.id: mainB]
        let byID = [a.id: a, b.id: b]

        // Launching with .current keeps each photo's Main recipe and omits filename labels.
        var draft = BatchGradeDraft(shots: [a, b], mainRecipes: mains, source: .current)
        XCTAssertEqual(draft.title, "Try Grade")
        XCTAssertNil(draft.source.exportLabel)
        XCTAssertEqual(draft.entry(for: a.id)?.recipe.exposure, 12)
        XCTAssertEqual(draft.entry(for: b.id)?.recipe.warmth, -10)
        XCTAssertEqual(draft.exportItems(shotsByID: byID).compactMap(\.label), [])

        // Switching live to a copied grade updates every photo while preserving Main.
        var copied = EditRecipe()
        copied.contrast = 25
        draft.applyCopiedGradeToAll(copied, mainRecipes: mains)
        XCTAssertEqual(draft.entry(for: a.id)?.recipe.contrast, 25)
        XCTAssertEqual(draft.entry(for: b.id)?.recipe.contrast, 25)
        XCTAssertEqual(draft.source.exportLabel, "Copied Grade")

        // Resetting back to Current restores each photo's Main recipe cleanly.
        draft.resetAllToCurrent(mainRecipes: mains)
        XCTAssertEqual(draft.source, .current)
        XCTAssertEqual(draft.entry(for: a.id)?.recipe.exposure, 12)
        XCTAssertEqual(draft.entry(for: b.id)?.recipe.warmth, -10)
        XCTAssertEqual(draft.entry(for: a.id)?.recipe.contrast, 0)
    }
}
