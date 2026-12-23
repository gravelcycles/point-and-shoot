import SwiftUI

/// Non-destructive batch preview workspace: applies a Look or copied grade to a set of
/// selected photos without modifying their saved Main grades in `ShotStore`. Browse the
/// rendered results in Grid or full-screen Swipe, hold-to-compare against Main, tap Edit to
/// fine-tune any individual photo inside the batch, and export all or a subset to Photos,
/// JPEG, a Photos Album, Share, saved Versions, or Main.
struct BatchTryGradeView: View {
    let shots: [Shot]
    let store: ShotStore
    let camera: CameraController

    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    enum Mode: String, CaseIterable, Identifiable {
        case grid = "Grid"
        case swipe = "Swipe"
        var id: String { rawValue }
    }

    @State private var draft: BatchGradeDraft
    @State private var mode: Mode = .grid
    @State private var activeID: UUID
    @State private var selecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var showMainCompare = false
    @State private var showAlbumPicker = false
    @State private var confirmApplyMain = false
    @State private var editingShot: Shot?
    @State private var editPending = false
    @State private var share: ShareItem?
    @State private var working = false
    @State private var progress: BatchProgress?
    @State private var notice: (id: UUID, text: String)?
    /// Session-scoped preview cache (freed automatically when the workspace closes).
    @State private var previewCache = BatchPreviewCache()

    init(shots: [Shot], source: BatchGradeDraft.Source, store: ShotStore, camera: CameraController) {
        self.shots = shots
        self.store = store
        self.camera = camera
        var mainRecipes: [UUID: EditRecipe] = Dictionary(minimumCapacity: shots.count)
        for shot in shots { mainRecipes[shot.id] = store.recipe(for: shot.id) }
        _draft = State(initialValue: BatchGradeDraft(shots: shots, mainRecipes: mainRecipes, source: source))
        _activeID = State(initialValue: shots.first?.id ?? UUID())
    }

    private var sideways: Bool { verticalSizeClass == .compact }

    private var shotsByID: [UUID: Shot] {
        var map: [UUID: Shot] = Dictionary(minimumCapacity: shots.count)
        for shot in shots { map[shot.id] = store.shot(shot.id) ?? shot }
        return map
    }

    private var activeShot: Shot? { shotsByID[activeID] ?? shots.first }
    private var activeEntry: BatchGradeDraft.Entry? { draft.entry(for: activeID) ?? draft.entries.first }

    /// Subset when selecting (if any checked), otherwise every photo in the batch.
    private var targetSubset: Set<UUID>? {
        selecting && !selectedIDs.isEmpty ? selectedIDs : nil
    }

    private var targetCount: Int {
        targetSubset?.count ?? draft.entries.count
    }

