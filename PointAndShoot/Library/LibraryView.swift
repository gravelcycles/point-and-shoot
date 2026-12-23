import QuartzCore
import SwiftUI

/// Imperative bridge between `PhotoViewer` and the hidden `RollGrid` behind it.
/// Kept as a plain reference (NOT `@Observable`) so swiping through photos never triggers
/// `RollGrid.body` re-evaluations, hidden layout passes, or `@State` invalidations on the viewer.
@MainActor
final class RollGridBridge {
    let cellFrames = GridCellFrames()
    var focus: UUID?
    var lastScrolledFocus: UUID?
    var onSelect: (Shot) -> Void = { _ in }
    var onCamera: () -> Void = {}
    var scrollHandler: ((UUID?) -> Void)?
    private var pendingScroll: Task<Void, Never>?

    func frame(for id: UUID) -> CGRect? { cellFrames.frame(for: id) }

    /// Debounces hidden-grid scrolling while swiping rapidly in `PhotoViewer`, so swiping
    /// across 20 photos in a row does zero hidden `LazyVGrid` layout work until you pause.
    func scheduleFocusScroll(to id: UUID?, delayMs: Int = 280) {
        focus = id
        pendingScroll?.cancel()
        guard id != lastScrolledFocus else { return }
        pendingScroll = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self else { return }
            self.performScroll(to: id)
        }
    }

    /// Immediately positions the grid on `id` (used when opening the grid or starting a pull-down).
    func flushFocusScroll(to id: UUID?) {
        focus = id
        pendingScroll?.cancel()
        pendingScroll = nil
        if let id, id == lastScrolledFocus, cellFrames.frame(for: id) != nil { return }
        performScroll(to: id)
    }

    func performScroll(to id: UUID?) {
        scrollHandler?(id)
        lastScrolledFocus = id
    }

    func cancelPendingScroll() {
        pendingScroll?.cancel()
        pendingScroll = nil
    }
}

/// The whole library, by day, as its own screen (the viewer swaps it in). Tap a photo to
/// open it, the camera button to go straight back to shooting, or Select to pick several
/// and export, share, keep, apply a look or paste a grade onto, or trash them together.
/// Like Photos, holding a photo selects it (and starts Select mode), in Select mode a tap
/// toggles a photo, and holding then dragging, or sweeping sideways in Select mode,
/// selects a run of photos (`GridSelectGestures`).
/// The Trash (shots deleted, or past their 30 days) is one tap away.
/// Like Photos: oldest at the top, newest at the bottom right, opened at the bottom, or on
/// the photo the viewer was showing (`bridge.focus`).
/// The viewer keeps it built behind the photo (`visible` false: invisible, untouchable, no
/// toolbar), so it appears at once, already scrolled, and the closing photo can fly into
/// its cell (`bridge.frame(for:)`, `hiding`).
struct RollGrid: View, Equatable {
    let store: ShotStore
    let camera: CameraController
    let bridge: RollGridBridge
    var visible = true
    /// A cell left empty while the viewer's photo flies into it.
    var hiding: UUID? = nil

    static func == (lhs: RollGrid, rhs: RollGrid) -> Bool {
        lhs.store === rhs.store
            && lhs.camera === rhs.camera
            && lhs.bridge === rhs.bridge
            && lhs.visible == rhs.visible
            && lhs.hiding == rhs.hiding
    }

    @State private var selecting = false
    @State private var messageID = UUID()
    @State private var selected: Set<UUID> = []
    @State private var share: ShareItem?
    @State private var working = false
    /// "Exporting 3 of 12" while a batch runs.
    @State private var progress: BatchProgress?
    @State private var message: String?
    @State private var showTrash = false
    @State private var confirmArchive = false
    @State private var confirmTrash = false
    @State private var showLookPicker = false
    /// Save to Photos: a Photos album picked for an export.
    @State private var showAlbumPicker = false
    /// Album: adding the selection to an album in the app.
    @State private var showAddToAlbum = false
    @State private var showAlbums = false
    /// The album opened from Add to Album (or the Albums list).
    @State private var openAlbum: AlbumLaunch?

