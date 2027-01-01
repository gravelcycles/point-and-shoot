import SwiftUI

// Albums inside the app (`Album`), each with named tries: a grade put onto all its photos as
// a second edit, kept next to their Main edits. Favorites (the heart) is the first album.

// MARK: - Shared pieces

/// One photo as one of an album's edits in the grid (square thumbnail).
struct AlbumEditImage: View {
    let shot: Shot
    let attempt: AlbumTry?
    let store: ShotStore
    /// Bumped by the album when an edit changes, so the image redraws.
    let tick: Int

    @State private var image: UIImage?
    @State private var loadedKey: String?

    private var key: String {
        "\(shot.id.uuidString)-\(shot.revision)-\(attempt?.id.uuidString ?? "main")-\(tick)"
    }

    private var cachedNow: UIImage? {
        guard let attempt else {
            return store.cachedImage(shot, .thumb)
        }
        guard let version = store.existingTryVersion(attempt.id, for: shot.id) else { return nil }
        return store.cachedVersionPreview(shotID: shot.id, versionID: version.id,
                                          revision: version.revision, maxSide: 360)
    }

    var body: some View {
        let shown = loadedKey == key ? image : cachedNow
        // The photo is an overlay, so only the background sizes the view: in a ZStack a
        // filled photo set the size and spilled over its neighbours in the album grid.
        Color(white: 0.11)
            .overlay {
                if let shown {
                    Image(uiImage: shown)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ProgressView().tint(.white)
                }
            }
        .task(id: key) {
            if let hit = cachedNow {
                image = hit
                loadedKey = key
                return
            }
            let currentKey = key
            let loaded = await load()
            guard !Task.isCancelled, currentKey == key else { return }
            image = loaded
            loadedKey = currentKey
        }
        .onDisappear {
            image = nil
            loadedKey = nil
        }
    }

    private func load() async -> UIImage? {
        guard let attempt else {
            if let cached = store.cachedImage(shot, .thumb) { return cached }
            return await store.image(shot, .thumb)
        }
        guard let version = store.tryVersion(attempt, for: shot.id) else { return nil }
        if let cached = store.cachedVersionPreview(shotID: shot.id, versionID: version.id,
                                                   revision: version.revision, maxSide: 360) {
            return cached
        }
        return await store.versionPreview(shot: shot, version: version, maxSide: 360)
    }
}

/// Full-screen / Compare page for an album photo (Main or a try), reusing the main viewer's
/// `ZoomableImageView` (pinch, pan, double-tap fit ↔ 2.5×) and `ShotRenderer.renderZoomDetail`
/// (4096 px sharp RAW zoom render). Holding "Main" swaps the image in place without resetting zoom.
private struct ZoomableAlbumPage: View {
    let shot: Shot
    let attempt: AlbumTry?
    let store: ShotStore
    let tick: Int
    var isCurrent = true
    var accessibilityID = "album.photo"
    var syncGroup: ZoomSyncGroup? = nil
    var onTap: () -> Void = {}
    var onZoom: (CGFloat) -> Void = { _ in }
    var onTouches: (Bool) -> Void = { _ in }

    @State private var image: UIImage?
    @State private var loadedKey: String?
    @State private var detail: UIImage?
    @State private var detailKey: String?
    @State private var detailTask: Task<Void, Never>?
    @State private var currentZoomScale: CGFloat = 1

    private var activeVersion: EditVersion? {
        guard let attempt else { return nil }
        return store.existingTryVersion(attempt.id, for: shot.id)
    }

    private var editKey: String {
        if let attempt {
            // A newly materialized try version starts at revision 0, so defaulting to 0 avoids
            // cancelling the first `.task(id: editKey)` when `tryVersion` lazily creates it.
            let rev = activeVersion?.revision ?? 0
            return "\(shot.id.uuidString)-\(shot.revision)-try-\(attempt.id.uuidString)-r\(rev)-\(tick)"
        }
        return "\(shot.id.uuidString)-\(shot.revision)-main-\(tick)"
    }

    private var cachedNow: UIImage? {
        guard let attempt else {
            return store.cachedImage(shot, .preview)
        }
        guard let version = activeVersion else { return nil }
        return store.cachedVersionPreview(shotID: shot.id, versionID: version.id,
                                          revision: version.revision, maxSide: 1280)
    }

    var body: some View {
        // Keep the previous frame briefly while toggling Main/Try so ZoomingScrollView swaps
        // in place without dropping zoom/pan or flashing a spinner.
        let base = (loadedKey == editKey ? image : nil) ?? cachedNow ?? image
        let display = (detailKey == editKey ? detail : nil) ?? base

        ZStack {
            Color.black
            if let display {
                ZoomableImageView(
                    image: display,
                    pixelSize: CGSize(width: shot.pixelWidth ?? 4032, height: shot.pixelHeight ?? 3024),
                    isCurrent: isCurrent,
                    accessibilityID: accessibilityID,
                    onTap: onTap,
                    onZoom: { scale in
                        currentZoomScale = scale
                        onZoom(scale)
                        if scale > 1.3 { loadDetail() }
                    },
                    onTouches: onTouches,
                    syncGroup: syncGroup)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTap)
            }
        }
        .task(id: editKey) {
            let currentKey = editKey
            if detailKey != currentKey { dropDetail() }
            if let hit = cachedNow {
                image = hit
                loadedKey = currentKey
                if currentZoomScale > 1.3 && isCurrent { loadDetail() }
                return
            }
            let loaded = await load()
            guard !Task.isCancelled, editKey == currentKey else { return }
            image = loaded
            loadedKey = currentKey
            if currentZoomScale > 1.3 && isCurrent { loadDetail() }
        }
        .onChange(of: isCurrent) { _, current in
            if !current {
                currentZoomScale = 1
                dropDetail()
            }
        }
        .onDisappear {
            currentZoomScale = 1
            dropDetail()
        }
    }

    private func load() async -> UIImage? {
        guard let attempt else {
            if let cached = store.cachedImage(shot, .preview) { return cached }
            return await store.image(shot, .preview)
        }
        guard let version = store.tryVersion(attempt, for: shot.id) else { return nil }
        if let cached = store.cachedVersionPreview(shotID: shot.id, versionID: version.id,
                                                   revision: version.revision, maxSide: 1280) {
            return cached
        }
        return await store.versionPreview(shot: shot, version: version, maxSide: 1280)
    }

    private func loadDetail() {
        let currentKey = editKey
        guard detailKey != currentKey, detailTask == nil, isCurrent else { return }
        let shot = self.shot
        let dir = store.dir(shot.id)
        let recipe: EditRecipe
        if let attempt, let version = store.tryVersion(attempt, for: shot.id) {
            recipe = version.recipe
        } else {
            recipe = store.recipe(for: shot.id)
        }
        detailTask = Task {
            let start = Date()
            let work = Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard !Task.isCancelled else { return nil }
                return ShotRenderer.renderZoomDetail(shot, in: dir, recipe: recipe)
            }
            let rendered = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            detailTask = nil
            guard !Task.isCancelled, let rendered, editKey == currentKey else { return }
            detail = rendered
            detailKey = currentKey
            Diag.log(.viewer, "try zoom render \(Int(rendered.size.width))×\(Int(rendered.size.height)) in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        }
    }

    private func dropDetail() {
        detailTask?.cancel()
        detailTask = nil
        detail = nil
        detailKey = nil
    }
}