    private func currentMainRecipes() -> [UUID: EditRecipe] {
        var map: [UUID: EditRecipe] = Dictionary(minimumCapacity: shots.count)
        for shot in shots { map[shot.id] = store.recipe(for: shot.id) }
        return map
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if mode == .grid {
                    gridView
                } else {
                    swipeView
                }

                if let progress {
                    ProgressPill(progress: progress)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 16)
                } else if let notice {
                    Toast(text: notice.text)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, 12)
                        .transition(.opacity)
                }
            }
            .navigationTitle(draft.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) { bottomBar }
            // One presentation per anchor view.
            .background {
                Color.clear.fullScreenCover(item: $editingShot, onDismiss: {
                    if ScreenOrientation.screen == .editor { ScreenOrientation.screen = .viewer }
                }) { shot in
                    let initial = draft.entry(for: shot.id)?.recipe ?? store.recipe(for: shot.id)
                    EditorView(shot: shot, store: store, defaultGrade: camera.settings.savedDefaultGrade,
                               initialRecipe: initial,
                               editBadge: "BATCH DRAFT",
                               onCommit: { updated in
                                   draft.update(shot.id, recipe: updated)
                               },
                               onSetDefault: { grade in
                                   camera.update {
                                       $0.defaultGrade = grade
                                       if grade.look == nil || Look.named(grade.look) != nil {
                                           $0.captureLook = grade.look
                                       }
                                   }
                               }) { _ in
                        flash("Adjusted in batch (Main unchanged)")
                    }
                }
                Color.clear.sheet(isPresented: $showAlbumPicker) {
                    AlbumPickerSheet(count: targetCount, defaultFormat: camera.settings.exportFormat) { target, format in
                        exportBatch(to: target, format: format)
                    }
                    .presentationDetents([.medium, .large])
                }
                Color.clear.sheet(item: $share) { item in
                    ActivityView(items: item.urls)
                        .presentationDetents([.medium, .large])
                        .ignoresSafeArea()
                }
            }
        }
        .tint(.tan)
        .preferredColorScheme(.dark)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if selecting {
                Button("Cancel") {
                    withAnimation(.snappy(duration: 0.2)) { selecting = false }
                    selectedIDs = []
                }
                .accessibilityIdentifier("batchTry.cancelSelect")
            } else {
                Button("Done") { dismiss() }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("batchTry.close")
            }
        }
        ToolbarItem(placement: .principal) {
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 140)
            .accessibilityIdentifier("batchTry.mode")
        }
        ToolbarItem(placement: .topBarTrailing) {
            if selecting {
                Button(selectedIDs.count == draft.entries.count ? "Deselect All" : "Select All") {
                    selectedIDs = selectedIDs.count == draft.entries.count ? [] : Set(draft.entries.map(\.shotID))
                }
            } else {
                Button("Select") {
                    mode = .grid
                    withAnimation(.snappy(duration: 0.2)) { selecting = true }
                }
                .accessibilityIdentifier("batchTry.select")
            }
        }
    }

    // MARK: Grid & Swipe Views

    private var gridView: some View {
        let cols = Array(repeating: GridItem(.flexible(), spacing: 6), count: sideways ? 4 : 2)
        return ScrollView {
            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.tan)
                Text(selecting && !selectedIDs.isEmpty
                     ? "\(selectedIDs.count) of \(draft.entries.count) selected · Main untouched"
                     : "\(draft.entries.count == 1 ? "1 photo" : "\(draft.entries.count) photos") · Main untouched")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 8)
            .padding(.bottom, 2)

            LazyVGrid(columns: cols, spacing: 6) {
                ForEach(draft.entries) { entry in
                    if let shot = shotsByID[entry.shotID] {
                        BatchDraftTile(
                            shot: shot,
                            entry: entry,
                            store: store,
                            cache: previewCache,
                            selecting: selecting,
                            isSelected: selectedIDs.contains(entry.shotID),
                            onTap: {
                                if selecting {
                                    if selectedIDs.contains(entry.shotID) { selectedIDs.remove(entry.shotID) }
                                    else { selectedIDs.insert(entry.shotID) }
                                    Haptics.selectionChanged()
                                } else {
                                    activeID = entry.shotID
                                    withAnimation(.snappy(duration: 0.2)) { mode = .swipe }
                                }
                            },
                            onEdit: { openEditor(for: shot) }
                        )
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
    }

    private var swipeView: some View {
        ZStack(alignment: .topTrailing) {
            TabView(selection: $activeID) {
                ForEach(draft.entries) { entry in
                    if let shot = shotsByID[entry.shotID] {
                        BatchDraftFullPage(
                            shot: shot,
                            entry: entry,
                            store: store,
                            cache: previewCache,
                            showMain: showMainCompare && activeID == entry.shotID
                        )
                        .tag(entry.shotID)
                    }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))

            if let entry = activeEntry {
                HStack(spacing: 8) {
                    if entry.tweaked {
                        Text("Tweaked")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.tan, in: Capsule())
                    }
                    if showMainCompare {
                        Text("Main")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }
                .padding(.top, 10).padding(.trailing, 14)
            }
        }
    }

    // MARK: Bottom Bar (Live Look Rail + 1-Tap Action Dock)

    private var bottomBar: some View {
        let disabled = targetCount == 0 || working
        return VStack(spacing: 4) {
            if mode == .swipe, let shot = activeShot, let entry = activeEntry {
                HStack(spacing: 10) {
                    Button { openEditor(for: shot) } label: {
                        Label("Adjust", systemImage: "slider.horizontal.3")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 13).frame(height: 36)
                            .background(Color.white.opacity(0.14), in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle())
                    .disabled(working || editPending)
                    .accessibilityIdentifier("batchTry.adjust")

                    if entry.tweaked {
                        Button {
                            _ = draft.reset(shot.id, mainRecipe: store.recipe(for: shot.id))
                            Haptics.impact(.light)
                            flash("Reset to batch grade")
                        } label: {
                            Label("Reset", systemImage: "arrow.counterclockwise")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("batchTry.resetOne")
                    }

                    Spacer()

                    // Hold to compare this draft against the photo's saved Main grade.
                    HStack(spacing: 5) {
                        Image(systemName: showMainCompare ? "square.split.2x1.fill" : "square.split.2x1")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Main")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(showMainCompare ? .black : .white)
                    .padding(.horizontal, 11).frame(height: 34)
                    .background(showMainCompare ? Color.tan : Color.white.opacity(0.14), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .onLongPressGesture(minimumDuration: 0, maximumDistance: 60, pressing: { pressing in
                        if pressing && !showMainCompare { Haptics.selectionChanged() }
                        showMainCompare = pressing
                    }, perform: {})
                    .accessibilityLabel("Hold to compare with Main")
                }
                .padding(.horizontal, 14)
            }

            if !selecting {
                liveGradeStrip
            }

            HStack(spacing: 0) {
                Button {
                    Haptics.selectionChanged()
                    showAlbumPicker = true
                } label: {
                    dockLabel("Album", icon: "rectangle.stack.badge.plus")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("batchTry.album")

                Button { exportBatch() } label: {
                    dockLabel("Export", icon: "square.and.arrow.down", tint: .tan)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button { exportBatch() } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
                    Button { exportBatch(format: .jpeg) } label: { Label("Save as JPEG", systemImage: "doc.richtext") }
                    Button { showAlbumPicker = true } label: { Label("Save to Album…", systemImage: "rectangle.stack.badge.plus") }
                }
                .accessibilityIdentifier("batchTry.export")

                Button { shareBatch() } label: {
                    dockLabel("Share", icon: "square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("batchTry.share")

                Button { saveAsVersions() } label: {
                    dockLabel("Versions", icon: "plus.square.on.square")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("batchTry.saveVersions")

                Button { confirmApplyMain = true } label: {
                    dockLabel("Apply", icon: "checkmark.circle")
                }
                .buttonStyle(.plain)
                .confirmationDialog(
                    targetCount == 1 ? "Apply grade to Main?" : "Apply grade to \(targetCount) Main photos?",
                    isPresented: $confirmApplyMain,
                    titleVisibility: .visible
                ) {
                    Button("Apply to Main") { applyToMain() }
                    Button("Save as Versions Instead") { saveAsVersions() }
                } message: {
                    Text("Updates each photo's Main edit in your roll, or save as alternate Versions to keep Main untouched.")
                }
                .accessibilityIdentifier("batchTry.applyMain")
            }
            .opacity(disabled ? 0.35 : 1)
            .disabled(disabled)
            .padding(.horizontal, 6)
        }
        .padding(.vertical, 6)
        .background(.bar)
    }

    /// 1-tap live Look & Grade strip: switches the entire batch without leaving the workspace
    /// or touching any photo's Main recipe.
    private var liveGradeStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                gradeChip(title: "Current", active: draft.source == .current, id: "batchTry.source.current") {
                    draft.resetAllToCurrent(mainRecipes: currentMainRecipes())
                    Haptics.selectionChanged()
                }

                if let copied = EditClipboard.recipe {
                    let isCopied: Bool = {
                        if case .copiedGrade = draft.source { return true }
                        return false
                    }()
                    gradeChip(title: "Copied", icon: "doc.on.clipboard", active: isCopied,
                              id: "batchTry.source.copied") {
                        draft.applyCopiedGradeToAll(copied, mainRecipes: currentMainRecipes())
                        Haptics.selectionChanged()
                    }
                }

                ForEach(Look.all) { look in
                    let isActive: Bool = {
                        if case .look(let active) = draft.source { return active.id == look.id }
                        return false
                    }()
                    gradeChip(title: look.name, active: isActive, id: "batchTry.look.\(look.id)") {
                        draft.applyLookToAll(look, mainRecipes: currentMainRecipes())
                        Haptics.selectionChanged()
                    }
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private func gradeChip(title: String, icon: String? = nil, active: Bool, id: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 13, weight: active ? .bold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? .black : .white)
            .padding(.horizontal, 12).frame(height: 34)
            .background(active ? Color.tan : Color.white.opacity(0.13), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(working)
        .accessibilityIdentifier(id)
    }

    private func dockLabel(_ title: String, icon: String, tint: Color = .white) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .frame(height: 20)
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity, minHeight: 48)
        .contentShape(Rectangle())
    }

    // MARK: Actions

    private func openEditor(for shot: Shot) {
        guard editingShot == nil, !editPending else { return }
        let turnFirst = ScreenOrientation.isSideways
        ScreenOrientation.screen = .editor
        guard turnFirst else {
            editingShot = shot
            return
        }
        editPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + ScreenOrientation.turnUpright) {
            editPending = false
            guard ScreenOrientation.screen == .editor else { return }
            editingShot = shot
        }
    }

    private func exportBatch(to album: PhotoLibrary.AlbumTarget? = nil, format: ShotExportFormat? = nil) {
        let items = draft.exportItems(shotsByID: shotsByID, only: targetSubset)
        guard !items.isEmpty else { return }
        var options = ShotExporter.Options(camera.settings)
        if let format { options.format = format }
        working = true
        Task {
            do {
                let n = try await ShotExporter.exportToPhotos(items, store: store, options: options,
                                                              album: album, markExported: false) { done, total in
                    progress = BatchProgress(verb: "Exporting", done: done, total: total)
                }
                Haptics.success()
                let dest = album.map { "“\($0.title)”" } ?? "Photos"
                flash(n == 1 ? "Saved to \(dest)" : "\(n) saved to \(dest)")
                selecting = false
                selectedIDs = []
            } catch {
                flash("Couldn't save: \(error.localizedDescription)")
            }
            working = false
            progress = nil
        }
    }

    private func shareBatch() {
        let items = draft.exportItems(shotsByID: shotsByID, only: targetSubset)
        guard !items.isEmpty else { return }
        working = true
        Task {
            let urls = await ShotExporter.shareFiles(items, store: store, options: .init(camera.settings)) { done, total in
                progress = BatchProgress(verb: "Preparing", done: done, total: total)
            }
            working = false
            progress = nil
            if !urls.isEmpty { share = ShareItem(urls: urls) }
        }
    }

    private func saveAsVersions() {
        let subset = targetSubset
        var saved = 0
        for entry in draft.entries {
            if let subset, !subset.contains(entry.shotID) { continue }
            if store.addVersion(for: entry.shotID, recipe: entry.recipe, name: draft.source.exportLabel) != nil {
                saved += 1
            }
        }
        Haptics.success()
        flash(saved == 1 ? "Saved 1 version (Main unchanged)" : "Saved \(saved) versions (Main unchanged)")
    }

    private func applyToMain() {
        let subset = targetSubset
        var applied = 0
        for entry in draft.entries {
            if let subset, !subset.contains(entry.shotID) { continue }
            if store.setRecipe(entry.recipe, for: entry.shotID) { applied += 1 }
        }
        Haptics.success()
        flash(applied == 1 ? "Applied to Main" : "Applied to \(applied) photos")
    }

    private func flash(_ text: String) {
        let id = UUID()
        withAnimation { notice = (id, text) }
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            if notice?.id == id { withAnimation { notice = nil } }
        }
    }
}

/// Session-scoped memory-bounded cache for rendered batch draft previews (discarded on close).
@MainActor
private final class BatchPreviewCache {
    private let cache = NSCache<NSString, UIImage>()

    init() {
        cache.countLimit = 64
        cache.totalCostLimit = 90 * 1024 * 1024
    }

    func image(for shot: Shot, entry: BatchGradeDraft.Entry, store: ShotStore, maxSide: CGFloat) async -> UIImage? {
        let key = "\(shot.id.uuidString)-r\(entry.revision)-\(Int(maxSide))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let dir = store.dir(shot.id)
        var recipe = entry.recipe
        recipe.freezeFilmTuning()
        recipe = recipe.withFilmDevelopExposure(for: shot)
        recipe = FilmMigration.migrate(recipe, developsFromRAW: shot.isRAW && recipe.useRAW).recipe
        let rendered = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            let r = (recipe.rawInitialized || !shot.isRAW) ? recipe : ShotRenderer.prepare(recipe, shot: shot, in: dir)
            guard let ci = ShotRenderer.render(shot, in: dir, recipe: r, maxSide: maxSide),
                  let cg = EditPipeline.context.createCGImage(ci, from: ci.extent, format: .RGBA8,
                                                              colorSpace: EditPipeline.displayColorSpace)
            else { return nil }
            return UIImage(cgImage: cg)
        }.value
        if let rendered {
            let cost = Int(rendered.size.width * rendered.size.height * rendered.scale * rendered.scale * 4)
            cache.setObject(rendered, forKey: key, cost: cost)
        }
        return rendered
    }
}

private struct BatchDraftTile: View {
    let shot: Shot
    let entry: BatchGradeDraft.Entry
    let store: ShotStore
    let cache: BatchPreviewCache
    let selecting: Bool
    let isSelected: Bool
    let onTap: () -> Void
    let onEdit: () -> Void

    @State private var image: UIImage?
    @State private var loadedKey: String?

    private var renderKey: String { "\(entry.shotID.uuidString)-\(entry.revision)" }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Color(white: 0.11)
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    ProgressView().tint(.white)
                }
            }
            .aspectRatio(1, contentMode: .fill)
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)

            if entry.tweaked && !selecting {
                Text("Tweaked")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.tan, in: Capsule())
                    .padding(6)
                    .allowsHitTesting(false)
            }

            if !selecting {
                Button(action: onEdit) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(.ultraThinMaterial, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            } else {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(isSelected ? Color.black : Color.white,
                                     isSelected ? Color.tan : Color.black.opacity(0.45))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(isSelected ? Color.tan : Color.clear, lineWidth: 2)
        )
        .task(id: renderKey) {
            if loadedKey == renderKey, image != nil { return }
            image = await cache.image(for: shot, entry: entry, store: store, maxSide: 720)
            loadedKey = renderKey
        }
    }
}

private struct BatchDraftFullPage: View {
    let shot: Shot
    let entry: BatchGradeDraft.Entry
    let store: ShotStore
    let cache: BatchPreviewCache
    let showMain: Bool

    @State private var draftImage: UIImage?
    @State private var mainImage: UIImage?
    @State private var loadedKey: String?

    private var renderKey: String { "\(entry.shotID.uuidString)-\(entry.revision)" }

    var body: some View {
        ZStack {
            if showMain, let mainImage {
                Image(uiImage: mainImage).resizable().scaledToFit()
            } else if let draftImage {
                Image(uiImage: draftImage).resizable().scaledToFit()
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: renderKey) {
            if loadedKey != renderKey || draftImage == nil {
                draftImage = await cache.image(for: shot, entry: entry, store: store, maxSide: 1600)
                loadedKey = renderKey
            }
            if mainImage == nil {
                if let cached = store.cachedImage(shot, .preview) {
                    mainImage = cached
                } else {
                    mainImage = await store.image(shot, .preview)
                }
            }
        }
    }
}
