import Foundation
import ImageIO
import Observation
import QuartzCore
import UIKit

/// The app's own photo library (see `Shot`). The single source of truth for the camera
/// thumbnail, the viewer, the grid and the editor. All state is main-actor; file work and
/// rendering run off the main thread, renders one at a time (`BakeQueue`).
@MainActor
@Observable
final class ShotStore {
    static let shared = ShotStore()

    struct DayGroup: Identifiable, Equatable {
        let day: Date
        var shots: [Shot]
        var id: Date { day }
    }

    let root: URL
    /// Live shots, newest first.
    private(set) var shots: [Shot] = []
    /// Live shots in display order, oldest first (newest at the right / bottom).
    /// Cached here so the viewer, filmstrip and grid don't reverse/copy the array on every render.
    private(set) var orderedShots: [Shot] = []
    /// Live shots grouped by calendar day, oldest first. Cached so swiping/selecting doesn't
    /// recompute `Calendar.startOfDay` across the entire library on every SwiftUI body pass.
    private(set) var dayGroups: [DayGroup] = []
    /// Bumped only when `shots` membership or order changes (add/trash/restore/delete/load),
    /// NOT on per-shot metadata edits (`revision`, `keep`). Lets `.onChange` stay O(1).
    private(set) var membershipVersion: Int = 0
    /// Trashed shots, most recently trashed first.
    private(set) var trash: [Shot] = []
    /// Shots whose graded preview is being rendered (fresh captures, edited grades).
    private(set) var developing: Set<UUID> = []
    private(set) var isLoaded = false
    /// Store New Photos Forever (`CameraSettings.storeForever`): every photo added while it's
    /// on is tagged Keep as it's saved. Photos already in the library keep their countdown.
    /// Set from the setting at launch, on every return to the app and when it's switched.
    var keepsNewPhotos = false