/// Imperative gesture/rotation bookkeeping for `AlbumView`'s full-screen pager (same discipline as
/// `PhotoViewer.ViewerTracker`: never invalidates `body` during pinches or layout passes).
@MainActor
private final class AlbumPagerTracker {
    var pagerSize: CGSize = .zero
    var settledID: UUID?
    var isRotating = false
    var rotationGeneration = 0
    var lastMultiTouch = Date.distantPast
    var pinchedDuringDrag = false
    var recentlyPinched: Bool { Date().timeIntervalSince(lastMultiTouch) < 0.6 }
}

private struct AlbumRow: View {
    let album: Album
    let count: Int

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: album.isFavorites ? "heart.fill" : "rectangle.stack.fill")
                .font(.system(size: 17))
                .foregroundStyle(Color.tan)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(album.name).foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        let photos = count == 1 ? "1 photo" : "\(count) photos"
        switch album.tries.count {
        case 0: return photos
        case 1: return "\(photos) · 1 try"
        default: return "\(photos) · \(album.tries.count) tries"
        }
    }
}

private struct EditChoice: Hashable {
    let edit: AlbumEdit
    let name: String
}

/// The album edits to choose from: Main, then each try.
private func editChoices(_ album: Album?) -> [EditChoice] {
    [EditChoice(edit: .main, name: "Main")]
        + (album?.tries ?? []).map { EditChoice(edit: .attempt($0.id), name: $0.name) }
}

private func editName(_ edit: AlbumEdit, in album: Album?) -> String {
    switch edit {
    case .main: "Main"
    case .attempt(let id): album?.tryNamed(id)?.name ?? "Main"
    }
}

/// Export items for some of an album's photos as one of its edits.
@MainActor
private func exportItems(_ shots: [Shot], edit: AlbumEdit, album: Album?, store: ShotStore) -> [ShotExporter.Item] {
    if case .attempt(let id) = edit, let attempt = album?.tryNamed(id) {
        return shots.compactMap { shot in
            store.tryVersion(attempt, for: shot.id).map {
                ShotExporter.Item(shot: shot, recipe: $0.recipe, label: attempt.name)
            }
        }
    }
    return shots.map { ShotExporter.Item(shot: $0, recipe: store.recipe(for: $0.id), label: nil) }
}

private func albumDockLabel(_ title: String, icon: String, tint: Color = .white) -> some View {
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

// MARK: - Add to Album

/// Picks the album (or makes a new one) that selected photos go into. Favorites hearts them.
struct AddToAlbumSheet: View {
    let store: ShotStore
    let count: Int
    let onPick: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { naming = true } label: { Label("New Album…", systemImage: "plus") }
                        .accessibilityIdentifier("addToAlbum.new")
                }
                Section {
                    ForEach(store.albums) { album in
                        Button { onPick(album.id) } label: {
                            AlbumRow(album: album, count: store.memberCount(of: album))
                        }
                        .accessibilityIdentifier(album.isFavorites ? "addToAlbum.favorites" : "addToAlbum.album")
                    }
                }
            }
            .navigationTitle(count == 1 ? "Add 1 Photo To" : "Add \(count) Photos To")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert("New Album", isPresented: $naming) {
                TextField("Name", text: $newName)
                Button("Create") {
                    let album = store.createAlbum(named: newName)
                    newName = ""
                    onPick(album.id)
                }
                Button("Cancel", role: .cancel) { newName = "" }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Albums

/// Every album, Favorites first. Opened from the Library's Albums button.
struct AlbumsView: View {
    let store: ShotStore
    let camera: CameraController

    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var newName = ""
    @State private var renaming: Album?
    @State private var renameText = ""
    @State private var deleting: Album?

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.albums) { album in
                    NavigationLink(value: album.id) {
                        AlbumRow(album: album, count: store.memberCount(of: album))
                    }
                    .accessibilityIdentifier(album.isFavorites ? "albums.favorites" : "albums.album")
                    .contextMenu {
                        if !album.isFavorites {
                            Button {
                                renameText = album.name
                                renaming = album
                            } label: { Label("Rename", systemImage: "pencil") }
                            Button(role: .destructive) { deleting = album } label: { Label("Delete Album", systemImage: "trash") }
                        }
                    }
                    .swipeActions {
                        if !album.isFavorites {
                            Button(role: .destructive) { deleting = album } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                }
                Button { naming = true } label: { Label("New Album", systemImage: "plus") }
                    .accessibilityIdentifier("albums.new")
            }
            .navigationTitle("Albums")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: UUID.self) { id in
                AlbumView(albumID: id, store: store, camera: camera)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("albums.done")
                }
            }
            .background {
                Color.clear.alert("New Album", isPresented: $naming) {
                    TextField("Name", text: $newName)
                    Button("Create") {
                        store.createAlbum(named: newName)
                        newName = ""
                    }
                    Button("Cancel", role: .cancel) { newName = "" }
                } message: {
                    Text("Add photos from the Library: select them, then tap Album.")
                }
                Color.clear.alert("Rename Album", isPresented: Binding(get: { renaming != nil },
                                                                       set: { if !$0 { renaming = nil } })) {
                    TextField("Name", text: $renameText)
                    Button("Save") { if let album = renaming { store.renameAlbum(album.id, to: renameText) } }
                    Button("Cancel", role: .cancel) {}
                }
                Color.clear.confirmationDialog(deleting.map { "Delete “\($0.name)”?" } ?? "",
                                               isPresented: Binding(get: { deleting != nil },
                                                                    set: { if !$0 { deleting = nil } }),
                                               titleVisibility: .visible) {
                    Button("Delete Album", role: .destructive) { if let album = deleting { store.deleteAlbum(album.id) } }
                } message: {
                    Text("Its tries are deleted. The photos and their Main edits stay in the Library.")
                }
            }
        }
        .tint(.tan)
        .preferredColorScheme(.dark)
    }
}

// MARK: - New Try