    struct AlbumLaunch: Identifiable {
        let id: UUID
    }
    /// The long press or sweep selecting a run of photos right now.
    @State private var sweep: GridSweep?
    /// When the last long press ended: its finger lifting is not a tap.
    @State private var pressEnded = Date.distantPast

    /// Four across held upright on every iPhone, about eight sideways (like Photos).
    static let columns = [GridItem(.adaptive(minimum: 88), spacing: 2)]

    private var selectedShots: [Shot] { store.shots.filter { selected.contains($0.id) } }

    var body: some View {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let yesterday = cal.date(byAdding: .day, value: -1, to: today) ?? today
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Self.columns, spacing: 2, pinnedViews: [.sectionHeaders]) {
                        ForEach(store.dayGroups) { group in
                            Section {
                                ForEach(group.shots) { shot in
                                    let isSelected = selected.contains(shot.id)
                                    GridCell(
                                        shot: shot,
                                        store: store,
                                        selecting: selecting,
                                        isSelected: isSelected,
                                        isDeveloping: store.developing.contains(shot.id),
                                        isHidden: shot.id == hiding,
                                        versionCount: store.versionCounts[shot.id] ?? 0,
                                        onTap: { tap(shot) },
                                        onAccessibilitySelect: {
                                            if selecting { tap(shot) } else { startSelecting(with: shot.id) }
                                        }
                                    )
                                    .equatable()
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                                        bridge.cellFrames.set(frame, for: shot.id)
                                    }
                                    .onDisappear { bridge.cellFrames.remove(shot.id) }
                                    .id(shot.id)
                                }
                            } header: {
                                Text(Self.dayTitle(group.day, today: today, yesterday: yesterday))
                                    .font(.system(size: 15, weight: .semibold))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(.bar)
                            }
                        }
                    }
                    .background {
                        GridSelectGestures(enabled: visible, selecting: selecting,
                                           onPress: { phase, point in pressSelect(phase, at: point) },
                                           onSweep: { phase, point in sweepSelect(phase, at: point) })
                    }
                }
                // Scrolled explicitly, not with defaultScrollAnchor(.bottom): on a lazy grid
                // with pinned headers that left the grid black until the first scroll.
                .onAppear {
                    bridge.scrollHandler = { target in scroll(proxy, to: target) }
                    DispatchQueue.main.async { bridge.performScroll(to: bridge.focus) }
                }
                .onChange(of: visible) { _, shown in
                    bridge.scrollHandler = { target in scroll(proxy, to: target) }
                    if shown { bridge.flushFocusScroll(to: bridge.focus) }
                }
            }
            .overlay {
                if store.isLoaded && store.shots.isEmpty {
                    ContentUnavailableView("No photos", systemImage: "photo.on.rectangle",
                                           description: Text(store.trash.isEmpty ? "Shots you take appear here." : "Deleted shots are in the Trash."))
                }
            }
            .overlay(alignment: .topLeading) { RollCountProbe(store: store) }
            .overlay(alignment: .topTrailing) { selectionProbe }
            .overlay(alignment: .bottom) {
                if let progress {
                    ProgressPill(progress: progress).padding(.bottom, selecting ? 70 : 20)
                        .transition(.opacity)
                } else if let message {
                    Toast(text: message).padding(.bottom, selecting ? 70 : 20)
                        .transition(.opacity)
                }
            }
            .navigationTitle(selecting ? (selected.isEmpty ? "Select Items" : "\(selected.count) Selected") : "Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .toolbar(visible ? .visible : .hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom) { if selecting { selectionBar } }
            .onChange(of: store.membershipVersion) { _, _ in
                // Trashed elsewhere (or by the 30-day sweep): drop it from the selection.
                if !selected.isEmpty { selected.formIntersection(store.orderedIDs) }
            }
            .onChange(of: selecting) { _, on in if !on { sweep = nil } }
            // One presentation per anchor view.
            .background {
                Color.clear.sheet(item: $share) { item in
                    ActivityView(items: item.urls).presentationDetents([.medium, .large]).ignoresSafeArea()
                }
                Color.clear.sheet(isPresented: $showTrash) { TrashView(store: store) }
                Color.clear.sheet(isPresented: $showLookPicker) {
                    LookPickerSheet(count: selected.count) { look in
                        showLookPicker = false
                        applyLook(look)
                    }
                    .presentationDetents([.medium, .large])
                }
                Color.clear.sheet(isPresented: $showAlbumPicker) {
                    AlbumPickerSheet(count: selected.count, defaultFormat: camera.settings.exportFormat) { target, format in
                        export(to: target, format: format)
                    }
                    .presentationDetents([.medium, .large])
                }
                Color.clear.sheet(isPresented: $showAddToAlbum) {
                    AddToAlbumSheet(store: store, count: selected.count) { albumID in
                        addSelected(to: albumID)
                    }
                    .presentationDetents([.medium, .large])
                }
                Color.clear.fullScreenCover(isPresented: $showAlbums) {
                    AlbumsView(store: store, camera: camera)
                }
                Color.clear.fullScreenCover(item: $openAlbum) { launch in
                    NavigationStack {
                        AlbumView(albumID: launch.id, store: store, camera: camera, closesWithDone: true)
                    }
                }
            }
            .confirmationDialog(selected.count == 1 ? "Archive 1 RAW Photo" : "Archive \(selected.count) RAW Photos",
                                isPresented: $confirmArchive, titleVisibility: .visible) {
                Button("Save to Photo Library") { archiveToPhotos() }
                Button("Save or Share Zip…") { archiveZip() }
            } message: {
                Text("Saves the original RAW files. A zip also includes each photo's grade, and Import Archive in Preferences brings it back.")
            }
        }
        .preferredColorScheme(.dark)
    }

    /// Shows the photo the viewer was on (centred), or the newest at the bottom, at once.
    private func scroll(_ proxy: ScrollViewProxy, to focus: UUID?) {
        let newest = store.shots.first?.id
        guard let target = focus ?? newest else { return }
        let start = CACurrentMediaTime()
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { proxy.scrollTo(target, anchor: target == newest ? .bottom : .center) }
        let ms = (CACurrentMediaTime() - start) * 1000
        if ms >= 20 {
            Diag.log(.perf, String(format: "grid scrollTo (%d shots, visible=%d): %.1f ms", store.shots.count, visible ? 1 : 0, ms))
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if selecting {
                Button("Cancel") { withAnimation(.snappy(duration: 0.2)) { selecting = false }; selected = [] }
                    .disabled(working)
                    .accessibilityIdentifier("grid.cancel")
            } else {
                HStack(spacing: 14) {
                    Button { showTrash = true } label: {
                        Label("Trash", systemImage: "trash")
                    }
                    .accessibilityIdentifier("grid.trash")
                    Button { showAlbums = true } label: {
                        Label("Albums", systemImage: "rectangle.stack")
                    }
                    .accessibilityIdentifier("grid.albums")
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            if selecting {
                Button(selected.count == store.shots.count ? "Deselect All" : "Select All") {
                    selected = selected.count == store.shots.count ? [] : Set(store.shots.map(\.id))
                }
                .disabled(working)
            } else {
                HStack {
                    Button("Select") { withAnimation(.snappy(duration: 0.2)) { selecting = true } }
                        .disabled(store.shots.isEmpty)
                        .accessibilityIdentifier("grid.select")
                    Button(action: { bridge.onCamera() }) {
                        Image(systemName: "camera")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                            .contentShape(Circle())
                    }
                    .accessibilityIdentifier("grid.camera")
                    .accessibilityLabel("Camera")
                }
            }
        }
    }

    private var selectionBar: some View {
        let disabled = selected.isEmpty || working
        return HStack(spacing: 0) {
            // Into an album in the app, where tries put a grade on all of them as a second edit.
            Button {
                Haptics.selectionChanged()
                showAddToAlbum = true
            } label: {
                dockLabel("Album", icon: "rectangle.stack.badge.plus", tint: .tan)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("grid.addToAlbum")

            Button { export() } label: {
                dockLabel("Export", icon: "square.and.arrow.down")
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button { export() } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
                Button { export(format: .jpeg) } label: { Label("Save as JPEG", systemImage: "doc.richtext") }
                Button { showAlbumPicker = true } label: { Label("Save to Photos Album…", systemImage: "photo.on.rectangle.angled") }
                    .accessibilityIdentifier("grid.exportAlbum")
            }
            .accessibilityIdentifier("grid.export")

            Button { shareSelected() } label: {
                dockLabel("Share", icon: "square.and.arrow.up")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("grid.share")

            Menu {
                Button { export(format: .jpeg) } label: { Label("Export as JPEG", systemImage: "doc.richtext") }
                    .accessibilityIdentifier("grid.exportJPEG")
                Divider()
                Button { store.setFavorite(true, for: Array(selected)) } label: { Label("Favorite", systemImage: "heart") }
                    .accessibilityIdentifier("grid.favorite")
                Button { store.setFavorite(false, for: Array(selected)) } label: { Label("Unfavorite", systemImage: "heart.slash") }
                Button { store.setKeep(true, for: Array(selected)) } label: { Label("Keep", systemImage: "bookmark") }
                Button { store.setKeep(false, for: Array(selected)) } label: { Label("Don't Keep", systemImage: "bookmark.slash") }
                Divider()
                // A look onto every selected photo (a sheet: 20 looks don't fit a submenu).
                Button { showLookPicker = true } label: { Label("Apply Look…", systemImage: "camera.filters") }
                    .accessibilityIdentifier("grid.applyLook")
                Button {
                    if let first = selectedShots.first { EditClipboard.recipe = store.recipe(for: first.id) }
                } label: { Label("Copy Grade", systemImage: "doc.on.doc") }
                .disabled(selected.count != 1)
                Button {
                    guard let copied = EditClipboard.recipe else { return }
                    for shot in selectedShots {
                        store.setRecipe(copied.look(appliedTo: store.recipe(for: shot.id)), for: shot.id)
                    }
                    flash("Grade pasted onto \(selected.count)")
                } label: { Label("Paste Grade", systemImage: "doc.on.clipboard") }
                .disabled(EditClipboard.recipe == nil)
                Divider()
                Button { confirmArchive = true } label: { Label("Archive RAW…", systemImage: "archivebox") }
                    .accessibilityIdentifier("grid.archive")
            } label: {
                dockLabel("More", icon: "ellipsis.circle")
            }
            .accessibilityIdentifier("grid.more")

            Button(role: .destructive) { confirmTrash = true } label: {
                dockLabel("Delete", icon: "trash", tint: .red)
            }
            .buttonStyle(.plain)
            // Its own anchor (one presentation per view).
            .confirmationDialog(selected.count == 1 ? "Delete this photo?" : "Delete \(selected.count) photos?",
                                isPresented: $confirmTrash, titleVisibility: .visible) {
                Button("Move to Trash", role: .destructive) { trashSelected() }
            } message: {
                Text(selected.count == 1 ? "It moves to the Trash, where you can put it back for 30 days."
                     : "They move to the Trash, where you can put them back for 30 days.")
            }
            .accessibilityIdentifier("grid.delete")
        }
        .opacity(disabled ? 0.35 : 1)
        .disabled(disabled)
        .padding(.horizontal, 6).padding(.vertical, 6)
        .background(.bar)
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

    /// Adds the selection to an album and opens it, ready for a try.
    private func addSelected(to albumID: UUID) {
        let ids = selectedShots.map(\.id)
        guard !ids.isEmpty else { return }
        store.addToAlbum(albumID, ids: ids)
        showAddToAlbum = false
        withAnimation(.snappy(duration: 0.2)) { selecting = false }
        selected = []
        Haptics.success()
        // After the sheet has gone (one presentation at a time).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { openAlbum = AlbumLaunch(id: albumID) }
    }

    private func applyLook(_ look: Look) {
        let shots = selectedShots
        var applied = 0
        for shot in shots where store.setRecipe(store.recipe(for: shot.id).withLook(look), for: shot.id) { applied += 1 }
        Diag.log(.editor, "look \(look.id) applied to \(applied) of \(shots.count) photos")
        flash(applied == 1 ? "\(look.name) applied" : "\(look.name) applied to \(applied)")
    }

    private func tap(_ shot: Shot) {
        // A long press's finger lifting, or the end of a sweep, is not a tap.
        guard sweep == nil, Date().timeIntervalSince(pressEnded) > 0.3 else { return }
        if selecting {
            if selected.contains(shot.id) { selected.remove(shot.id) } else { selected.insert(shot.id) }
            Haptics.selectionChanged()
        } else {
            bridge.lastScrolledFocus = shot.id
            bridge.onSelect(shot)
        }
    }

    /// Select mode with just this photo selected (a long press outside Select mode, or
    /// VoiceOver's Select action).
    private func startSelecting(with id: UUID) {
        selected = [id]
        withAnimation(.snappy(duration: 0.2)) { selecting = true }
        Haptics.impact(.medium)
    }

    /// Holding a photo selects it, entering Select mode if needed; dragging before lifting
    /// selects the run between. In Select mode, holding a selected photo deselects instead.
    private func pressSelect(_ phase: GridSelectGestures.Phase, at point: CGPoint) {
        switch phase {
        case .began:
            guard visible, let id = bridge.cellFrames.shot(at: point), let i = store.orderedIndex(id) else { return }
            if selecting {
                beginSweep(at: i, id: id)
                Haptics.impact(.medium)
            } else {
                startSelecting(with: id)
                sweep = GridSweep(anchor: i, adds: true, base: [])
            }
        case .changed:
            extendSweep(to: point)
        case .ended:
            sweep = nil
            pressEnded = Date()
        }
    }

    /// A sideways sweep in Select mode selects (or, starting on a selected photo, deselects)
    /// every photo it crosses.
    private func sweepSelect(_ phase: GridSelectGestures.Phase, at point: CGPoint) {
        switch phase {
        case .began:
            guard visible, selecting, let id = bridge.cellFrames.shot(at: point), let i = store.orderedIndex(id) else { return }
            beginSweep(at: i, id: id)
            Haptics.selectionChanged()
        case .changed:
            extendSweep(to: point)
        case .ended:
            sweep = nil
        }
    }

    private func beginSweep(at index: Int, id: UUID) {
        let run = GridSweep(anchor: index, adds: !selected.contains(id), base: selected)
        sweep = run
        selected = run.selection(in: store.orderedIDs)
    }

    private func extendSweep(to point: CGPoint) {
        // Between cells (or off the grid) the run stays as it was.
        guard var run = sweep, let id = bridge.cellFrames.shot(at: point), let i = store.orderedIndex(id),
              i != run.current else { return }
        run.current = i
        sweep = run
        let next = run.selection(in: store.orderedIDs)
        if next != selected {
            selected = next
            Haptics.selectionChanged()
        }
    }

    /// UI tests: how many photos are selected (`grid.selection`).
    @ViewBuilder private var selectionProbe: some View {
        if TestHooks.isUITest {
            Text("\(selected.count)")
                .font(.system(size: 6))
                .foregroundStyle(.white.opacity(0.02))
                .frame(width: 20, height: 8)
                .allowsHitTesting(false)
                .accessibilityIdentifier("grid.selection")
                .accessibilityLabel("\(selected.count)")
        }
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEEEMMMdYYYY")
        return f
    }()

    private static func dayTitle(_ day: Date, today: Date, yesterday: Date) -> String {
        if day == today { return "Today" }
        if day == yesterday { return "Yesterday" }
        return dayFormatter.string(from: day)
    }

    private func flash(_ text: String) {
        let id = UUID()
        messageID = id
        withAnimation { message = text }
        Task {
            try? await Task.sleep(for: .seconds(TestHooks.isUITest ? 6 : 2))
            if messageID == id { withAnimation { message = nil } }
        }
    }

    private func trashSelected() {
        let ids = Array(selected)
        selected = []
        selecting = false
        Haptics.impact(.light)
        store.moveToTrashAsync(ids) {
            flash(ids.count == 1 ? "Deleted" : "\(ids.count) deleted")
        }
    }

    private func export(to album: PhotoLibrary.AlbumTarget? = nil, format: ShotExportFormat? = nil) {
        guard !working else { return }
        let shots = selectedShots
        guard !shots.isEmpty else { return }
        var options = ShotExporter.Options(camera.settings)
        if let format { options.format = format }
        working = true
        Task {
            do {
                let n = try await ShotExporter.exportToPhotos(shots, store: store, options: options,
                                                              album: album, progress: track("Exporting"))
                Haptics.success()
                let dest = album.map { "“\($0.title)”" } ?? "Photos"
                flash(n == 1 ? "Saved to \(dest)" : "\(n) saved to \(dest)")
                selecting = false
                selected = []
            } catch {
                flash("Couldn't save to Photos: \(error.localizedDescription)")
            }
            working = false
            progress = nil
        }
    }

    /// A progress callback for a batch: shows "<verb> x of N" until `working` ends.
    private func track(_ verb: String) -> (Int, Int) -> Void {
        { done, total in progress = BatchProgress(verb: verb, done: done, total: total) }
    }

    private func archiveToPhotos() {
        guard !working else { return }
        let shots = selectedShots
        guard !shots.isEmpty else { return }
        working = true
        Task {
            do {
                let n = try await ShotArchive.archiveToPhotos(shots, store: store, progress: track("Archiving"))
                flash(n == 1 ? "1 RAW photo added to Photos" : "\(n) RAW photos added to Photos")
            } catch {
                flash("Couldn't archive: \(error.localizedDescription)")
            }
            working = false
            progress = nil
        }
    }

    private func archiveZip() {
        guard !working else { return }
        let shots = selectedShots
        guard !shots.isEmpty else { return }
        working = true
        Task {
            do {
                let url = try await ShotArchive.makeZip(shots, store: store, progress: track("Zipping"))
                share = ShareItem(url: url)
            } catch {
                flash("Couldn't make the zip: \(error.localizedDescription)")
            }
            working = false
            progress = nil
        }
    }

    private func shareSelected() {
        guard !working else { return }
        let shots = selectedShots
        guard !shots.isEmpty else { return }
        working = true
        Task {
            let urls = await ShotExporter.shareFiles(shots, store: store, options: .init(camera.settings),
                                                     progress: track("Preparing"))
            working = false
            progress = nil
            if !urls.isEmpty {
                share = ShareItem(urls: urls)
            } else {
                flash("Couldn't prepare photos to share")
            }
        }
    }
}

/// One cell in `RollGrid`, isolated with `Equatable` so toggling selection on a single photo
/// or sweeping across cells only re-renders the cells whose visual state actually changed.
private struct GridCell: View, Equatable {
    let shot: Shot
    let store: ShotStore
    let selecting: Bool
    let isSelected: Bool
    let isDeveloping: Bool
    let isHidden: Bool
    let versionCount: Int
    let onTap: () -> Void
    let onAccessibilitySelect: () -> Void

    static func == (lhs: GridCell, rhs: GridCell) -> Bool {
        lhs.shot.id == rhs.shot.id
            && lhs.shot.revision == rhs.shot.revision
            && lhs.shot.keep == rhs.shot.keep
            && lhs.shot.favorite == rhs.shot.favorite
            && lhs.selecting == rhs.selecting
            && lhs.isSelected == rhs.isSelected
            && lhs.isDeveloping == rhs.isDeveloping
            && lhs.isHidden == rhs.isHidden
            && lhs.versionCount == rhs.versionCount
    }

    var body: some View {
        ShotThumbnail(shot: shot, store: store)
            .aspectRatio(1, contentMode: .fill)
            .clipped()
            .overlay(alignment: .topLeading) {
                if versionCount > 0 && !selecting {
                    Image(systemName: "square.on.square.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.white)
                        .padding(4)
                        .shadow(radius: 2)
                }
            }
            .overlay(alignment: .topTrailing) {
                // A favorite is always kept, so the heart stands for both.
                if (shot.favorite || shot.keep) && !selecting {
                    Image(systemName: shot.favorite ? "heart.fill" : "bookmark.fill")
                        .font(.system(size: 10)).foregroundStyle(Color.tan)
                        .padding(4).shadow(radius: 2)
                }
            }
            .overlay {
                if isDeveloping {
                    ProgressView().tint(.white).controlSize(.small)
                        .allowsHitTesting(false)
                }
                if selecting {
                    ZStack(alignment: .bottomTrailing) {
                        Color.black.opacity(isSelected ? 0.3 : 0)
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 22, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(isSelected ? Color.black : Color.white,
                                             isSelected ? Color.tan : Color.black.opacity(0.3))
                            .padding(5)
                    }
                    .allowsHitTesting(false)
                }
            }
            .opacity(isHidden ? 0 : 1)
            // Only the square is the photo's: the thumbnail is scaled to fill and spills
            // past it (clipped when drawn, not when hit-tested), so without this a tap near
            // a cell's edge could land on its neighbour.
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .accessibilityElement()
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("grid.cell")
            .accessibilityAction(named: selecting && isSelected ? "Deselect" : "Select", onAccessibilitySelect)
    }
}

/// Shots deleted, or past their 30 days without Keep. Each stays 30 days, then it's gone.
/// Apply Look: every look by set, with its description. Picking one applies it to the
/// selected photos as the editor's Looks tool would (tone and colour reset to the look;
/// crop and RAW develop kept).
struct LookPickerSheet: View {
    let title: String
    let onPick: (Look) -> Void
    @Environment(\.dismiss) private var dismiss

    init(count: Int, onPick: @escaping (Look) -> Void) {
        self.title = count == 1 ? "Apply Look" : "Apply Look to \(count)"
        self.onPick = onPick
    }

    init(title: String, onPick: @escaping (Look) -> Void) {
        self.title = title
        self.onPick = onPick
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(LookSet.allCases) { set in
                    Section(set.name) {
                        ForEach(Look.all.filter { $0.set == set }) { look in
                            Button { onPick(look) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(look.name).foregroundStyle(.primary)
                                    Text(look.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            .accessibilityIdentifier("grid.look.\(look.id)")
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct TrashView: View {
    let store: ShotStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmEmpty = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text("Photos here are deleted for good 30 days after they were moved to the Trash. Tap one to put it back.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                LazyVGrid(columns: RollGrid.columns, spacing: 2) {
                    ForEach(store.trash) { shot in
                        ShotThumbnail(shot: shot, store: store)
                            .aspectRatio(1, contentMode: .fill)
                            .clipped()
                            .overlay(alignment: .bottomLeading) {
                                if let t = shot.trashedAt {
                                    let left = max(0, ShotRetention.trashDays - Int(Date().timeIntervalSince(t) / 86_400))
                                    Text("\(left)d").font(.system(size: 10, weight: .bold)).padding(4)
                                        .shadow(radius: 2)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                store.restoreAsync([shot.id])
                                Haptics.success()
                            }
                            .accessibilityElement()
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("trash.cell")
                    }
                }
            }
            .overlay {
                if store.trash.isEmpty {
                    ContentUnavailableView("Trash is empty", systemImage: "trash")
                }
            }
            .navigationTitle("Trash")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Empty", role: .destructive) { confirmEmpty = true }
                        .disabled(store.trash.isEmpty)
                        .accessibilityIdentifier("trash.empty")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
            .confirmationDialog("Delete \(store.trash.count) photos for good?", isPresented: $confirmEmpty,
                                titleVisibility: .visible) {
                Button("Delete for Good", role: .destructive) { store.emptyTrashAsync() }
            } message: {
                Text("Their RAW files are removed from the app. Photos you exported stay in Photos.")
            }
        }
        .preferredColorScheme(.dark)
    }
}