    @ObservationIgnored private(set) var orderedIDs: [UUID] = []
    @ObservationIgnored private var shotIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var trashIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var orderedIndexByID: [UUID: Int] = [:]
    @ObservationIgnored private var dayGroupIndexByID: [UUID: (group: Int, index: Int)] = [:]
    @ObservationIgnored private var recipes: [UUID: EditRecipe] = [:]
    /// Renders queued per shot: "developing" lasts until the last one finishes.
    @ObservationIgnored private var pendingRenders: [UUID: Int] = [:]
    /// Separate byte-bounded caches so full 2048 px previews (~12 MB decoded each) never evict
    /// grid/filmstrip thumbnails or blow past iOS memory limits when swiping through 200+ photos.
    @ObservationIgnored private let thumbCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private let previewCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private var inFlightImages: [NSString: Task<UIImage?, Never>] = [:]
    @ObservationIgnored private var prefetchTask: Task<Void, Never>?
    /// Serial background queue for shot metadata writes & folder removals so async deletes
    /// and subsequent Undos never race on disk and never block the main thread.
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "shotstore.io", qos: .utility)

    init(root: URL? = nil) {
        if let root {
            self.root = root
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.root = support.appendingPathComponent("Shots", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        thumbCache.countLimit = 400
        thumbCache.totalCostLimit = 96 * 1024 * 1024
        previewCache.countLimit = 12
        previewCache.totalCostLimit = 150 * 1024 * 1024
    }

    func dir(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func shot(_ id: UUID) -> Shot? {
        if let i = shotIndexByID[id], i < shots.count, shots[i].id == id { return shots[i] }
        if let i = trashIndexByID[id], i < trash.count, trash[i].id == id { return trash[i] }
        return nil
    }
    func shot(forStringID idString: String?) -> Shot? {
        guard let idString, let id = UUID(uuidString: idString) else { return nil }
        return shot(id)
    }
    func shotIndex(_ id: UUID) -> Int? { shotIndexByID[id] }
    func orderedIndex(_ id: UUID) -> Int? { orderedIndexByID[id] }
    func cachedRecipe(for id: UUID) -> EditRecipe? { recipes[id] }
    var newest: Shot? { shots.first }

    /// Rebuilds O(1) lookup tables, `orderedShots`, and `dayGroups` when library membership changes.
    private func rebuildDerived() {
        let start = CACurrentMediaTime()
        var sIdx: [UUID: Int] = Dictionary(minimumCapacity: shots.count)
        for (i, s) in shots.enumerated() { sIdx[s.id] = i }
        shotIndexByID = sIdx

        var tIdx: [UUID: Int] = Dictionary(minimumCapacity: trash.count)
        for (i, s) in trash.enumerated() { tIdx[s.id] = i }
        trashIndexByID = tIdx

        let ordered = Array(shots.reversed())
        orderedShots = ordered

        var oIDs: [UUID] = []
        oIDs.reserveCapacity(ordered.count)
        var oIdx: [UUID: Int] = Dictionary(minimumCapacity: ordered.count)
        let cal = Calendar.current
        var groups: [DayGroup] = []
        var gIdx: [UUID: (group: Int, index: Int)] = Dictionary(minimumCapacity: ordered.count)
        for (i, s) in ordered.enumerated() {
            oIDs.append(s.id)
            oIdx[s.id] = i
            let day = cal.startOfDay(for: s.captured)
            if groups.last?.day == day {
                let gi = groups.count - 1
                let si = groups[gi].shots.count
                groups[gi].shots.append(s)
                gIdx[s.id] = (gi, si)
            } else {
                let gi = groups.count
                groups.append(DayGroup(day: day, shots: [s]))
                gIdx[s.id] = (gi, 0)
            }
        }
        orderedIDs = oIDs
        orderedIndexByID = oIdx
        dayGroups = groups
        dayGroupIndexByID = gIdx
        membershipVersion &+= 1

        let ms = (CACurrentMediaTime() - start) * 1000
        if ms >= 15 {
            Diag.log(.perf, String(format: "library index (%d shots, %d days) in %.1f ms", shots.count, groups.count, ms))
        }
    }

    /// Propagates a single live shot's in-place metadata update (`revision`, `keep`, `exportedAt`)
    /// to `orderedShots` and `dayGroups` in O(1) without recomputing calendar days or bumping
    /// `membershipVersion`.
    private func syncUpdatedLiveShot(_ shot: Shot) {
        if let oi = orderedIndexByID[shot.id], oi < orderedShots.count, orderedShots[oi].id == shot.id {
            orderedShots[oi] = shot
        }
        if let loc = dayGroupIndexByID[shot.id],
           loc.group < dayGroups.count,
           loc.index < dayGroups[loc.group].shots.count,
           dayGroups[loc.group].shots[loc.index].id == shot.id {
            dayGroups[loc.group].shots[loc.index] = shot
        }
    }

    // MARK: Loading

    private struct DiskLoadResult: Sendable {
        var shots: [Shot]
        var recipes: [UUID: EditRecipe]
        var missingPreviewIDs: Set<UUID>
        var redevelopIDs: Set<UUID>
        var logs: [(Diag.Area, String)]
        var errors: [(Diag.Area, String, Error)]
        var scanMs: Double
        var recipeMs: Double
        var settledCount: Int
        var migratedCount: Int
    }

    /// Reads every shot's record, recipe, and preview status off the main thread, settling
    /// older film exposures and migrating older film engines in the same background pass.
    /// Shots whose preview never finished (the app quit mid-render) are developed again.
    func load() async {
        let totalStart = CACurrentMediaTime()
        let root = self.root
        let result = await Task.detached(priority: .userInitiated) { () -> DiskLoadResult in
            let fm = FileManager.default
            let scanStart = CACurrentMediaTime()
            let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            var loaded: [Shot] = []
            loaded.reserveCapacity(dirs.count)
            var missingPreview: Set<UUID> = []
            for dir in dirs {
                guard let data = try? Data(contentsOf: dir.appendingPathComponent("shot.json")),
                      let shot = try? JSONDecoder().decode(Shot.self, from: data) else { continue }
                loaded.append(shot)
                if shot.trashedAt == nil, !fm.fileExists(atPath: dir.appendingPathComponent("preview.jpg").path) {
                    missingPreview.insert(shot.id)
                }
            }
            let scanMs = (CACurrentMediaTime() - scanStart) * 1000

            let recipeStart = CACurrentMediaTime()
            let encoder = JSONEncoder()
            var loadedRecipes: [UUID: EditRecipe] = Dictionary(minimumCapacity: loaded.count)
            var redevelop: Set<UUID> = []
            var logs: [(Diag.Area, String)] = []
            var errors: [(Diag.Area, String, Error)] = []
            var settledCount = 0
            var migratedCount = 0

            for shot in loaded {
                let shotDir = root.appendingPathComponent(shot.id.uuidString, isDirectory: true)
                let recipeURL = shotDir.appendingPathComponent("recipe.json")
                var r = (try? Data(contentsOf: recipeURL)).flatMap(EditRecipe.decodeSaved) ?? EditRecipe()

                // Film shots still on an earlier build's automatic develop exposure (#42's +1.86,
                // #52's Bayer +0.54) move to the natural one for their scene and RAW type, once.
                if shot.isRAW {
                    let settled = r.withFilmDevelopExposure(for: shot)
                    if settled != r {
                        do {
                            try encoder.encode(settled).write(to: recipeURL, options: .atomic)
                            logs.append((.bake, "film exposure of \(shot.kind.rawValue) shot \(shot.id.uuidString.prefix(8)) (EV100 \(shot.ev100.map { String(format: "%.1f", $0) } ?? "?")): "
                                         + String(format: "%@ → %+.2f EV", r.rawFilmExposure.map { String(format: "%+.2f", $0) } ?? "none",
                                                  settled.rawFilmExposure ?? 0)))
                            r = settled
                            settledCount += 1
                            if shot.trashedAt == nil { redevelop.insert(shot.id) }
                        } catch {
                            errors.append((.editor, "couldn't settle the film exposure of \(shot.id.uuidString.prefix(8))", error))
                        }
                    }
                }

                // Film grades made with older film math move to the current engine once.
                let migrated = FilmMigration.migrate(r, developsFromRAW: shot.isRAW && r.useRAW)
                if migrated.changed {
                    let backup = shotDir.appendingPathComponent(FilmMigration.backupName)
                    do {
                        if !fm.fileExists(atPath: backup.path) {
                            try encoder.encode(r).write(to: backup, options: .atomic)
                        }
                        try encoder.encode(migrated.recipe).write(to: recipeURL, options: .atomic)
                        var sameSliders = migrated.recipe
                        sameSliders.film?.engine = r.film?.engine
                        logs.append((.editor, "grade \(shot.id.uuidString.prefix(8)) moved from film engine \(r.film?.renderEngine ?? 1) to \(FilmRecipe.currentEngine)"
                                     + String(format: " (grey-scale fit error %.3f): ", migrated.toneError) + migrated.recipe.developSummary))
                        if sameSliders != r, shot.trashedAt == nil { redevelop.insert(shot.id) }
                        r = migrated.recipe
                        migratedCount += 1
                    } catch {
                        errors.append((.editor, "couldn't move the grade of \(shot.id.uuidString.prefix(8)) to film engine \(FilmRecipe.currentEngine)", error))
                    }
                }

                loadedRecipes[shot.id] = r
            }
            let recipeMs = (CACurrentMediaTime() - recipeStart) * 1000

            return DiskLoadResult(
                shots: loaded,
                recipes: loadedRecipes,
                missingPreviewIDs: missingPreview,
                redevelopIDs: redevelop,
                logs: logs,
                errors: errors,
                scanMs: scanMs,
                recipeMs: recipeMs,
                settledCount: settledCount,
                migratedCount: migratedCount
            )
        }.value

        let mainStart = CACurrentMediaTime()
        // Merge, don't replace: a shot added (a capture, a Lock Screen import) while the
        // folder was being read is newer than what's on disk, and must neither vanish nor
        // appear twice.
        var byID: [UUID: Shot] = Dictionary(minimumCapacity: result.shots.count + shots.count + trash.count)
        for shot in result.shots { byID[shot.id] = shot }
        for shot in shots + trash { byID[shot.id] = shot }
        for (id, recipe) in result.recipes where recipes[id] == nil {
            recipes[id] = recipe
        }
        let all = Array(byID.values)
        shots = all.filter { $0.trashedAt == nil }.sorted { $0.captured > $1.captured }
        trash = all.filter { $0.trashedAt != nil }.sorted { $0.trashedAt! > $1.trashedAt! }
        rebuildDerived()
        isLoaded = true
        for (area, msg) in result.logs { Diag.log(area, msg) }
        for (area, msg, err) in result.errors { Diag.error(area, msg, err) }
        Diag.log(.roll, "library: \(shots.count) photos, \(trash.count) in trash")
        let known = Set(all.map(\.id))
        Task.detached(priority: .utility) { Self.sweepOrphans(in: root, keeping: known) }
        let toDevelop = result.missingPreviewIDs.union(result.redevelopIDs)
        for id in toDevelop where shotIndexByID[id] != nil && !developing.contains(id) {
            develop(id)
        }
        let mainMs = (CACurrentMediaTime() - mainStart) * 1000
        let totalMs = (CACurrentMediaTime() - totalStart) * 1000
        let mem = Diag.memoryFootprintMB().map { ", mem \($0) MB" } ?? ""
        Diag.log(.perf, String(format: "load: %d shots, %d trash in %.1f ms (scan %.1f ms, recipes %.1f ms, main %.1f ms, settled %d, migrated %d, develop %d%@)",
                               shots.count, trash.count, totalMs, result.scanMs, result.recipeMs, mainMs,
                               result.settledCount, result.migratedCount, toDevelop.count, mem))
    }

    /// Undoes the film-engine migration: every shot with a backup gets its grade from before
    /// the update back (and re-renders), and migration is switched off so it isn't redone.
    /// Returns how many grades were restored.
    @discardableResult
    func restorePreMigrationGrades() -> Int {
        UserDefaults.standard.set(false, forKey: FilmMigration.enabledKey)
        var restored = 0
        for shot in shots + trash {
            let backup = dir(shot.id).appendingPathComponent(FilmMigration.backupName)
            guard let data = try? Data(contentsOf: backup), let r = EditRecipe.decodeSaved(data) else { continue }
            let url = dir(shot.id).appendingPathComponent("recipe.json")
            do {
                try data.write(to: url, options: .atomic)
                try FileManager.default.removeItem(at: backup)
            } catch {
                Diag.error(.editor, "couldn't restore the grade of \(shot.id.uuidString.prefix(8))", error)
                continue
            }
            recipes[shot.id] = r
            restored += 1
            if shots.contains(where: { $0.id == shot.id }) { develop(shot.id) }
        }
        Diag.log(.editor, "restored \(restored) grades from before the film-engine update; migration off")
        return restored
    }

    /// How many shots have a grade backed up from before the film-engine update.
    func preMigrationBackupCount() -> Int {
        (shots + trash).filter {
            FileManager.default.fileExists(atPath: dir($0.id).appendingPathComponent(FilmMigration.backupName).path)
        }.count
    }

    /// Back in the foreground: shots whose graded preview never got rendered (the app was
    /// backgrounded mid-render, where the GPU isn't available) are developed again.
    /// File checks run off the main thread so returning to the app with 200+ photos never stalls UI.
    func redevelopMissing() {
        guard isLoaded else { return }
        let candidates: [(UUID, URL)] = shots.compactMap { shot in
            guard !developing.contains(shot.id) else { return nil }
            return (shot.id, dir(shot.id).appendingPathComponent("preview.jpg"))
        }
        guard !candidates.isEmpty else { return }
        Task {
            let missing = await Task.detached(priority: .utility) { () -> [UUID] in
                let fm = FileManager.default
                return candidates.compactMap { id, url in
                    fm.fileExists(atPath: url.path) ? nil : id
                }
            }.value
            for id in missing where shotIndexByID[id] != nil && !developing.contains(id) {
                develop(id)
            }
        }
    }

    /// Folders with no readable record that are over an hour old: a capture that failed
    /// mid-write. Removed so their DNGs don't fill the phone unseen.
    private nonisolated static func sweepOrphans(in root: URL, keeping ids: Set<UUID>) {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for dir in dirs {
            guard let id = UUID(uuidString: dir.lastPathComponent), !ids.contains(id) else { continue }
            // Only folders that never got a record. One whose record exists but didn't
            // decode (a future format, a read error) is left alone: never delete a real shot.
            if fm.fileExists(atPath: dir.appendingPathComponent("shot.json").path) { continue }
            let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            if Date().timeIntervalSince(modified) > 3600 {
                try? fm.removeItem(at: dir)
                Diag.error(.roll, "removed an incomplete shot folder \(id.uuidString.prefix(8))")
            }
        }
    }

    // MARK: Adding

    /// Stores a capture (or import) and starts rendering its graded preview. Returns as soon
    /// as the files are written: the shot shows (with the camera's preview) right away.
    @discardableResult
    func add(original: Data, fileExtension: String, kind: Shot.Kind, capturePreview: Data?,
             recipe: EditRecipe, captured: Date = Date(),
             id: UUID = UUID(), exposureCheck: RawExposureCheck? = nil,
             stackFrames: Int? = nil, group: (id: UUID, zoom: Double)? = nil,
             compareOf: UUID? = nil, stackUnderexposure: Double? = nil,
             shadowBiasStops: Double? = nil) async throws -> Shot {
        var shot = Shot(id: id, captured: captured, kind: kind, original: "original.\(fileExtension)")
        shot.added = Date()
        shot.keep = keepsNewPhotos
        shot.rawClipped = exposureCheck?.clipped
        shot.rawStopsUnder = exposureCheck?.medianStopsUnder
        shot.stackFrames = stackFrames
        shot.compareOf = compareOf
        shot.stackUnderexposure = stackUnderexposure
        shot.shadowBiasStops = shadowBiasStops
        shot.groupID = group?.id
        shot.groupZoom = group?.zoom
        // A grade made with older film math (an imported archive, a Default Grade) moves to
        // today's, looking the same (`FilmMigration`).
        let recipe = FilmMigration.migrate(recipe, developsFromRAW: kind != .processed && recipe.useRAW).recipe
        let dir = self.dir(id)
        let initialRecord = shot
        let record = try await Task.detached(priority: .userInitiated) { () -> Shot in
            var record = initialRecord
            // Parsing a 25–75 MB DNG's EXIF/GPS properties stays off the main thread.
            record.readMetadata(from: original)
            do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try original.write(to: dir.appendingPathComponent(record.original))
            // The camera's quick preview; for a RAW without one (Lock Screen, imports) the
            // DNG's own embedded preview, so there's always an image and a brightness
            // reference for film looks.
            if let preview = capturePreview ?? (record.isRAW ? ShotRenderer.embeddedPreview(of: original) : nil) {
                try preview.write(to: dir.appendingPathComponent("capture.jpg"))
            }
            try JSONEncoder().encode(recipe).write(to: dir.appendingPathComponent("recipe.json"))
            // Last and atomic: a folder is only a shot once its record is complete.
            try JSONEncoder().encode(record).write(to: dir.appendingPathComponent("shot.json"), options: .atomic)
            } catch {
                // Disk full, say: don't leave a half-written folder (and a 25 MB DNG) behind.
                try? FileManager.default.removeItem(at: dir)
                throw error
            }
            return record
        }.value
        recipes[id] = recipe
        shots.removeAll { $0.id == id }
        trash.removeAll { $0.id == id }
        shots.insert(record, at: 0)
        shots.sort { $0.captured > $1.captured }
        rebuildDerived()
        Diag.log(.save, "stored \(id.uuidString.prefix(8)) \(kind.rawValue) \(original.count / 1024) KB"
                 + (compareOf.map { " (ProRAW to compare with stack \($0.uuidString.prefix(8)))" } ?? ""))
        develop(id)
        return record
    }

    // MARK: Grades

    func recipe(for id: UUID) -> EditRecipe {
        if let r = recipes[id] { return r }
        let url = dir(id).appendingPathComponent("recipe.json")
        let r = (try? Data(contentsOf: url)).flatMap(EditRecipe.decodeSaved) ?? EditRecipe()
        recipes[id] = r
        return r
    }

    /// Saves a new grade and re-renders the shot's preview and thumbnail. False if it
    /// couldn't be written (the editor says so instead of "Saved").
    @discardableResult
    func setRecipe(_ recipe: EditRecipe, for id: UUID) -> Bool {
        var r = recipe
        r.freezeFilmTuning()
        // A film grade develops its RAW at the fixed exposure for its RAW type (picking a
        // look leaves it to the photo), the same as the editor showed.
        if let shot = shot(id) {
            r = r.withFilmDevelopExposure(for: shot)
            // A pasted grade from older film math moves to today's, looking the same.
            r = FilmMigration.migrate(r, developsFromRAW: shot.isRAW && r.useRAW).recipe
        }
        let url = dir(id).appendingPathComponent("recipe.json")
        do { try JSONEncoder().encode(r).write(to: url, options: .atomic) } catch {
            Diag.error(.editor, "couldn't save the grade of \(id.uuidString.prefix(8))", error)
            return false
        }
        recipes[id] = r
        Diag.log(.editor, "grade stored \(id.uuidString.prefix(8)) (\(shot(id)?.kind.rawValue ?? "?")): \(r.developSummary)")
        // Settle the RAW develop too (a shot edited before its first develop finished needs
        // its noise reduction). Brightness is never changed: it comes from the grade.
        develop(id)
        return true
    }

    /// Renders the graded preview and thumbnail, one shot at a time. The grade is settled
    /// first (RAW noise reduction where it has none, a film look's fixed exposure).
    private func develop(_ id: UUID) {
        guard let shot = shot(id) else { return }
        pendingRenders[id, default: 0] += 1
        developing.insert(id)
        let dir = self.dir(id)
        let recipe = recipe(for: id)
        Task {
            let result = await Self.renderPreviews(shot: shot, dir: dir, recipe: recipe)
            // Only if the grade hasn't changed meanwhile: an edit saved while this shot was
            // still developing must never be overwritten by the capture's own settle.
            if let settled = result, settled != recipe, recipes[id] == recipe {
                recipes[id] = settled
                let url = dir.appendingPathComponent("recipe.json")
                do { try JSONEncoder().encode(settled).write(to: url, options: .atomic) } catch {
                    Diag.error(.editor, "couldn't save the settled grade of \(id.uuidString.prefix(8))", error)
                }
            }
            bumpRevision(id)
            let left = (pendingRenders[id] ?? 1) - 1
            pendingRenders[id] = left > 0 ? left : nil
            if left <= 0 { developing.remove(id) }
        }
    }

    private nonisolated static func renderPreviews(shot: Shot, dir: URL, recipe: EditRecipe) async -> EditRecipe? {
        let box = RecipeBox()
        await BakeQueue.shared.run {
            let start = Date()
            let r = ShotRenderer.prepare(recipe, shot: shot, in: dir)
            // Kept even if the render below fails (backgrounded).
            box.value = r
            guard let preview = ShotRenderer.render(shot, in: dir, recipe: r, maxSide: ShotRenderer.previewSide) else {
                Diag.error(.bake, "couldn't render \(shot.id.uuidString.prefix(8))")
                return
            }
            do {
                try ShotRenderer.writeJPEG(preview, to: dir.appendingPathComponent("preview.jpg"), quality: 0.9)
                let thumb = ShotRenderer.scaled(preview, maxSide: ShotRenderer.thumbSide)
                try ShotRenderer.writeJPEG(thumb, to: dir.appendingPathComponent("thumb.jpg"), quality: 0.85)
                Diag.log(.bake, "rendered \(shot.id.uuidString.prefix(8)) (\(shot.kind.rawValue)) in \(Int(Date().timeIntervalSince(start) * 1000)) ms: \(r.developSummary)")
            } catch {
                Diag.error(.bake, "couldn't write the preview of \(shot.id.uuidString.prefix(8))", error)
            }
        }
        return box.value
    }

    private func bumpRevision(_ id: UUID) {
        update(id) { $0.revision += 1 }
    }

    // MARK: Changing shots

    private func update(_ id: UUID, _ change: (inout Shot) -> Void) {
        if let i = shotIndexByID[id], i < shots.count, shots[i].id == id {
            change(&shots[i])
            syncUpdatedLiveShot(shots[i])
            persist(shots[i])
        } else if let i = trashIndexByID[id], i < trash.count, trash[i].id == id {
            change(&trash[i])
            persist(trash[i])
        }
    }

    private func batchUpdate(_ ids: [UUID], _ change: (inout Shot) -> Void) {
        guard !ids.isEmpty else { return }
        if ids.count == 1 {
            update(ids[0], change)
            return
        }
        var updatedShots = shots
        var updatedTrash = trash
        var liveChanged: [Shot] = []
        var trashChanged = false
        for id in ids {
            if let i = shotIndexByID[id], i < updatedShots.count, updatedShots[i].id == id {
                change(&updatedShots[i])
                liveChanged.append(updatedShots[i])
                persist(updatedShots[i])
            } else if let i = trashIndexByID[id], i < updatedTrash.count, updatedTrash[i].id == id {
                change(&updatedTrash[i])
                trashChanged = true
                persist(updatedTrash[i])
            }
        }
        if !liveChanged.isEmpty {
            shots = updatedShots
            for s in liveChanged { syncUpdatedLiveShot(s) }
        }
        if trashChanged { trash = updatedTrash }
    }

    private func persist(_ shot: Shot) {
        let url = dir(shot.id).appendingPathComponent("shot.json")
        ioQueue.sync { Self.writeShot(shot, to: url) }
    }

    private nonisolated static func writeShot(_ shot: Shot, to url: URL) {
        do { try JSONEncoder().encode(shot).write(to: url, options: .atomic) } catch {
            Diag.error(.roll, "couldn't save \(shot.id.uuidString.prefix(8))", error)
        }
    }

    func setKeep(_ keep: Bool, for ids: [UUID]) {
        Diag.measure("setKeep(\(ids.count))", slowThresholdMs: 25) {
            batchUpdate(ids) { $0.keep = keep }
        }
        Diag.log(.roll, "\(keep ? "keep" : "unkeep") \(ids.count)")
    }

    func markExported(_ ids: [UUID]) {
        let now = Date()
        batchUpdate(ids) { $0.exportedAt = now }
    }

    /// Moves shots to the trash synchronously (undoable; purged after `ShotRetention.trashDays`).
    func moveToTrash(_ ids: [UUID], now: Date = Date()) {
        let moved = detachForTrash(ids, now: now)
        guard !moved.isEmpty else { return }
        for (shot, url) in moved { ioQueue.sync { Self.writeShot(shot, to: url) } }
        Diag.log(.delete, "trashed \(moved.count)")
    }

    /// Removes shots from the roll immediately so the user can keep working through it,
    /// persists the trash metadata asynchronously on `ioQueue`, and invokes `onComplete`
    /// on the main actor once finished.
    func moveToTrashAsync(_ ids: [UUID], now: Date = Date(), onComplete: (@MainActor () -> Void)? = nil) {
        let moved = detachForTrash(ids, now: now)
        guard !moved.isEmpty else { return }
        let start = CACurrentMediaTime()
        ioQueue.async {
            for (shot, url) in moved { Self.writeShot(shot, to: url) }
            let ms = Int((CACurrentMediaTime() - start) * 1000)
            Diag.log(.delete, "trashed \(moved.count) async in \(ms) ms")
            if let onComplete {
                Task { @MainActor in onComplete() }
            }
        }
    }

    private func detachForTrash(_ ids: [UUID], now: Date) -> [(Shot, URL)] {
        let set = Set(ids)
        var moved = shots.filter { set.contains($0.id) }
        guard !moved.isEmpty else { return [] }
        shots.removeAll { set.contains($0.id) }
        var writes: [(Shot, URL)] = []
        writes.reserveCapacity(moved.count)
        for i in moved.indices {
            moved[i].trashedAt = now
            writes.append((moved[i], dir(moved[i].id).appendingPathComponent("shot.json")))
        }
        trash.insert(contentsOf: moved, at: 0)
        rebuildDerived()
        return writes
    }

    func restore(_ ids: [UUID], now: Date = Date()) {
        let back = detachForRestore(ids, now: now)
        guard !back.isEmpty else { return }
        for (shot, url) in back { ioQueue.sync { Self.writeShot(shot, to: url) } }
        Diag.log(.delete, "restored \(back.count)")
    }

    /// Restores trashed shots back into the roll immediately and persists on `ioQueue`
    /// (FIFO-ordered after any in-flight `moveToTrashAsync`).
    func restoreAsync(_ ids: [UUID], now: Date = Date(), onComplete: (@MainActor () -> Void)? = nil) {
        let back = detachForRestore(ids, now: now)
        guard !back.isEmpty else { return }
        ioQueue.async {
            for (shot, url) in back { Self.writeShot(shot, to: url) }
            Diag.log(.delete, "restored \(back.count) async")
            if let onComplete {
                Task { @MainActor in onComplete() }
            }
        }
    }

    private func detachForRestore(_ ids: [UUID], now: Date) -> [(Shot, URL)] {
        let set = Set(ids)
        var back = trash.filter { set.contains($0.id) }
        guard !back.isEmpty else { return [] }
        trash.removeAll { set.contains($0.id) }
        var writes: [(Shot, URL)] = []
        writes.reserveCapacity(back.count)
        for i in back.indices {
            back[i].trashedAt = nil
            // Only a shot already past its 30 days gets a fresh 30 from now (or the next
            // sweep would trash it again); an Undo keeps the days it had.
            if !ShotRetention.dueForTrash([back[i]], now: now).isEmpty {
                back[i].restoredAt = now
            }
            writes.append((back[i], dir(back[i].id).appendingPathComponent("shot.json")))
        }
        shots.append(contentsOf: back)
        shots.sort { $0.captured > $1.captured }
        rebuildDerived()
        return writes
    }

    /// Deletes for good synchronously: the files are removed.
    func deleteForever(_ ids: [UUID]) {
        let dirs = detachForDeleteForever(ids)
        guard !dirs.isEmpty else { return }
        ioQueue.sync {
            for url in dirs { try? FileManager.default.removeItem(at: url) }
        }
        Diag.log(.delete, "deleted \(dirs.count) for good")
    }

    /// Removes from memory immediately and deletes the folders on `ioQueue` in the background.
    func deleteForeverAsync(_ ids: [UUID], onComplete: (@MainActor () -> Void)? = nil) {
        let dirs = detachForDeleteForever(ids)
        guard !dirs.isEmpty else { return }
        let start = CACurrentMediaTime()
        ioQueue.async {
            for url in dirs { try? FileManager.default.removeItem(at: url) }
            let ms = Int((CACurrentMediaTime() - start) * 1000)
            Diag.log(.delete, "deleted \(dirs.count) for good async in \(ms) ms")
            if let onComplete {
                Task { @MainActor in onComplete() }
            }
        }
    }

    private func detachForDeleteForever(_ ids: [UUID]) -> [URL] {
        guard !ids.isEmpty else { return [] }
        let set = Set(ids)
        shots.removeAll { set.contains($0.id) }
        trash.removeAll { set.contains($0.id) }
        var dirs: [URL] = []
        dirs.reserveCapacity(ids.count)
        for id in ids {
            recipes[id] = nil
            dirs.append(dir(id))
        }
        rebuildDerived()
        return dirs
    }

    func emptyTrash() { deleteForever(trash.map(\.id)) }
    func emptyTrashAsync(onComplete: (@MainActor () -> Void)? = nil) {
        deleteForeverAsync(trash.map(\.id), onComplete: onComplete)
    }

    /// The 30-day sweep: unkept shots to the trash, old trash deleted. `storeNewForever` is
    /// the Store New Photos Forever setting: it's kept in step (`keepsNewPhotos`), and the
    /// first sweep with it on after the update gives its grace (`graceForStoreForever`).
    func applyRetention(storeNewForever: Bool, now: Date = Date(), defaults: UserDefaults = .standard) {
        keepsNewPhotos = storeNewForever
        graceForStoreForever(settingOn: storeNewForever, now: now, defaults: defaults)
        Diag.measure("applyRetention(\(shots.count))", slowThresholdMs: 25) {
            let toTrash = ShotRetention.dueForTrash(shots, now: now)
            if !toTrash.isEmpty { moveToTrash(toTrash, now: now) }
            let toPurge = ShotRetention.dueForPurge(trash, now: now)
            if !toPurge.isEmpty { deleteForever(toPurge) }
        }
    }

    /// Before 2026-12-17 Store Forever switched the 30-day sweep off for the whole library,
    /// so photos taken while it was on were never tagged Keep. Once, on the first sweep after
    /// the library loads in this version: with the setting on, unkept photos already past
    /// their 30 days get a fresh 30 (`restoredAt`) instead of going to the Trash at once.
    /// Every other photo keeps its countdown.
    static let storeForeverGraceKey = "retention.storeForeverGrace.v1"

    func graceForStoreForever(settingOn: Bool, now: Date = Date(), defaults: UserDefaults = .standard) {
        guard isLoaded, !defaults.bool(forKey: Self.storeForeverGraceKey) else { return }
        defaults.set(true, forKey: Self.storeForeverGraceKey)
        guard settingOn else { return }
        let due = ShotRetention.dueForTrash(shots, now: now)
        guard !due.isEmpty else { return }
        batchUpdate(due) { $0.restoredAt = now }
        Diag.log(.roll, "store forever now covers new photos only: \(due.count) unkept photos past 30 days get a fresh 30")
    }

    // MARK: Images

    enum ImageKind: String { case thumb, preview }

    private func cache(for kind: ImageKind) -> NSCache<NSString, UIImage> {
        kind == .thumb ? thumbCache : previewCache
    }

    private static func cacheKey(_ shot: Shot, _ kind: ImageKind) -> NSString {
        "\(shot.id.uuidString)-\(shot.revision)-\(kind.rawValue)" as NSString
    }

    private nonisolated static func bitmapByteCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage { return max(1, cg.bytesPerRow * cg.height) }
        let w = Int(image.size.width * image.scale)
        let h = Int(image.size.height * image.scale)
        return max(1, w * h * 4)
    }

    /// Downsampled decode for thumbnail fallbacks (`preview.jpg` / `capture.jpg`) so we never
    /// decode a 12 MB 2048 px image just to fill a 36 pt filmstrip or grid cell.
    private nonisolated static func decodeDownsampled(url: URL, maxPixelSize: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
              ] as CFDictionary) else { return nil }
        let img = UIImage(cgImage: cg)
        return img.preparingForDisplay() ?? img
    }

    /// The graded render (the camera's quick preview until it exists). Cached per revision
    /// with byte-cost limits and in-flight deduplication; all disk I/O and decoding run off main.
    func image(_ shot: Shot, _ kind: ImageKind) async -> UIImage? {
        let key = Self.cacheKey(shot, kind)
        let storeCache = cache(for: kind)
        if let cached = storeCache.object(forKey: key) { return cached }
        if let existing = inFlightImages[key] { return await existing.value }

        let dir = self.dir(shot.id)
        let shortID = String(shot.id.uuidString.prefix(8))
        let thumbLimit = Int(ShotRenderer.thumbSide)
        let task = Task<UIImage?, Never> { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) { () -> (image: UIImage, exact: Bool, cost: Int, ms: Double)? in
                let start = CACurrentMediaTime()
                let exactName = "\(kind.rawValue).jpg"
                let candidates = kind == .thumb
                    ? ["thumb.jpg", "preview.jpg", "capture.jpg"]
                    : ["preview.jpg", "capture.jpg"]
                for name in candidates {
                    let url = dir.appendingPathComponent(name)
                    let isExact = (name == exactName)
                    let img: UIImage?
                    if kind == .thumb && !isExact {
                        img = Self.decodeDownsampled(url: url, maxPixelSize: thumbLimit)
                    } else if let raw = UIImage(contentsOfFile: url.path) {
                        img = raw.preparingForDisplay() ?? raw
                    } else {
                        img = nil
                    }
                    if let img {
                        let ms = (CACurrentMediaTime() - start) * 1000
                        return (img, isExact, Self.bitmapByteCost(img), ms)
                    }
                }
                return nil
            }.value
            guard let self else { return decoded?.image }
            self.inFlightImages.removeValue(forKey: key)
            if let decoded {
                if decoded.exact {
                    storeCache.setObject(decoded.image, forKey: key, cost: decoded.cost)
                }
                if decoded.ms >= 45 {
                    let pxW = Int(decoded.image.size.width * decoded.image.scale)
                    let pxH = Int(decoded.image.size.height * decoded.image.scale)
                    Diag.log(.perf, String(format: "slow %@ decode %@: %.1f ms (%d×%d)", kind.rawValue, shortID, decoded.ms, pxW, pxH))
                }
                return decoded.image
            }
            return nil
        }
        inFlightImages[key] = task
        return await task.value
    }

    /// Synchronous cache lookup (no disk), for first frames.
    func cachedImage(_ shot: Shot, _ kind: ImageKind) -> UIImage? {
        cache(for: kind).object(forKey: Self.cacheKey(shot, kind))
    }

    /// Decodes adjacent viewer previews (±1 first, then ±2) in the background so swiping lands
    /// on already-decoded bitmaps instead of reading and decoding 2048 px JPEGs mid-swipe.
    func prefetchPreviews(around orderedIndex: Int, radius: Int = 2) {
        prefetchTask?.cancel()
        let count = orderedShots.count
        guard count > 1, orderedIndex >= 0, orderedIndex < count else { return }
        var targets: [Shot] = []
        targets.reserveCapacity(radius * 2)
        for d in 1...radius {
            if orderedIndex - d >= 0 { targets.append(orderedShots[orderedIndex - d]) }
            if orderedIndex + d < count { targets.append(orderedShots[orderedIndex + d]) }
        }
        let missing = targets.filter { cachedImage($0, .preview) == nil }
        guard !missing.isEmpty else { return }
        prefetchTask = Task(priority: .medium) { [weak self] in
            for shot in missing {
                guard !Task.isCancelled, let self else { return }
                _ = await self.image(shot, .preview)
            }
        }
    }

    func cancelPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
    }
}

/// Carries a settled grade out of a `BakeQueue` job.
private final class RecipeBox: @unchecked Sendable {
    var value: EditRecipe?
}