/// What a new try puts on every photo: the copied grade, or a look.
struct NewTrySheet: View {
    let onPick: (AlbumTry.Source) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let copied = EditClipboard.recipe {
                    Section {
                        Button { onPick(.grade(copied)) } label: {
                            Label("Paste Copied Grade", systemImage: "doc.on.clipboard")
                        }
                        .accessibilityIdentifier("album.newTry.copied")
                    } footer: {
                        Text("The grade from Copy Grade, on each photo's own crop and RAW.")
                    }
                }
                ForEach(LookSet.allCases) { set in
                    Section(set.name) {
                        ForEach(Look.all.filter { $0.set == set }) { look in
                            Button { onPick(.look(look.id)) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(look.name).foregroundStyle(.primary)
                                    Text(look.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            .accessibilityIdentifier("album.newTry.\(look.id)")
                        }
                    }
                }
            }
            .navigationTitle("New Try")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Album

/// An album's photos as one of its edits: Main or a try, picked in the strip along the top.
/// + Try puts a look or the copied grade on all of them as a second edit (Main untouched);
/// the slider on a photo tweaks just that photo's edit. Compare shows two edits side by side;
/// Export and Share send the edit that's showing.
struct AlbumView: View {
    let albumID: UUID
    let store: ShotStore
    let camera: CameraController
    /// Presented on its own (from Add to Album) rather than pushed from Albums.
    var closesWithDone = false

    struct EditTarget: Identifiable {
        let shot: Shot
        let attempt: AlbumTry?
        var id: UUID { shot.id }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var edit: AlbumEdit = .main
    @State private var tick = 0
    @State private var selecting = false
    @State private var selectedIDs: Set<UUID> = []
    /// The photo shown full screen (swipe between them); nil shows the grid.
    @State private var pageID: UUID?
    @State private var chromeHidden = false
    @State private var pageZoomed = false
    @State private var dragY: CGFloat = 0
    @GestureState private var dismissDragActive = false
    @State private var pagerTracker = AlbumPagerTracker()
    /// Isolated live-scrub state for the album/try camera reel (never read by `AlbumView.body`).
    @State private var scrubState = FilmstripScrubState()
    /// UI tests: latest reported zoom scale in full-screen album/try view.
    @State private var zoomProbe = "1.00"
    @State private var holdingMain = false
    @State private var showNewTry = false
    @State private var renaming: AlbumTry?
    @State private var renameText = ""
    @State private var deletingTry: AlbumTry?
    @State private var confirmApplyMain = false
    @State private var showCompare = false
    @State private var showPhotosAlbumPicker = false
    @State private var editing: EditTarget?
    @State private var editPending = false
    @State private var share: ShareItem?
    @State private var working = false
    @State private var progress: BatchProgress?
    @State private var notice: String?
    @State private var noticeID = UUID()

    private var album: Album? { store.album(albumID) }

    private var attempt: AlbumTry? {
        if case .attempt(let id) = edit { return album?.tryNamed(id) }
        return nil
    }

    private var sideways: Bool { verticalSizeClass == .compact }

    /// The selected photos when selecting (empty when nothing is checked), otherwise all of them.
    private func targets(_ shots: [Shot]) -> [Shot] {
        selecting ? shots.filter { selectedIDs.contains($0.id) } : shots
    }

    private var navTitle: String {
        if selecting {
            return selectedIDs.isEmpty ? "Select Items" : "\(selectedIDs.count) Selected"
        }
        return album?.name ?? "Album"
    }

    private struct PrefetchKey: Equatable {
        let edit: AlbumEdit
        let pageID: UUID?
        let tick: Int
        let count: Int
    }

    var body: some View {
        let shots = album.map { store.members(of: $0) } ?? []
        let inPager = pageID != nil && shots.contains(where: { $0.id == pageID })
        let hideBars = inPager && chromeHidden
        content(shots)
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(selecting || inPager)
            .toolbar(hideBars ? .hidden : .visible, for: .navigationBar)
            .statusBarHidden(hideBars)
            .toolbar { toolbar(shots) }
            // Grid uses safeAreaInset so scrolling starts below editStrip and clears dock;
            // full-screen pager overlays them so toggling chrome never resizes ZoomingScrollView
            // or resets the active zoom scale.
            .safeAreaInset(edge: .top, spacing: 0) { if !inPager { editStrip } }
            .safeAreaInset(edge: .bottom, spacing: 0) { if !shots.isEmpty && !inPager { dock(shots) } }
            .overlay(alignment: .top) {
                VStack(spacing: 6) {
                    if inPager && !hideBars {
                        editStrip
                            .transition(.opacity)
                        if !sideways, let currentShot = pageID.flatMap({ id in shots.first(where: { $0.id == id }) }) {
                            LiveInfoLine(store: store, scrubState: scrubState, fallbackShot: currentShot)
                                .padding(.horizontal, 14)
                                .transition(.opacity)
                        }
                    }
                    if let progress {
                        ProgressPill(progress: progress).padding(.top, inPager ? 2 : 8)
                    } else if let notice {
                        Toast(text: notice).padding(.top, inPager ? 2 : 8).padding(.horizontal, 24).transition(.opacity)
                    }
                    if inPager && holdingMain {
                        HStack {
                            Spacer()
                            Text("Main")
                                .font(.system(size: 11, weight: .bold))
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(.trailing, 12)
                        }
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if inPager && !shots.isEmpty {
                    dock(shots)
                        .opacity(hideBars ? 0 : 1)
                        .allowsHitTesting(!hideBars)
                }
            }
            .overlay(alignment: .topTrailing) {
                if TestHooks.isUITest && inPager {
                    let state = "zoomed=\(pageZoomed ? 1 : 0) scale=\(zoomProbe)"
                    Text(state)
                        .font(.system(size: 6))
                        .foregroundStyle(.white.opacity(0.02))
                        .frame(width: 20, height: 8)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("album.zoomProbe")
                        .accessibilityLabel(state)
                }
            }
            .background { presentations(shots) }
            .task(id: PrefetchKey(edit: edit, pageID: pageID, tick: tick, count: shots.count)) {
                guard let attempt else {
                    store.cancelTryPrefetch()
                    return
                }
                if let pageID {
                    store.prefetchTryPreviews(shots: shots, around: pageID, attempts: [attempt], maxSide: 1280)
                } else {
                    store.prewarmTryThumbs(shots: shots, attempt: attempt)
                }
            }
            .onChange(of: pageID) { _, id in
                if !pagerTracker.isRotating {
                    DispatchQueue.main.async {
                        if !pagerTracker.isRotating, pageID == id { pagerTracker.settledID = id }
                    }
                }
                pageZoomed = false
                dragY = 0
                holdingMain = false
                pagerTracker.pinchedDuringDrag = false
                if TestHooks.isUITest { zoomProbe = "1.00" }
                if id == nil {
                    chromeHidden = false
                    scrubState.shotID = nil
                }
            }
            .onChange(of: edit) { _, _ in
                holdingMain = false
            }
            .onChange(of: pageZoomed) { _, zoomed in
                if zoomed, dragY != 0 { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragY = 0 } }
            }
            .onChange(of: dismissDragActive) { _, active in
                if !active, dragY != 0 {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragY = 0 }
                }
            }
            .onDisappear { store.cancelTryPrefetch() }
            .onChange(of: album?.tries.map(\.id) ?? []) { _, ids in
                // The try showing was deleted: back to Main.
                if case .attempt(let id) = edit, !ids.contains(id) { edit = .main }
            }
            .tint(.tan)
            .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func content(_ shots: [Shot]) -> some View {
        if album == nil {
            ContentUnavailableView("Album deleted", systemImage: "rectangle.stack")
        } else if shots.isEmpty {
            ContentUnavailableView(album?.isFavorites == true ? "No favorites yet" : "No photos yet",
                                   systemImage: album?.isFavorites == true ? "heart" : "rectangle.stack.badge.plus",
                                   description: Text(album?.isFavorites == true
                                                     ? "Tap ♡ on a photo to add it here."
                                                     : "In the Library, select photos, then tap Album."))
        } else if let pageID, shots.contains(where: { $0.id == pageID }) {
            ZStack {
                pager(shots)
                AlbumScrubPreviewOverlay(
                    store: store,
                    scrubState: scrubState,
                    attempt: holdingMain ? nil : attempt,
                    tick: tick
                )
            }
        } else {
            grid(shots)
        }
    }

    // MARK: Edit strip

    private var editStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                editChip("Main", active: edit == .main, id: "album.edit.main") { edit = .main }
                ForEach(album?.tries ?? []) { t in
                    editChip(t.name, active: edit == .attempt(t.id), id: "album.try.\(t.name)") { edit = .attempt(t.id) }
                        .contextMenu {
                            Button {
                                renameText = t.name
                                renaming = t
                            } label: { Label("Rename", systemImage: "pencil") }
                            Button {
                                edit = .attempt(t.id)
                                confirmApplyMain = true
                            } label: { Label("Make Main…", systemImage: "checkmark.circle") }
                            Button(role: .destructive) { deletingTry = t } label: { Label("Delete Try…", systemImage: "trash") }
                        }
                }
                Button { showNewTry = true } label: {
                    Label("Try", systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.tan)
                        .padding(.horizontal, 12).frame(height: 34)
                        .overlay(Capsule().stroke(Color.tan.opacity(0.6), lineWidth: 1))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(album == nil || working)
                .accessibilityIdentifier("album.newTry")
            }
            .padding(.horizontal, 14)
        }
        .padding(.vertical, 2)
        .background(.bar)
    }

    private func editChip(_ title: String, active: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.selectionChanged()
            action()
        } label: {
            Text(title)
                .font(.system(size: 13, weight: active ? .bold : .medium))
                .lineLimit(1)
                .foregroundStyle(active ? .black : .white)
                .padding(.horizontal, 12).frame(height: 34)
                .background(active ? Color.tan : Color.white.opacity(0.13), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: Grid & pager

    private func grid(_ shots: [Shot]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                ForEach(shots) { shot in tile(shot) }
            }
        }
    }

    private func tile(_ shot: Shot) -> some View {
        let isSelected = selectedIDs.contains(shot.id)
        return AlbumEditImage(shot: shot, attempt: attempt, store: store, tick: tick)
            .aspectRatio(1, contentMode: .fill)
            .clipped()
            .overlay(alignment: .topTrailing) {
                if !selecting {
                    // Tweak just this photo's edit (Main, or its edit in the try).
                    Button { openEditor(shot) } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(.ultraThinMaterial, in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(working || editPending)
                    .accessibilityIdentifier("album.adjust")
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if selecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(isSelected ? Color.black : Color.white,
                                         isSelected ? Color.tan : Color.black.opacity(0.4))
                        .padding(5)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if selecting {
                    if isSelected { selectedIDs.remove(shot.id) } else { selectedIDs.insert(shot.id) }
                    Haptics.selectionChanged()
                } else {
                    withAnimation(.snappy(duration: 0.2)) { pageID = shot.id }
                }
            }
            // Its own element, so its Adjust button keeps its identifier.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("album.tile")
    }

    private func pager(_ shots: [Shot]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 0) {
                    ForEach(shots) { shot in
                        let current = shot.id == pageID
                        ZoomableAlbumPage(
                            shot: shot,
                            attempt: holdingMain ? nil : attempt,
                            store: store,
                            tick: tick,
                            isCurrent: current,
                            accessibilityID: "album.photo",
                            onTap: {
                                withAnimation(.easeOut(duration: 0.2)) { chromeHidden.toggle() }
                            },
                            onZoom: { scale in
                                guard shot.id == pageID else { return }
                                if TestHooks.isUITest { zoomProbe = String(format: "%.2f", scale) }
                                let zoomed = scale > 1.01
                                if zoomed != pageZoomed { pageZoomed = zoomed }
                                if zoomed { pagerTracker.pinchedDuringDrag = true }
                            },
                            onTouches: { multi in
                                if multi {
                                    pagerTracker.lastMultiTouch = Date()
                                    pagerTracker.pinchedDuringDrag = true
                                    if dragY != 0 {
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragY = 0 }
                                    }
                                } else {
                                    pagerTracker.pinchedDuringDrag = false
                                }
                            })
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(shot.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: Binding<UUID?>(
                get: { pageID },
                set: { id in
                    // Never clear `pageID` (back to grid) from a transient scroll layout pass.
                    guard let id, !pagerTracker.isRotating else { return }
                    pageID = id
                }
            ))
            .background(Color.black)
            .ignoresSafeArea()
            .offset(y: dragY)
            .scaleEffect(1 - min(dragY / 2400, 0.12))
            .onAppear {
                pagerTracker.settledID = pageID
                if let id = pageID { proxy.scrollTo(id) }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                let turned = pagerTracker.pagerSize != .zero && size != pagerTracker.pagerSize
                pagerTracker.pagerSize = size
                guard turned, let id = pagerTracker.settledID ?? pageID else { return }
                pagerTracker.isRotating = true
                pagerTracker.rotationGeneration &+= 1
                let gen = pagerTracker.rotationGeneration
                DispatchQueue.main.async {
                    if pageID != id { pageID = id }
                    proxy.scrollTo(id)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        if pagerTracker.rotationGeneration == gen { pagerTracker.isRotating = false }
                    }
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 24, coordinateSpace: .global)
                    .updating($dismissDragActive) { v, active, _ in
                        if !active, v.translation.height > 0, v.translation.height > abs(v.translation.width) * 1.4 {
                            active = true
                        }
                    }
                    .onChanged { v in
                        guard !pageZoomed, !pagerTracker.pinchedDuringDrag, !pagerTracker.recentlyPinched else { return }
                        if v.translation.height > 0, v.translation.height > abs(v.translation.width) * 1.4 {
                            dragY = v.translation.height
                        }
                    }
                    .onEnded { v in
                        if pageZoomed || pagerTracker.pinchedDuringDrag || pagerTracker.recentlyPinched {
                            if dragY != 0 { withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragY = 0 } }
                            return
                        }
                        if dragY > 130 || (v.predictedEndTranslation.height > 420 && dragY > 40) {
                            withAnimation(.snappy(duration: 0.2)) {
                                dragY = 0
                                pageID = nil
                            }
                        } else if dragY != 0 {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragY = 0 }
                        }
                    }
            )
        }
    }

    // MARK: Toolbar & dock

    @ToolbarContentBuilder
    private func toolbar(_ shots: [Shot]) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if selecting {
                Button("Cancel") {
                    withAnimation(.snappy(duration: 0.2)) { selecting = false }
                    selectedIDs = []
                }
                .accessibilityIdentifier("album.cancelSelect")
            } else if pageID != nil {
                Button { withAnimation(.snappy(duration: 0.2)) { pageID = nil } } label: {
                    Label("Grid", systemImage: "square.grid.2x2")
                }
                .accessibilityIdentifier("album.grid")
            } else if closesWithDone {
                Button("Done") { dismiss() }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("album.done")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            if selecting {
                Button(selectedIDs.count == shots.count ? "Deselect All" : "Select All") {
                    selectedIDs = selectedIDs.count == shots.count ? [] : Set(shots.map(\.id))
                }
            } else if pageID == nil {
                Button("Select") {
                    withAnimation(.snappy(duration: 0.2)) { selecting = true }
                }
                .disabled(shots.isEmpty)
                .accessibilityIdentifier("album.select")
            }
        }
    }

    private func dock(_ shots: [Shot]) -> some View {
        let count = targets(shots).count
        let disabled = count == 0 || working
        let inPager = pageID != nil && !selecting
        let fallbackShot = pageID.flatMap { id in shots.first(where: { $0.id == id }) }
        let reelBinding = Binding<String?>(
            get: { pageID?.uuidString },
            set: { newValue in
                if let newValue, let uuid = UUID(uuidString: newValue) {
                    pageID = uuid
                }
            }
        )
        return VStack(spacing: sideways ? 4 : 6) {
            if inPager, fallbackShot != nil {
                AlbumLivePageControls(
                    store: store,
                    scrubState: scrubState,
                    fallbackShot: fallbackShot,
                    attempt: attempt,
                    working: working,
                    editPending: editPending,
                    holdingMain: $holdingMain,
                    onAdjust: { openEditor($0) },
                    onReset: { target in
                        guard let attempt else { return }
                        store.resetTryVersion(attempt, for: target.id)
                        tick += 1
                        Haptics.impact(.light)
                        flash("Back to “\(attempt.name)”")
                    }
                )
            }
            if inPager && !shots.isEmpty {
                Filmstrip(
                    store: store,
                    shots: shots,
                    selectedID: reelBinding,
                    scrubState: scrubState,
                    attempt: holdingMain ? nil : attempt,
                    tick: tick,
                    showFavoriteBadge: album?.isFavorites != true,
                    cellAccessibilityID: "album.filmstrip.cell"
                )
                .frame(height: sideways ? 46 : 54)
            }
            HStack(spacing: 0) {
                Button { showCompare = true } label: {
                    albumDockLabel("Compare", icon: "square.split.2x1")
                }
                .buttonStyle(.plain)
                .disabled((album?.tries.isEmpty ?? true) || working)
                .opacity(((album?.tries.isEmpty ?? true) || working) ? 0.35 : 1)
                .accessibilityIdentifier("album.compare")

                Menu {
                    Button { showPhotosAlbumPicker = true } label: {
                        Label("Save to Photos Album…", systemImage: "photo.on.rectangle.angled")
                    }
                    .accessibilityIdentifier("album.export.album")
                    Button { export(shots) } label: {
                        Label("Save to Photos", systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("album.export.photos")
                    Button { export(shots, format: .jpeg) } label: {
                        Label("Save as JPEG", systemImage: "doc.richtext")
                    }
                    .accessibilityIdentifier("album.export.jpeg")
                } label: {
                    albumDockLabel("Export", icon: "square.and.arrow.down", tint: .tan)
                }
                .disabled(disabled)
                .opacity(disabled ? 0.35 : 1)
                .accessibilityIdentifier("album.export")

                Button { shareFiles(shots) } label: {
                    albumDockLabel("Share", icon: "square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .opacity(disabled ? 0.35 : 1)
                .accessibilityIdentifier("album.share")

                if attempt != nil {
                    Button { confirmApplyMain = true } label: {
                        albumDockLabel("Make Main", icon: "checkmark.circle")
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                    .opacity(disabled ? 0.35 : 1)
                    .accessibilityIdentifier("album.applyMain")
                }

                if selecting {
                    Button {
                        store.removeFromAlbum(albumID, ids: Array(selectedIDs))
                        flash(album?.isFavorites == true ? "Removed from Favorites" : "Removed from the album")
                        selectedIDs = []
                        selecting = false
                    } label: {
                        albumDockLabel("Remove", icon: album?.isFavorites == true ? "heart.slash" : "minus.circle", tint: .red)
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedIDs.isEmpty || working)
                    .opacity((selectedIDs.isEmpty || working) ? 0.35 : 1)
                    .accessibilityIdentifier("album.remove")
                }
            }
            .padding(.horizontal, 6)
        }
        .padding(.vertical, 6)
        .background(.bar)
    }

    // MARK: Presentations (one per anchor view)

    @ViewBuilder
    private func presentations(_ shots: [Shot]) -> some View {
        Color.clear.sheet(isPresented: $showNewTry) {
            NewTrySheet { source in
                showNewTry = false
                if let made = store.addTry(to: albumID, source: source) {
                    edit = .attempt(made.id)
                    flash("“\(made.name)” on \(shots.count == 1 ? "1 photo" : "\(shots.count) photos") · Main untouched")
                }
            }
            .presentationDetents([.medium, .large])
        }
        Color.clear.fullScreenCover(isPresented: $showCompare) {
            AlbumCompareView(albumID: albumID, store: store, camera: camera, first: edit,
                             second: secondEdit(after: edit), initialPageID: pageID)
        }
        Color.clear.fullScreenCover(item: $editing, onDismiss: {
            if ScreenOrientation.screen == .editor { ScreenOrientation.screen = .viewer }
            tick += 1
        }) { target in
            editor(for: target)
        }
        Color.clear.sheet(isPresented: $showPhotosAlbumPicker) {
            AlbumPickerSheet(count: targets(shots).count, defaultFormat: camera.settings.exportFormat) { target, format in
                export(shots, to: target, format: format)
            }
            .presentationDetents([.medium, .large])
        }
        Color.clear.sheet(item: $share) { item in
            ActivityView(items: item.urls).presentationDetents([.medium, .large]).ignoresSafeArea()
        }
        Color.clear.alert("Rename Try", isPresented: Binding(get: { renaming != nil },
                                                             set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Save") { if let t = renaming { store.renameTry(t.id, in: albumID, to: renameText) } }
            Button("Cancel", role: .cancel) {}
        }
        Color.clear.confirmationDialog(deletingTry.map { "Delete “\($0.name)”?" } ?? "",
                                       isPresented: Binding(get: { deletingTry != nil },
                                                            set: { if !$0 { deletingTry = nil } }),
                                       titleVisibility: .visible) {
            Button("Delete Try", role: .destructive) {
                if let t = deletingTry { store.deleteTry(t.id, in: albumID) }
            }
        } message: {
            Text("Each photo's edit in this try is deleted. Main edits stay.")
        }
        Color.clear.confirmationDialog(applyTitle(shots), isPresented: $confirmApplyMain, titleVisibility: .visible) {
            Button("Make Main") { applyToMain(shots) }
        } message: {
            Text("Each photo's Main edit becomes its edit in this try. The try stays, so you can compare and come back.")
        }
    }

    private func applyTitle(_ shots: [Shot]) -> String {
        let n = targets(shots).count
        let name = attempt?.name ?? "this try"
        return n == 1 ? "Make “\(name)” the Main edit?" : "Make “\(name)” the Main edit of \(n) photos?"
    }

    /// What Compare starts against: the next try, or Main when a try is showing.
    private func secondEdit(after first: AlbumEdit) -> AlbumEdit {
        switch first {
        case .main: return album?.tries.last.map { .attempt($0.id) } ?? .main
        case .attempt: return .main
        }
    }

    @ViewBuilder
    private func editor(for target: EditTarget) -> some View {
        let onSetDefault: (EditRecipe) -> Void = { grade in
            camera.update {
                $0.defaultGrade = grade
                if grade.look == nil || Look.named(grade.look) != nil { $0.captureLook = grade.look }
            }
        }
        if let attempt = target.attempt, let version = store.tryVersion(attempt, for: target.shot.id) {
            EditorView(shot: target.shot, store: store, defaultGrade: camera.settings.savedDefaultGrade,
                       initialRecipe: version.recipe,
                       editBadge: attempt.name.uppercased(),
                       onCommit: { updated in
                           store.updateVersion(version.id, for: target.shot.id, recipe: updated) != nil
                       },
                       onSetDefault: onSetDefault) { _ in
                flash("Saved in “\(attempt.name)” · Main untouched")
            }
        } else {
            EditorView(shot: target.shot, store: store, defaultGrade: camera.settings.savedDefaultGrade,
                       onSetDefault: onSetDefault) { _ in }
        }
    }

    // MARK: Actions

    /// The editor is always upright: held sideways, the screen turns first (as in the viewer).
    private func openEditor(_ shot: Shot) {
        guard editing == nil, !editPending else { return }
        let target = EditTarget(shot: shot, attempt: attempt)
        let turnFirst = ScreenOrientation.isSideways
        ScreenOrientation.screen = .editor
        guard turnFirst else {
            editing = target
            return
        }
        editPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + ScreenOrientation.turnUpright) {
            editPending = false
            guard ScreenOrientation.screen == .editor else { return }
            editing = target
        }
    }

    private func export(_ shots: [Shot], to photosAlbum: PhotoLibrary.AlbumTarget? = nil, format: ShotExportFormat? = nil) {
        guard !working else { return }
        let items = exportItems(targets(shots), edit: edit, album: album, store: store)
        guard !items.isEmpty else { return }
        var options = ShotExporter.Options(camera.settings)
        if let format { options.format = format }
        working = true
        Task {
            do {
                let n = try await ShotExporter.exportToPhotos(items, store: store, options: options, album: photosAlbum,
                                                              markExported: attempt == nil) { done, total in
                    progress = BatchProgress(verb: "Exporting", done: done, total: total)
                }
                Haptics.success()
                let dest = photosAlbum.map { "“\($0.title)”" } ?? "Photos"
                flash(n == 1 ? "Saved to \(dest)" : "\(n) saved to \(dest)")
            } catch {
                flash("Couldn't save: \(error.localizedDescription)")
            }
            working = false
            progress = nil
        }
    }

    private func shareFiles(_ shots: [Shot]) {
        guard !working else { return }
        let items = exportItems(targets(shots), edit: edit, album: album, store: store)
        guard !items.isEmpty else { return }
        working = true
        Task {
            let urls = await ShotExporter.shareFiles(items, store: store, options: .init(camera.settings)) { done, total in
                progress = BatchProgress(verb: "Preparing", done: done, total: total)
            }
            working = false
            progress = nil
            if !urls.isEmpty {
                share = ShareItem(urls: urls)
            } else {
                flash("Couldn't prepare photos to share")
            }
        }
    }

    private func applyToMain(_ shots: [Shot]) {
        guard let attempt, !working else { return }
        if selecting, selectedIDs.isEmpty { return }
        let subset = selecting ? selectedIDs : nil
        let n = store.applyTryToMain(attempt, in: albumID, only: subset)
        tick += 1
        Haptics.success()
        flash(n == 1 ? "“\(attempt.name)” is now the Main edit" : "“\(attempt.name)” is now the Main edit of \(n)")
    }

    private func flash(_ text: String) {
        let id = UUID()
        noticeID = id
        withAnimation { notice = text }
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            if noticeID == id { withAnimation { notice = nil } }
        }
    }
}

// MARK: - Compare

/// Two of an album's edits side by side (stacked upright, next to each other sideways), one
/// photo at a time: swipe through the album. Share or save both, named by edit.
struct AlbumCompareView: View {
    let albumID: UUID
    let store: ShotStore
    let camera: CameraController

    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var first: AlbumEdit
    @State private var second: AlbumEdit
    @State private var pageID: UUID?
    @State private var pagerTracker = AlbumPagerTracker()
    @State private var scrubState = FilmstripScrubState()
    @State private var share: ShareItem?
    @State private var showPhotosAlbumPicker = false
    @State private var working = false
    @State private var progress: BatchProgress?
    @State private var notice: String?
    @State private var noticeID = UUID()

    init(albumID: UUID, store: ShotStore, camera: CameraController, first: AlbumEdit, second: AlbumEdit,
         initialPageID: UUID? = nil) {
        self.albumID = albumID
        self.store = store
        self.camera = camera
        _first = State(initialValue: first)
        _second = State(initialValue: second)
        _pageID = State(initialValue: initialPageID)
    }

    private var album: Album? { store.album(albumID) }

    private struct ComparePrefetchKey: Equatable {
        let pageID: UUID?
        let first: AlbumEdit
        let second: AlbumEdit
        let count: Int
    }

    var body: some View {
        let shots = album.map { store.members(of: $0) } ?? []
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    picker(selection: $first, id: "compare.first")
                    Text("vs").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    picker(selection: $second, id: "compare.second")
                }
                .padding(.horizontal, 14).padding(.vertical, 6)

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 0) {
                            ForEach(shots) { shot in
                                let current = (pageID ?? shots.first?.id) == shot.id
                                ComparePairPage(
                                    shot: shot,
                                    album: album,
                                    store: store,
                                    first: first,
                                    second: second,
                                    isCurrent: current,
                                    sideways: verticalSizeClass == .compact
                                )
                                .containerRelativeFrame([.horizontal, .vertical])
                                .id(shot.id)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.paging)
                    .scrollPosition(id: Binding<UUID?>(
                        get: { pageID },
                        set: { id in
                            guard let id, !pagerTracker.isRotating else { return }
                            pageID = id
                        }
                    ))
                    .onAppear {
                        let initial = (pageID.flatMap { id in shots.contains(where: { $0.id == id }) ? id : nil })
                            ?? shots.first?.id
                        pageID = initial
                        pagerTracker.settledID = initial
                        if let initial { proxy.scrollTo(initial) }
                    }
                    .onChange(of: pageID) { _, id in
                        if !pagerTracker.isRotating {
                            DispatchQueue.main.async {
                                if !pagerTracker.isRotating, pageID == id { pagerTracker.settledID = id }
                            }
                        }
                    }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                        let turned = pagerTracker.pagerSize != .zero && size != pagerTracker.pagerSize
                        pagerTracker.pagerSize = size
                        guard turned, let id = pagerTracker.settledID ?? pageID else { return }
                        pagerTracker.isRotating = true
                        pagerTracker.rotationGeneration &+= 1
                        let gen = pagerTracker.rotationGeneration
                        DispatchQueue.main.async {
                            if pageID != id { pageID = id }
                            proxy.scrollTo(id)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                if pagerTracker.rotationGeneration == gen { pagerTracker.isRotating = false }
                            }
                        }
                    }
                }
                .overlay {
                    AlbumCompareScrubOverlay(
                        album: album,
                        store: store,
                        scrubState: scrubState,
                        first: first,
                        second: second,
                        sideways: verticalSizeClass == .compact
                    )
                }
            }
            .background(Color.black)
            .overlay(alignment: .bottom) {
                if let progress {
                    ProgressPill(progress: progress).padding(.bottom, 8)
                } else if let notice {
                    Toast(text: notice).padding(.bottom, 8).padding(.horizontal, 24)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { dock(shots) }
            .navigationTitle("Compare")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("compare.done")
                }
            }
            .background {
                Color.clear.sheet(item: $share) { item in
                    ActivityView(items: item.urls).presentationDetents([.medium, .large]).ignoresSafeArea()
                }
                Color.clear.sheet(isPresented: $showPhotosAlbumPicker) {
                    AlbumPickerSheet(count: shots.count * 2, defaultFormat: camera.settings.exportFormat) { target, format in
                        saveBoth(shots, to: target, format: format)
                    }
                    .presentationDetents([.medium, .large])
                }
            }
            .task(id: ComparePrefetchKey(pageID: pageID, first: first, second: second, count: shots.count)) {
                let attempts: [AlbumTry] = [first, second].compactMap { choice in
                    if case .attempt(let id) = choice { return album?.tryNamed(id) }
                    return nil
                }
                if attempts.isEmpty {
                    store.cancelTryPrefetch()
                } else {
                    store.prefetchTryPreviews(shots: shots, around: pageID, attempts: attempts, maxSide: 1280, radius: 1)
                }
            }
            .onDisappear { store.cancelTryPrefetch() }
        }
        .tint(.tan)
        .preferredColorScheme(.dark)
    }

    private func picker(selection: Binding<AlbumEdit>, id: String) -> some View {
        Menu {
            ForEach(editChoices(album), id: \.edit) { choice in
                Button {
                    selection.wrappedValue = choice.edit
                } label: {
                    if choice.edit == selection.wrappedValue {
                        Label(choice.name, systemImage: "checkmark")
                    } else {
                        Text(choice.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(editName(selection.wrappedValue, in: album)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 12).frame(height: 34)
            .background(Color.tan, in: Capsule())
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier(id)
    }

    private func dock(_ shots: [Shot]) -> some View {
        let disabled = working || shots.isEmpty
        let reelBinding = Binding<String?>(
            get: { (pageID ?? shots.first?.id)?.uuidString },
            set: { newValue in
                if let newValue, let uuid = UUID(uuidString: newValue) {
                    pageID = uuid
                }
            }
        )
        let firstAttempt: AlbumTry? = {
            if case .attempt(let id) = first { return album?.tryNamed(id) }
            return nil
        }()
        return VStack(spacing: 6) {
            if shots.count > 1 {
                Filmstrip(
                    store: store,
                    shots: shots,
                    selectedID: reelBinding,
                    scrubState: scrubState,
                    attempt: firstAttempt,
                    showFavoriteBadge: album?.isFavorites != true,
                    cellAccessibilityID: "compare.filmstrip.cell"
                )
                .frame(height: verticalSizeClass == .compact ? 44 : 52)
            }
            HStack(spacing: 0) {
                Button { shareBoth(shots) } label: {
                    albumDockLabel("Share Both", icon: "square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .opacity(disabled ? 0.35 : 1)
                .accessibilityIdentifier("compare.shareBoth")
                Menu {
                    Button { showPhotosAlbumPicker = true } label: {
                        Label("Save Both to Photos Album…", systemImage: "photo.on.rectangle.angled")
                    }
                    .accessibilityIdentifier("compare.saveBoth.album")
                    Button { saveBoth(shots) } label: {
                        Label("Save Both to Photos", systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("compare.saveBoth.photos")
                    Button { saveBoth(shots, format: .jpeg) } label: {
                        Label("Save Both as JPEG", systemImage: "doc.richtext")
                    }
                    .accessibilityIdentifier("compare.saveBoth.jpeg")
                } label: {
                    albumDockLabel("Save Both", icon: "square.and.arrow.down", tint: .tan)
                }
                .disabled(disabled)
                .opacity(disabled ? 0.35 : 1)
                .accessibilityIdentifier("compare.saveBoth")
            }
            .disabled(working || shots.isEmpty)
            .opacity(working ? 0.35 : 1)
            .padding(.horizontal, 6)
        }
        .padding(.vertical, 6)
        .background(.bar)
    }

    /// Both edits of every photo, the edit's name in each file name.
    private func bothItems(_ shots: [Shot]) -> [ShotExporter.Item] {
        let a = exportItems(shots, edit: first, album: album, store: store).map(labelled(first))
        let b = exportItems(shots, edit: second, album: album, store: store).map(labelled(second))
        return a + b
    }

    private func labelled(_ edit: AlbumEdit) -> (ShotExporter.Item) -> ShotExporter.Item {
        { item in ShotExporter.Item(shot: item.shot, recipe: item.recipe, label: editName(edit, in: album)) }
    }

    private func shareBoth(_ shots: [Shot]) {
        guard !working else { return }
        let items = bothItems(shots)
        guard !items.isEmpty else { return }
        working = true
        Task {
            let urls = await ShotExporter.shareFiles(items, store: store, options: .init(camera.settings)) { done, total in
                progress = BatchProgress(verb: "Preparing", done: done, total: total)
            }
            working = false
            progress = nil
            if !urls.isEmpty {
                share = ShareItem(urls: urls)
            } else {
                flash("Couldn't prepare photos to share")
            }
        }
    }

    private func saveBoth(_ shots: [Shot], to photosAlbum: PhotoLibrary.AlbumTarget? = nil, format: ShotExportFormat? = nil) {
        guard !working else { return }
        let items = bothItems(shots)
        guard !items.isEmpty else { return }
        var options = ShotExporter.Options(camera.settings)
        if let format { options.format = format }
        working = true
        Task {
            do {
                let n = try await ShotExporter.exportToPhotos(items, store: store, options: options, album: photosAlbum,
                                                              markExported: false) { done, total in
                    progress = BatchProgress(verb: "Exporting", done: done, total: total)
                }
                Haptics.success()
                let dest = photosAlbum.map { "“\($0.title)”" } ?? "Photos"
                flash("\(n) saved to \(dest)")
            } catch {
                flash("Couldn't save: \(error.localizedDescription)")
            }
            working = false
            progress = nil
        }
    }

    private func flash(_ text: String) {
        let id = UUID()
        noticeID = id
        withAnimation { notice = text }
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            if noticeID == id { withAnimation { notice = nil } }
        }
    }
}

/// One photo's pair in `AlbumCompareView`, owning a per-page `ZoomSyncGroup` so pinching,
/// double-tapping, or panning either side mirrors identically on the other.
private struct ComparePairPage: View {
    let shot: Shot
    let album: Album?
    let store: ShotStore
    let first: AlbumEdit
    let second: AlbumEdit
    let isCurrent: Bool
    let sideways: Bool

    @State private var syncGroup = ZoomSyncGroup()

    var body: some View {
        let layout = sideways
            ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 4))
        layout {
            side(edit: first, id: "compare.photo.first")
            side(edit: second, id: "compare.photo.second")
        }
        .padding(.horizontal, 4)
    }

    private func side(edit: AlbumEdit, id: String) -> some View {
        let attempt: AlbumTry? = {
            if case .attempt(let tryID) = edit { return album?.tryNamed(tryID) }
            return nil
        }()
        return ZoomableAlbumPage(shot: shot, attempt: attempt, store: store, tick: 0,
                                 isCurrent: isCurrent, accessibilityID: id, syncGroup: syncGroup)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay(alignment: .topLeading) {
                Text(editName(edit, in: album))
                    .font(.system(size: 11, weight: .bold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(8)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("compare.side")
    }
}

// MARK: - Album & Try Live Reel Helpers

/// Lightweight full-screen scrub preview for `AlbumView`'s camera reel. Renders the active
/// Try (or Main) at 120 fps while dragging the reel without re-evaluating `ZoomableAlbumPage`.
private struct AlbumScrubPreviewOverlay: View {
    let store: ShotStore
    let scrubState: FilmstripScrubState
    let attempt: AlbumTry?
    let tick: Int

    @State private var upgradedKey: String?
    @State private var upgradedImage: UIImage?

    private func cached(for shot: Shot) -> UIImage? {
        if let attempt, let v = store.existingTryVersion(attempt.id, for: shot.id) {
            return store.cachedVersionPreview(shotID: shot.id, versionID: v.id,
                                              revision: v.revision, maxSide: 1280)
                ?? store.cachedVersionPreview(shotID: shot.id, versionID: v.id,
                                              revision: v.revision, maxSide: 360)
                ?? store.cachedImage(shot, .preview)
                ?? store.cachedImage(shot, .thumb)
        }
        return store.cachedImage(shot, .preview) ?? store.cachedImage(shot, .thumb)
    }

    var body: some View {
        if let id = scrubState.shotID, let shot = store.shot(id) {
            let key = "\(id.uuidString)-\(attempt?.id.uuidString ?? "main")-\(tick)"
            let shown = (upgradedKey == key ? upgradedImage : nil) ?? cached(for: shot)
            GeometryReader { geo in
                ZStack {
                    Color.black
                    if let shown {
                        Image(uiImage: shown)
                            .resizable()
                            .scaledToFit()
                            .frame(width: geo.size.width, height: geo.size.height)
                    }
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .task(id: key) {
                upgradedKey = nil
                upgradedImage = nil
                if let attempt {
                    if let v = store.existingTryVersion(attempt.id, for: shot.id),
                       store.cachedVersionPreview(shotID: shot.id, versionID: v.id,
                                                  revision: v.revision, maxSide: 1280) != nil {
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled, scrubState.shotID == id,
                          let v = store.tryVersion(attempt, for: shot.id) else { return }
                    if let loaded = await store.versionPreview(shot: shot, version: v, maxSide: 1280),
                       !Task.isCancelled, scrubState.shotID == id {
                        upgradedKey = key
                        upgradedImage = loaded
                    }
                } else {
                    if store.cachedImage(shot, .preview) != nil { return }
                    if store.cachedImage(shot, .thumb) == nil,
                       let thumb = await store.image(shot, .thumb),
                       !Task.isCancelled, scrubState.shotID == id {
                        upgradedKey = key
                        upgradedImage = thumb
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled, scrubState.shotID == id else { return }
                    if let loaded = await store.image(shot, .preview),
                       !Task.isCancelled, scrubState.shotID == id {
                        upgradedKey = key
                        upgradedImage = loaded
                    }
                }
            }
        }
    }
}

/// Isolated page controls for `AlbumView` so Adjust, Reset, Favorite, and Hold-Main stay
/// synchronized with the live photo while scrubbing the album/try camera reel.
private struct AlbumLivePageControls: View {
    let store: ShotStore
    let scrubState: FilmstripScrubState
    let fallbackShot: Shot?
    let attempt: AlbumTry?
    let working: Bool
    let editPending: Bool
    @Binding var holdingMain: Bool
    let onAdjust: (Shot) -> Void
    let onReset: (Shot) -> Void

    var body: some View {
        if let shot = scrubState.shotID.flatMap({ store.shot($0) }) ?? fallbackShot {
            HStack(spacing: 10) {
                Button { onAdjust(shot) } label: {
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
                .accessibilityIdentifier("album.pageAdjust")

                if attempt != nil {
                    Button { onReset(shot) } label: {
                        Label("Reset", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(working || editPending)
                    .accessibilityIdentifier("album.resetOne")
                }

                Spacer()

                Button {
                    Haptics.impact(.light)
                    store.setFavorite(!shot.favorite, for: [shot.id])
                } label: {
                    Image(systemName: shot.favorite ? "heart.fill" : "heart")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(shot.favorite ? Color.tan : .white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.14), in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityIdentifier("album.favorite")
                .accessibilityLabel(shot.favorite ? "Unfavorite" : "Favorite")

                if attempt != nil {
                    // Hold to see this photo's Main edit instead of the try.
                    Label("Main", systemImage: holdingMain ? "square.split.2x1.fill" : "square.split.2x1")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(holdingMain ? .black : .white)
                        .padding(.horizontal, 11).frame(height: 34)
                        .background(holdingMain ? Color.tan : Color.white.opacity(0.14), in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .onLongPressGesture(minimumDuration: 0, maximumDistance: 60, pressing: { pressing in
                            if pressing && !holdingMain { Haptics.selectionChanged() }
                            holdingMain = pressing
                        }, perform: {})
                        .accessibilityLabel("Hold to see Main")
                }
            }
            .padding(.horizontal, 14)
        }
    }
}

/// Lightweight 2-pane scrub preview for `AlbumCompareView`'s camera reel.
private struct AlbumCompareScrubOverlay: View {
    let album: Album?
    let store: ShotStore
    let scrubState: FilmstripScrubState
    let first: AlbumEdit
    let second: AlbumEdit
    let sideways: Bool

    private func cached(for shot: Shot, edit: AlbumEdit) -> UIImage? {
        if case .attempt(let tryID) = edit,
           let attempt = album?.tryNamed(tryID),
           let v = store.existingTryVersion(attempt.id, for: shot.id) {
            return store.cachedVersionPreview(shotID: shot.id, versionID: v.id,
                                              revision: v.revision, maxSide: 1280)
                ?? store.cachedVersionPreview(shotID: shot.id, versionID: v.id,
                                              revision: v.revision, maxSide: 360)
                ?? store.cachedImage(shot, .preview)
                ?? store.cachedImage(shot, .thumb)
        }
        return store.cachedImage(shot, .preview) ?? store.cachedImage(shot, .thumb)
    }

    var body: some View {
        if let id = scrubState.shotID, let shot = store.shot(id) {
            let layout = sideways
                ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 4))
            layout {
                pane(shot: shot, edit: first)
                pane(shot: shot, edit: second)
            }
            .padding(.horizontal, 4)
            .background(Color.black)
            .allowsHitTesting(false)
        }
    }

    private func pane(shot: Shot, edit: AlbumEdit) -> some View {
        ZStack {
            Color.black
            if let img = cached(for: shot, edit: edit) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(alignment: .topLeading) {
            Text(editName(edit, in: album))
                .font(.system(size: 11, weight: .bold))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(8)
        }
    }
}
