import QuartzCore
import SwiftUI

/// Non-`@Observable` imperative bookkeeping & lightweight performance telemetry for
/// `PhotoViewer`. Keeping gesture/frame/perf fields here prevents touch events, hidden-grid
/// callbacks, and `lastIndex` updates from invalidating `PhotoViewer.body` during swipes.
@MainActor
private final class ViewerTracker {
    var lastIndex = 0
    var screenFrame: CGRect = .zero
    /// The pager's size, to notice the screen turning.
    var pagerSize: CGSize = .zero
    /// The last user-settled photo id, preserved across rotation layout passes.
    var settledID: String?
    var isRotating = false
    var rotationGeneration = 0
    var dismissing = false
    var lastMultiTouch = Date.distantPast
    var pinchedDuringDrag = false
    var recentlyPinched: Bool { Date().timeIntervalSince(lastMultiTouch) < 0.6 }

    // Session perf metrics (logged on slow events and once when closing the viewer).
    private var swipes = 0
    private var cacheHits = 0
    private var cacheMisses = 0
    private var decodeCount = 0
    private var decodeTotalMs = 0.0
    private var decodeMaxMs = 0.0
    private var turnaroundCount = 0
    private var turnaroundTotalMs = 0.0
    private var turnaroundMaxMs = 0.0
    private var slowTurnarounds = 0

    func recordOpen(shotCount: Int, initialHit: Bool) {
        let mem = Diag.memoryFootprintMB().map { ", mem \($0) MB" } ?? ""
        Diag.log(.perf, "viewer open: \(shotCount) shots, initial preview \(initialHit ? "hit" : "miss")\(mem)")
    }

    func recordSwipe(shotID: UUID, cacheHit: Bool) {
        swipes += 1
        if cacheHit { cacheHits += 1 } else { cacheMisses += 1 }
        let start = CACurrentMediaTime()
        let shortID = String(shotID.uuidString.prefix(8))
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let ms = (CACurrentMediaTime() - start) * 1000
            self.turnaroundCount += 1
            self.turnaroundTotalMs += ms
            if ms > self.turnaroundMaxMs { self.turnaroundMaxMs = ms }
            if ms >= 25 {
                self.slowTurnarounds += 1
                Diag.log(.perf, String(format: "slow swipe %@: main turnaround %.1f ms (preview %@)",
                                       shortID, ms, cacheHit ? "hit" : "miss"))
            }
        }
    }

    func recordPreviewDecode(shotID: UUID, ms: Double) {
        decodeCount += 1
        decodeTotalMs += ms
        if ms > decodeMaxMs { decodeMaxMs = ms }
        if ms >= 50 {
            Diag.log(.perf, String(format: "slow viewer preview %@: %.1f ms", String(shotID.uuidString.prefix(8)), ms))
        }
    }

    func logSummary(shotCount: Int) {
        guard swipes > 0 || decodeCount > 0 else { return }
        let hitPct = swipes > 0 ? Int((Double(cacheHits) / Double(swipes) * 100).rounded()) : 0
        let avgDecode = decodeCount > 0 ? decodeTotalMs / Double(decodeCount) : 0
        let avgTurn = turnaroundCount > 0 ? turnaroundTotalMs / Double(turnaroundCount) : 0
        let mem = Diag.memoryFootprintMB().map { ", mem \($0) MB" } ?? ""
        Diag.log(.perf, String(format: "viewer session (%d shots): %d swipes, cache %d/%d (%d%%), decode avg %.1f / max %.1f ms, main avg %.1f / max %.1f ms (%d slow)%@",
                               shotCount, swipes, cacheHits, swipes, hitPct, avgDecode, decodeMaxMs, avgTurn, turnaroundMaxMs, slowTurnarounds, mem))
    }
}

/// Stable reference for `ShotPage` callbacks so `ShotPage` can conform to `Equatable` and
/// skip re-evaluating `body` / `ZoomableImageView.updateUIView` on unrelated viewer updates.
@MainActor
private final class ShotPageCallbacks {
    var onTap: () -> Void = {}
    var onZoom: (_ pageID: String, _ scale: CGFloat) -> Void = { _, _ in }
    var onTouches: (_ multiTouch: Bool) -> Void = { _ in }
    var onPreviewLoaded: (_ shotID: UUID, _ ms: Double) -> Void = { _, _ in }
}

/// Hashable key for `.task(id:)` image loading (avoids per-render String interpolation).
struct ShotImageKey: Hashable {
    let id: UUID
    let revision: Int
}

/// Isolated observable state for live filmstrip scrubbing. Kept out of `PhotoViewer.body`
/// so scrubbing through 200+ photos never re-evaluates the heavy 200-page `LazyHStack`
/// pager or tears down `ZoomableImageView` mid-flick — only the lightweight scrub overlay
/// updates at 120 fps, and the pager commits once when the scroll settles.
@MainActor
@Observable
final class FilmstripScrubState {
    var shotID: UUID? = nil
}

/// What the camera's thumbnail opens: the shot you just took, full screen, with every shot
/// in a filmstrip below it (Chromagraph's reel), newest on the right like Photos. Swipe
/// right (toward the left) or tap the filmstrip for older shots, swipe down to get back to
/// shooting. The grid button (bottom left) swaps in the whole library as its own screen.
/// Shots live in the app's own library (`ShotStore`); Export puts the rendered photo into
/// Photos.
struct PhotoViewer: View {
    let store: ShotStore
    let camera: CameraController

    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var selectedID: String?
    @State private var awaitingCapture: Bool
    @State private var chromeHidden = false
    @State private var dragY: CGFloat = 0
    @State private var editing: Shot?
    /// Full-screen multi-version comparison workspace for a photo.
    @State private var comparingVersions: Shot?
    /// Opens the editor to branch a brand-new persistent edit version without touching Main.
    @State private var editingNewVersion: Shot?
    /// Held sideways, Edit turns the screen upright before the editor opens over it.
    @State private var editPending = false
    /// The library grid fills the screen in place of the photo (its own screen, with a way
    /// straight back to the camera).
    @State private var showGrid = false
    @State private var showSettings = false
    @State private var showAlbumPicker = false
    @State private var confirmArchive = false
    /// The shot the trash button asked about (fixed when tapped, so paging meanwhile
    /// can't change what's deleted).
    @State private var confirmTrash: UUID?
    /// The photo was opened from the grid, so swiping down goes back to the grid.
    @State private var cameFromGrid = false
    @State private var shareURL: ShareItem?
    @State private var working = false
    @State private var banner: Banner?
    /// The photo on screen is zoomed in: drags pan it instead of dismissing the viewer.
    @State private var pageZoomed = false
    @GestureState private var dismissDragActive = false
    /// UI tests only: mirrors `tracker.pinchedDuringDrag` for `viewer.zoomProbe`.
    @State private var uiTestPinched = false
    /// UI tests: the last zoom report (scale @ whether it was for the selected page).
    @State private var zoomProbe = "none"
    @State private var flight: Flight?
    /// Zoomed in past 1.2×: Photos' Crop button (crop to what's on screen) shows.
    @State private var canZoomCrop = false
    @State private var zoomCropHandle = ZoomCropHandle()
    @State private var gridBridge = RollGridBridge()
    @State private var tracker = ViewerTracker()
    @State private var pageCallbacks = ShotPageCallbacks()
    /// A zoom-crop's piece of photo, shown until the shot's re-render arrives.
    @State private var pinned: PinnedCrop?
    /// Isolated live-scrub state for the bottom filmstrip (never read by `PhotoViewer.body`).
    @State private var scrubState = FilmstripScrubState()

    struct PinnedCrop: Equatable {
        let shot: UUID
        let revision: Int
        let image: UIImage

        static func == (lhs: PinnedCrop, rhs: PinnedCrop) -> Bool {
            lhs.shot == rhs.shot && lhs.revision == rhs.revision && lhs.image === rhs.image
        }
    }

    /// The closing photo on its way into its grid cell (like Photos).
    struct Flight {
        let image: UIImage
        let shot: UUID
        var frame: CGRect
    }

    private static let pendingID = ViewerSelection.pendingID

    struct Banner: Equatable {
        var text: String
        /// What its Undo button takes back (no button when nil).
        var undo: Undo? = nil
        let id = UUID()

        enum Undo: Equatable {
            /// Shots to bring back from the trash.
            case trash([UUID])
            /// A shot's crop (straighten, turns, flip) before it was cropped or reset.
            case crop(UUID, EditRecipe.Geometry)
        }
    }

    private let openEditorOnAppear: Bool
    @State private var didAutoOpenEditor = false

    init(store: ShotStore, camera: CameraController, initialShotID: UUID? = nil,
         openEditor: Bool = false, openGrid: Bool = false) {
        self.store = store
        self.camera = camera
        self.openEditorOnAppear = openEditor
        let waiting = initialShotID == nil && camera.capturesInFlight > 0
        _awaitingCapture = State(initialValue: waiting)
        _showGrid = State(initialValue: openGrid)
        _selectedID = State(initialValue: initialShotID?.uuidString
                            ?? (waiting ? Self.pendingID
                                : (camera.lastSavedShotID?.uuidString ?? store.shots.first?.id.uuidString)))
    }

    /// A shot is still saving: show its page ("Developing…") at once, over the camera's
    /// preview when it has arrived, never the previous photo meanwhile.
    private var showPending: Bool { awaitingCapture }
    /// The phone is held sideways (the viewer turns with it): each bar fits on one row.
    private var sideways: Bool { verticalSizeClass == .compact }
    private var selectedShot: Shot? { store.shot(forStringID: selectedID) }

    var body: some View {
        let currentShot = store.shot(forStringID: selectedID)
        ZStack {
            Color.black
                .opacity(1 - min(Double(dragY) / 400, 0.7))
                .ignoresSafeArea()
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { tracker.screenFrame = $0 }

            Group {
                if store.shots.isEmpty && !showPending {
                    ContentUnavailableView("No photos yet", systemImage: "camera",
                                           description: Text("Go take one."))
                } else {
                    ZStack {
                        pager(currentShot: currentShot)
                        ScrubPreviewOverlay(store: store, scrubState: scrubState)
                    }
                }
            }
            .offset(y: dragY)
            .scaleEffect(1 - min(dragY / 2400, 0.12))

            if !chromeHidden && dragY == 0 {
                VStack(spacing: 0) {
                    topBar(currentShot)
                    Spacer()
                    bottomBar(currentShot)
                }
                .transition(.opacity)
            }

            // Built once and kept behind the photo so it appears at once (rebuilding it each
            // time lagged, and opened it black or at the end). Isolated via `RollGridBridge`
            // and `.equatable()` so swiping through photos never re-evaluates `RollGrid.body`
            // or scrolls the hidden grid mid-swipe.
            RollGrid(store: store, camera: camera, bridge: gridBridge, visible: showGrid,
                     hiding: flight?.shot)
                .equatable()
                .background(Color.black.ignoresSafeArea())
                .opacity(showGrid ? 1 : 0)
                .allowsHitTesting(showGrid)
                .accessibilityHidden(!showGrid)
                .zIndex(1)

            if let flight {
                GeometryReader { geo in
                    let o = geo.frame(in: .global).origin
                    Image(uiImage: flight.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: flight.frame.width, height: flight.frame.height)
                        .clipped()
                        .position(x: flight.frame.midX - o.x, y: flight.frame.midY - o.y)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .zIndex(1.5)
            }

            if let banner {
                bannerView(banner)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                    .zIndex(2)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(chromeHidden && !showGrid)
        .confirmationDialog("Archive RAW Photo", isPresented: $confirmArchive, titleVisibility: .visible) {
            Button("Save to Photo Library") { archiveToPhotos() }
            Button("Save or Share Zip…") { archiveZip() }
        } message: {
            Text("Saves the original RAW file. A zip also includes the photo's grade, and Import Archive in Preferences brings it back.")
        }
        .overlay(alignment: .topLeading) { RollCountProbe(store: store).padding(.top, 2) }
        .overlay(alignment: .topTrailing) { zoomCropButton(currentShot) }
        .overlay(alignment: .topTrailing) {
            if TestHooks.isUITest {
                let sel = store.orderedShots.firstIndex { $0.id.uuidString == selectedID } ?? -1
                let state = "zoomed=\(pageZoomed ? 1 : 0) pinched=\(uiTestPinched ? 1 : 0) dragY=\(Int(dragY)) last=\(zoomProbe) sel=\(sel)"
                Text(state)
                    .font(.system(size: 6))
                    .foregroundStyle(.white.opacity(0.02))
                    .frame(width: 20, height: 8)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("viewer.zoomProbe")
                    .accessibilityLabel(state)
            }
        }
        .onAppear {
            configureBridges()
            tracker.settledID = selectedID
            let initialShot = store.shot(forStringID: selectedID)
            gridBridge.focus = initialShot?.id
            if let initialShot {
                let hit = store.cachedImage(initialShot, .preview) != nil
                tracker.recordOpen(shotCount: store.shots.count, initialHit: hit)
                if let oi = store.orderedIndex(initialShot.id) {
                    store.prefetchPreviews(around: oi, radius: 2)
                }
                if let si = store.shotIndex(initialShot.id) {
                    tracker.lastIndex = si
                }
            }
        }
        .onDisappear {
            store.cancelPrefetch()
            gridBridge.cancelPendingScroll()
            tracker.logSummary(shotCount: store.shots.count)
        }
        .task {
            reconcileSelection()
            if openEditorOnAppear, !didAutoOpenEditor, let shot = selectedShot {
                didAutoOpenEditor = true
                edit(shot)
            }
        }
        .onChange(of: store.membershipVersion) { _, _ in reconcileSelection() }
        .onChange(of: camera.capturesInFlight) { _, _ in reconcileSelection() }
        .onChange(of: camera.lastSavedShotID) { _, _ in reconcileSelection() }
        .onChange(of: pageZoomed) { _, zoomed in
            if zoomed, dragY != 0 { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragY = 0 } }
        }
        .onChange(of: dismissDragActive) { _, active in
            guard !active else { return }
            ViewerEventProbe.shared.add("g-")
            // Not the place to clear `pinchedDuringDrag`: SwiftUI can end and restart its
            // drag mid-pinch (when a finger joins or lifts). A new touch sequence clears it.
            if !tracker.dismissing, dragY != 0 {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragY = 0 }
            }
        }
        .onChange(of: selectedID) { _, id in
            if !tracker.isRotating {
                // Commit on the next tick so a synchronous scrollPosition glitch during a
                // rotation layout pass doesn't overwrite the photo we're turning on.
                DispatchQueue.main.async {
                    if !tracker.isRotating, selectedID == id { tracker.settledID = id }
                }
            }
            pageZoomed = false
            canZoomCrop = false
            if pinned != nil, pinned?.shot.uuidString != id { pinned = nil }
            tracker.pinchedDuringDrag = false
            if TestHooks.isUITest { uiTestPinched = false }
            if let id, let uuid = UUID(uuidString: id) {
                if let si = store.shotIndex(uuid) { tracker.lastIndex = si }
                if let shot = store.shot(uuid) {
                    let hit = store.cachedImage(shot, .preview) != nil
                    tracker.recordSwipe(shotID: uuid, cacheHit: hit)
                }
                if let oi = store.orderedIndex(uuid) {
                    store.prefetchPreviews(around: oi, radius: 2)
                }
                if !showGrid {
                    gridBridge.scheduleFocusScroll(to: uuid)
                }
            }
        }
        // One presentation per anchor view.
        .background {
            Color.clear
                .sheet(isPresented: $showSettings) {
                    SettingsView(camera: camera)
                        .presentationDetents([.large])
                        .presentationDragIndicator(.visible)
                }
            Color.clear
                .fullScreenCover(item: $editing, onDismiss: {
                    // Back on the photo: it turns with the phone again.
                    if ScreenOrientation.screen == .editor { ScreenOrientation.screen = .viewer }
                }) { shot in
                    EditorView(shot: shot, store: store, defaultGrade: camera.settings.savedDefaultGrade,
                               onSetDefault: { grade in
                                   camera.update {
                                       $0.defaultGrade = grade
                                       // Only a look the camera still offers (not a retired one).
                                       if grade.look == nil || Look.named(grade.look) != nil {
                                           $0.captureLook = grade.look
                                       }
                                   }
                               }) { message in
                        show(Banner(text: message))
                    }
                }
            Color.clear
                .sheet(item: $shareURL) { item in
                    ActivityView(items: item.urls)
                        .presentationDetents([.medium, .large])
                        .ignoresSafeArea()
                }
            Color.clear
                .sheet(isPresented: $showAlbumPicker) {
                    AlbumPickerSheet(count: 1, defaultFormat: camera.settings.exportFormat) { target, format in
                        export(to: target, format: format)
                    }
                    .presentationDetents([.medium, .large])
                }
            Color.clear
                .fullScreenCover(item: $comparingVersions) { shot in
                    VersionCompareView(shot: shot, store: store, camera: camera)
                }
            Color.clear
                .fullScreenCover(item: $editingNewVersion, onDismiss: {
                    if ScreenOrientation.screen == .editor { ScreenOrientation.screen = .viewer }
                }) { shot in
                    EditorView(shot: shot, store: store, defaultGrade: camera.settings.savedDefaultGrade,
                               initialRecipe: store.recipe(for: shot.id),
                               editBadge: "NEW VERSION", saveUnchanged: true,
                               onCommit: { created in
                                   store.addVersion(for: shot.id, recipe: created) != nil
                               },
                               onSetDefault: { grade in
                                   camera.update {
                                       $0.defaultGrade = grade
                                       if grade.look == nil || Look.named(grade.look) != nil {
                                           $0.captureLook = grade.look
                                       }
                                   }
                               }) { _ in
                        show(Banner(text: "New version saved"))
                    }
                }
        }
    }

    private func configureBridges() {
        gridBridge.onSelect = { shot in
            selectedID = shot.id.uuidString
            tracker.settledID = shot.id.uuidString
            cameFromGrid = true
            withAnimation(.easeOut(duration: 0.2)) { showGrid = false }
        }
        gridBridge.onCamera = {
            ViewerEventProbe.shared.add("C")
            dismiss()
        }
        pageCallbacks.onTap = { toggleChrome() }
        pageCallbacks.onZoom = { pageID, scale in
            if TestHooks.isUITest { zoomProbe = String(format: "%.2f@%d", scale, pageID == selectedID ? 1 : 0) }
            guard pageID == selectedID else { return }
            let zoomed = scale > 1.01
            if zoomed != pageZoomed { pageZoomed = zoomed }
            let crop = scale > 1.2
            if crop != canZoomCrop { withAnimation(.easeOut(duration: 0.2)) { canZoomCrop = crop } }
            if zoomed {
                tracker.pinchedDuringDrag = true
                if TestHooks.isUITest { uiTestPinched = true }
            }
        }
        pageCallbacks.onTouches = { multiTouch in
            // Two fingers anywhere in this touch sequence make it a
            // pinch: when they lift it must never count as a swipe-down.
            ViewerEventProbe.shared.add(multiTouch ? "t2" : "t1")
            if multiTouch {
                tracker.lastMultiTouch = Date()
                tracker.pinchedDuringDrag = true
                if TestHooks.isUITest { uiTestPinched = true }
                if dragY != 0 { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragY = 0 } }
            } else {
                // A new touch sequence (first finger down).
                tracker.pinchedDuringDrag = false
                if TestHooks.isUITest { uiTestPinched = false }
            }
        }
        pageCallbacks.onPreviewLoaded = { shotID, ms in
            tracker.recordPreviewDecode(shotID: shotID, ms: ms)
        }
    }

    // MARK: Pager

    private func pager(currentShot: Shot?) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 0) {
                    ForEach(store.orderedShots) { shot in
                        let id = shot.id.uuidString
                        ShotPage(shot: shot, store: store, isCurrent: id == selectedID,
                                 developing: store.developing.contains(shot.id),
                                 isStuck: store.stuckDeveloping.contains(shot.id),
                                 pinned: pinned?.shot == shot.id ? pinned : nil,
                                 cropHandle: zoomCropHandle,
                                 callbacks: pageCallbacks)
                            .equatable()
                            .containerRelativeFrame([.horizontal, .vertical])
                            .id(id)
                    }
                    // The shot being saved goes where it will land: newest, on the right.
                    if showPending {
                        PendingPage(image: camera.lastThumbnail)
                            .containerRelativeFrame([.horizontal, .vertical])
                            .contentShape(Rectangle())
                            .onTapGesture(perform: toggleChrome)
                            .id(Self.pendingID)
                    }
                }
                .scrollTargetLayout()
            }
            // Opens at the newest end (the right).
            .defaultScrollAnchor(.trailing)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: Binding<String?>(
                get: { selectedID },
                set: { id in
                    // Ignore spurious offset changes while a rotation is resizing every page.
                    guard !tracker.isRotating else { return }
                    selectedID = id
                }
            ))
            .ignoresSafeArea()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                // Turned sideways or upright: every page changed width, so land squarely on
                // the same photo (never between two, and never jumped by an intermediate offset).
                let turned = tracker.pagerSize != .zero && size != tracker.pagerSize
                tracker.pagerSize = size
                guard turned, let id = tracker.settledID ?? selectedID else { return }
                tracker.isRotating = true
                tracker.rotationGeneration &+= 1
                let gen = tracker.rotationGeneration
                DispatchQueue.main.async {
                    if selectedID != id { selectedID = id }
                    proxy.scrollTo(id)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        if tracker.rotationGeneration == gen { tracker.isRotating = false }
                    }
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 24, coordinateSpace: .global)
                    .updating($dismissDragActive) { v, active, _ in
                        // Only arm the cancel safety net on downward drags: flipping @GestureState
                        // on horizontal swipes invalidated `PhotoViewer.body` mid-swipe.
                        if !active, v.translation.height > 0, v.translation.height > abs(v.translation.width) * 1.4 {
                            active = true
                        }
                    }
                    .onChanged { v in
                        // Zoomed in (or pinching), a drag pans the photo; it never dismisses.
                        guard !pageZoomed, !tracker.pinchedDuringDrag, !tracker.recentlyPinched else { return }
                        if v.translation.height > 0, v.translation.height > abs(v.translation.width) * 1.4 {
                            if dragY == 0 {
                                ViewerEventProbe.shared.add("d")
                                // If returning to the grid, make sure its cell frame is ready before release.
                                if cameFromGrid { gridBridge.flushFocusScroll(to: currentShot?.id) }
                            }
                            dragY = v.translation.height
                        }
                    }
                    .onEnded { v in
                        ViewerEventProbe.shared.add("e\(tracker.pinchedDuringDrag ? 1 : 0)\(pageZoomed ? 1 : 0)y\(Int(dragY))")
                        if pageZoomed || tracker.pinchedDuringDrag || tracker.recentlyPinched {
                            if dragY != 0 { withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragY = 0 } }
                            return
                        }
                        if dragY > 130 || v.predictedEndTranslation.height > 420 && dragY > 40 {
                            if cameFromGrid {
                                cameFromGrid = false
                                returnToGrid()
                            } else {
                                tracker.dismissing = true
                                ViewerEventProbe.shared.add("X")
                                dismiss()
                            }
                        } else if dragY != 0 {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragY = 0 }
                        }
                    }
            )
        }
    }

    /// Brings the grid back with the photo flying from where it is on screen into its cell,
    /// like Photos. The grid is scrolled to it (`gridBridge`); without a cached image or a
    /// known cell it just fades in.
    private func returnToGrid() {
        let shot = selectedShot
        gridBridge.flushFocusScroll(to: shot?.id)
        let drag = dragY
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { dragY = 0 }
        withAnimation(.easeOut(duration: 0.22)) { showGrid = true }
        let scr = tracker.screenFrame
        guard let shot,
              let image = store.cachedImage(shot, .preview) ?? store.cachedImage(shot, .thumb),
              scr.width > 0, image.size.width > 0,
              let initialTarget = gridBridge.frame(for: shot.id), initialTarget.width > 0 else { return }
        // Where the photo is now: fitted to the screen, then the drag's offset and shrink
        // (`.offset(y:)` then `.scaleEffect` about the screen's centre).
        let k = min(scr.width / image.size.width, scr.height / image.size.height)
        let fit = CGRect(x: scr.midX - image.size.width * k / 2, y: scr.midY - image.size.height * k / 2,
                         width: image.size.width * k, height: image.size.height * k)
        let s = 1 - min(drag / 2400, 0.12)
        let from = CGRect(x: scr.midX + s * (fit.minX - scr.midX), y: scr.midY + s * (fit.minY + drag - scr.midY),
                          width: fit.width * s, height: fit.height * s)
        flight = Flight(image: image, shot: shot.id, frame: from)
        // The cell's frame settles after this layout pass.
        DispatchQueue.main.async {
            guard flight?.shot == shot.id else { return }
            let to = gridBridge.frame(for: shot.id) ?? initialTarget
            withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                flight?.frame = to
            } completion: {
                if flight?.shot == shot.id { flight = nil }
            }
        }
    }

    /// Branches a new persistent edit version of `shot` directly from the roll, turning the
    /// screen upright first when held sideways (just like `edit(_:)`).
    private func editNewVersion(_ shot: Shot) {
        guard editing == nil, editingNewVersion == nil, !editPending else { return }
        let turnFirst = ScreenOrientation.isSideways
        ScreenOrientation.screen = .editor
        guard turnFirst else {
            editingNewVersion = shot
            return
        }
        editPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + ScreenOrientation.turnUpright) {
            editPending = false
            guard ScreenOrientation.screen == .editor else { return }
            editingNewVersion = shot
        }
    }

    /// iOS 17 Photos' Crop button over a zoomed-in photo: crop to exactly what's on screen.
    @ViewBuilder
    private func zoomCropButton(_ shot: Shot?) -> some View {
        if canZoomCrop, dragY == 0, !showGrid, let shot, !store.developing.contains(shot.id) {
            Button { zoomCrop() } label: {
                Label("Crop", systemImage: "crop")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(.ultraThinMaterial, in: Capsule())
                    .environment(\.colorScheme, .dark)
                    .frame(minHeight: 44)
            }
            .buttonStyle(PressScaleStyle(scale: 0.94))
            .padding(.trailing, 14)
            // Under the top bar and its info line when they show.
            .padding(.top, chromeHidden ? 8 : (sideways ? 64 : 108))
            .transition(.opacity)
            .accessibilityIdentifier("viewer.zoomCrop")
            .accessibilityLabel("Crop to what's on screen")
        }
    }

    /// Crops the grade to the visible region (composed with any crop it has), saved like any
    /// edit; the message's Undo, or ⋯ → Reset Crop, takes it back. The photo flies back to
    /// fit as the new crop.
    private func zoomCrop() {
        guard let shot = selectedShot, !awaitingFirstSettle(shot),
              let view = zoomCropHandle.view, let shown = view.cropToVisible() else { return }
        var recipe = store.recipe(for: shot.id)
        let geometry = recipe.geometry
        let before = recipe.crop
        recipe.crop = CropGeometry.composed(before, region: shown.region)
        pinned = PinnedCrop(shot: shot.id, revision: shot.revision, image: shown.image)
        withAnimation(.easeOut(duration: 0.2)) { canZoomCrop = false }
        Haptics.impact(.light)
        if store.setRecipe(recipe, for: shot.id) {
            Diag.log(.viewer, "zoom crop \(shot.id.uuidString.prefix(8)): \(before) → \(recipe.crop)")
            show(Banner(text: "Cropped", undo: .crop(shot.id, geometry)), seconds: 4)
        } else {
            pinned = nil
            show(Banner(text: "Couldn't save the crop. Is the phone's storage full?"), seconds: 4)
        }
    }

    private func toggleChrome() {
        withAnimation(.easeOut(duration: 0.2)) { chromeHidden.toggle() }
    }

    /// Keep the viewer pointed at the right photo while a just-taken shot finishes saving,
    /// and on the neighbour after one is trashed.
    private func reconcileSelection() {
        let next = ViewerSelection.reconcile(
            .init(awaitingCapture: awaitingCapture, selectedID: selectedID),
            capturesInFlight: camera.capturesInFlight,
            lastSavedAssetID: camera.lastSavedShotID?.uuidString,
            assetIDs: store.shots.map(\.id.uuidString),
            lastIndex: tracker.lastIndex)
        if next.awaitingCapture != awaitingCapture { awaitingCapture = next.awaitingCapture }
        if next.selectedID != selectedID {
            selectedID = next.selectedID
            tracker.settledID = next.selectedID
        }
    }

    // MARK: Chrome

    private func topBar(_ shot: Shot?) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                circleButton("camera", id: "viewer.close") {
                    ViewerEventProbe.shared.add("C")
                    dismiss()
                }
                circleButton(working ? "hourglass" : "square.and.arrow.up", id: "viewer.share") { share() }
                    .disabled(shot == nil || working)
                Spacer(minLength: 0)
                if sideways {
                    // Sideways there's room for the photo's details between the buttons.
                    infoLine(shot).frame(maxWidth: 440)
                    Spacer(minLength: 0)
                }
                LiveFavoriteButton(store: store, scrubState: scrubState, fallbackShot: shot) { target in
                    Haptics.impact(.light)
                    store.setFavorite(!target.favorite, for: [target.id])
                    show(Banner(text: target.favorite ? "Removed from Favorites" : "Added to Favorites — and kept"))
                }
                moreMenu(shot)
                LiveKeepButton(store: store, scrubState: scrubState, fallbackShot: shot) { target in
                    Haptics.impact(.light)
                    store.setKeep(!target.keep, for: [target.id])
                    show(Banner(text: target.keep ? "No longer kept" : "Kept — never moved to the Trash"))
                }
                circleButton("trash", id: "viewer.delete") {
                    Haptics.impact(.light)
                    confirmTrash = shot?.id
                }
                // Its own anchor (one presentation per view).
                .confirmationDialog("Delete this photo?",
                                    isPresented: Binding(get: { confirmTrash != nil },
                                                         set: { if !$0 { confirmTrash = nil } }),
                                    titleVisibility: .visible) {
                    Button("Move to Trash", role: .destructive) {
                        if let id = confirmTrash { trash(id) }
                    }
                } message: {
                    Text("It moves to the Trash (in the grid), where you can put it back for 30 days.")
                }
                    .disabled(shot == nil)
            }
            if !sideways { infoLine(shot) }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, sideways ? 4 : 6)
        .padding(.bottom, sideways ? 10 : 14)
        .background(
            LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
    }

    @ViewBuilder
    private func infoLine(_ shot: Shot?) -> some View {
        if shot != nil {
            LiveInfoLine(store: store, scrubState: scrubState, fallbackShot: shot)
        } else if selectedID == Self.pendingID {
            Text("Saving…").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
        }
    }

    /// Upright: grid · (Versions + Edit) · (Album + Export) above the filmstrip. Sideways:
    /// one row, with the filmstrip between grid and the action cluster, so more of the photo shows.
    private func bottomBar(_ shot: Shot?) -> some View {
        Group {
            if sideways {
                HStack(spacing: 10) {
                    circleButton("square.grid.2x2", id: "viewer.grid") { returnToGrid() }
                    Filmstrip(store: store, selectedID: $selectedID, scrubState: scrubState)
                        .frame(height: 54)
                    versionsButton(shot)
                    editButton(shot)
                    albumButton(shot)
                    exportButton(shot)
                }
                .padding(.horizontal, 16)
            } else {
                VStack(spacing: 10) {
                    HStack(spacing: 0) {
                        circleButton("square.grid.2x2", id: "viewer.grid") { returnToGrid() }
                        Spacer(minLength: 8)
                        HStack(spacing: 8) {
                            versionsButton(shot)
                            editButton(shot)
                        }
                        Spacer(minLength: 8)
                        HStack(spacing: 8) {
                            albumButton(shot)
                            exportButton(shot)
                        }
                    }
                    .padding(.horizontal, 18)
                    Filmstrip(store: store, selectedID: $selectedID, scrubState: scrubState)
                        .frame(height: 54)
                }
            }
        }
        .padding(.bottom, sideways ? 2 : 6)
        .padding(.top, sideways ? 14 : 30)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
    }

    /// 1-tap Versions & Compare right beside Edit; glows tan with the count once a photo has
    /// multiple edits. Hold to branch a new edit straight into the editor.
    /// Isolated to read `scrubState.shotID` live so version counts update while scrolling the reel.
    private func versionsButton(_ shot: Shot?) -> some View {
        LiveVersionsButton(
            store: store,
            scrubState: scrubState,
            fallbackShot: shot,
            working: working,
            editPending: editPending,
            awaitingFirstSettle: awaitingFirstSettle,
            onCompare: { target in
                Haptics.selectionChanged()
                comparingVersions = target
            },
            onNewVersion: { target in
                editNewVersion(target)
            }
        )
    }

    /// 1-tap Save to Album (new or existing Photos album, with HEIF/JPEG toggle).
    private func albumButton(_ shot: Shot?) -> some View {
        Button {
            Haptics.selectionChanged()
            showAlbumPicker = true
        } label: {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle(scale: 0.94))
        .disabled(shot == nil || working)
        .accessibilityIdentifier("viewer.exportAlbum")
        .accessibilityLabel("Save to a Photos album")
    }

    private func editButton(_ shot: Shot?) -> some View {
        Button {
            if let shot { edit(shot) }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 52, height: 44)
                .background(.ultraThinMaterial, in: Capsule())
        }
        .buttonStyle(PressScaleStyle(scale: 0.94))
        // Not while its first develop is settling the grade (the editor would start
        // from, and save, an unsettled one), nor while the screen turns upright for it.
        .disabled(shot == nil || shot.map(awaitingFirstSettle) == true || editPending)
        .accessibilityIdentifier("viewer.edit")
    }

    private func exportButton(_ shot: Shot?) -> some View {
        Button { export() } label: {
            ZStack {
                Circle().fill(Color.tan)
                if working {
                    ProgressView().tint(.black)
                } else {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.black)
                }
            }
            .frame(width: 44, height: 44)
        }
        .buttonStyle(PressScaleStyle(scale: 0.94))
        .contextMenu {
            Button { export() } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
            Button { export(format: .jpeg) } label: { Label("Save as JPEG", systemImage: "doc.richtext") }
            Button { showAlbumPicker = true } label: { Label("Save to Photos Album…", systemImage: "photo.on.rectangle.angled") }
        }
        .disabled(shot == nil || working)
        .accessibilityIdentifier("viewer.export")
    }

    /// Opens the editor, which is always upright: held sideways, the screen turns upright
    /// first, then the editor slides up (never laid out sideways, never turning under you).
    private func edit(_ shot: Shot) {
        guard editing == nil, !editPending else { return }
        let turnFirst = ScreenOrientation.isSideways
        ScreenOrientation.screen = .editor
        guard turnFirst else {
            editing = shot
            return
        }
        editPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + ScreenOrientation.turnUpright) {
            editPending = false
            // Not if the viewer closed meanwhile.
            guard ScreenOrientation.screen == .editor else { return }
            // Also abort (and re-allow landscape) if the user navigated away, opened
            // another sheet, or trashed the photo while the screen was turning upright.
            guard !showGrid, !showSettings, shareURL == nil,
                  selectedID == shot.id.uuidString,
                  let current = store.shot(shot.id) else {
                ScreenOrientation.screen = .viewer
                return
            }
            editing = current
        }
    }

    /// A RAW shot whose first develop hasn't settled its grade yet (the editor would start
    /// from, and save, an unsettled one). Other queued renders don't block editing.
    private func awaitingFirstSettle(_ shot: Shot) -> Bool {
        shot.isRAW && store.developing.contains(shot.id) && !store.stuckDeveloping.contains(shot.id)
            && !(store.cachedRecipe(for: shot.id) ?? store.recipe(for: shot.id)).rawInitialized
    }

    /// One photo's extras, as in the grid's Select menu: copy/paste its grade, archive its RAW.
    private func moreMenu(_ shot: Shot?) -> some View {
        Menu {
            Button {
                guard let shot else { return }
                EditClipboard.recipe = store.recipe(for: shot.id)
                show(Banner(text: "Grade copied"))
            } label: { Label("Copy Grade", systemImage: "doc.on.doc") }
            .accessibilityIdentifier("viewer.copyGrade")
            // Only once a develop is actually stuck: on a healthy one this would abandon it.
            if let shot, store.stuckDeveloping.contains(shot.id) {
                Button {
                    store.recoverStuckDevelop(shot.id, retryWithoutML: true)
                    show(Banner(text: "Retrying without ML…"))
                } label: { Label("Retry Develop (Fast)", systemImage: "arrow.clockwise") }
                .accessibilityIdentifier("viewer.recoverDevelop")
            }
            Button { pasteGrade() } label: { Label("Paste Grade", systemImage: "doc.on.clipboard") }
                .accessibilityIdentifier("viewer.pasteGrade")
            // Only when there's something to reset: cropped, straightened, turned or flipped.
            if let shot, !store.recipe(for: shot.id).isGeometryIdentity {
                Button { resetCrop(shot) } label: { Label("Reset Crop", systemImage: "crop") }
                    .accessibilityIdentifier("viewer.resetCrop")
            }
            Divider()
            Button { confirmArchive = true } label: { Label("Archive RAW…", systemImage: "archivebox") }
                .accessibilityIdentifier("viewer.archive")
            Divider()
            Button { showSettings = true } label: { Label("Preferences…", systemImage: "gearshape") }
                .accessibilityIdentifier("viewer.settings")
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(shot == nil || working)
        .accessibilityIdentifier("viewer.more")
        .accessibilityLabel("More")
    }

    private func circleButton(_ symbol: String, id: String, tint: Color = .white,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // No symbol content transition: it waited for an animation, so a tapped heart or
            // Keep didn't redraw until something else (a swipe) re-rendered the bar.
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .animation(.easeOut(duration: 0.15), value: symbol)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityIdentifier(id)
    }

    private func bannerView(_ b: Banner) -> some View {
        HStack(spacing: 12) {
            Text(b.text)
                .font(.system(size: 13, weight: .semibold))
                .multilineTextAlignment(.center)
            if let undo = b.undo {
                Button("Undo") { takeBack(undo) }
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color.tan)
                .accessibilityIdentifier("viewer.undo")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .environment(\.colorScheme, .dark)
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.top, sideways ? 66 : 110)
    }

    // MARK: Actions

    private func trash(_ id: UUID) {
        Haptics.impact(.light)
        // Remove from the roll immediately so the user can keep swiping/working;
        // post "Deleted" once the background trash write completes.
        store.moveToTrashAsync([id]) {
            show(Banner(text: "Deleted", undo: .trash([id])), seconds: 4)
        }
    }

    /// The banner's Undo.
    private func takeBack(_ undo: Banner.Undo) {
        withAnimation { banner = nil }
        switch undo {
        case .trash(let ids):
            store.restoreAsync(ids)
            if let first = ids.first {
                selectedID = first.uuidString
                tracker.settledID = first.uuidString
            }
        case .crop(let id, let geometry):
            guard store.shot(id) != nil else { return }
            if selectedID != id.uuidString {
                selectedID = id.uuidString
                tracker.settledID = id.uuidString
            }
            setGeometry(geometry, for: id)
        }
    }

    /// The whole photo again (crop, straighten, quarter turns and flip undone), grade kept,
    /// with Undo. Edit → Crop → Reset does the same in the editor.
    private func resetCrop(_ shot: Shot) {
        guard !awaitingFirstSettle(shot) else {
            show(Banner(text: "Still developing — try again in a moment"))
            return
        }
        let before = store.recipe(for: shot.id).geometry
        guard setGeometry(.original, for: shot.id) else { return }
        Haptics.impact(.medium)
        show(Banner(text: "Crop reset", undo: .crop(shot.id, before)), seconds: 4)
    }

    /// Saves a shot's crop, leaving the rest of its grade as it is now.
    @discardableResult
    private func setGeometry(_ geometry: EditRecipe.Geometry, for id: UUID) -> Bool {
        var recipe = store.recipe(for: id)
        guard recipe.geometry != geometry else { return false }
        recipe.geometry = geometry
        // A zoom-crop's piece of photo mustn't stay on screen over the new shape.
        if pinned?.shot == id { pinned = nil }
        guard store.setRecipe(recipe, for: id) else {
            show(Banner(text: "Couldn't save the crop. Is the phone's storage full?"), seconds: 4)
            return false
        }
        Diag.log(.viewer, "crop \(id.uuidString.prefix(8)) → \(geometry.crop), \(geometry.quarterTurns) turns")
        return true
    }

    private func pasteGrade() {
        guard let shot = selectedShot else { return }
        guard let copied = EditClipboard.recipe else {
            show(Banner(text: "Copy a grade first: ⋯ → Copy Grade on another photo"), seconds: 3)
            return
        }
        // As with the editor: not until the first develop has settled the grade.
        guard !awaitingFirstSettle(shot) else {
            show(Banner(text: "Still developing — try again in a moment"))
            return
        }
        Haptics.impact(.light)
        if store.setRecipe(copied.look(appliedTo: store.recipe(for: shot.id)), for: shot.id) {
            show(Banner(text: "Grade pasted"))
        }
    }

    private func archiveToPhotos() {
        guard let shot = selectedShot else { return }
        working = true
        Task {
            do {
                _ = try await ShotArchive.archiveToPhotos([shot], store: store)
                show(Banner(text: "RAW photo added to Photos"))
            } catch {
                show(Banner(text: "Couldn't archive: \(error.localizedDescription)"), seconds: 5)
            }
            working = false
        }
    }

    private func archiveZip() {
        guard let shot = selectedShot else { return }
        working = true
        Task {
            do {
                shareURL = ShareItem(url: try await ShotArchive.makeZip([shot], store: store))
            } catch {
                show(Banner(text: "Couldn't make the zip: \(error.localizedDescription)"), seconds: 5)
            }
            working = false
        }
    }

    private func export(to album: PhotoLibrary.AlbumTarget? = nil, format: ShotExportFormat? = nil) {
        guard !working, let shot = selectedShot else { return }
        var options = ShotExporter.Options(camera.settings)
        if let format { options.format = format }
        working = true
        Task {
            do {
                try await ShotExporter.exportToPhotos([shot], store: store, options: options, album: album)
                Haptics.success()
                let dest = album.map { "“\($0.title)”" } ?? "Photos"
                show(Banner(text: "Saved to \(dest)"))
            } catch {
                show(Banner(text: "Couldn't save to Photos: \(error.localizedDescription)"), seconds: 5)
            }
            working = false
        }
    }

    private func share() {
        guard !working, let shot = selectedShot else { return }
        working = true
        Task {
            let urls = await ShotExporter.shareFiles([shot], store: store, options: .init(camera.settings))
            working = false
            if !urls.isEmpty {
                shareURL = ShareItem(urls: urls)
            } else {
                show(Banner(text: "Couldn't prepare photo to share"), seconds: 3)
            }
        }
    }

    private func show(_ b: Banner, seconds: Double = 1.8) {
        Diag.log(.viewer, "banner: \(b.text)")
        // UI tests wait for the app to go idle before looking: give them time to see it.
        let seconds = TestHooks.isUITest ? max(seconds, 6) : seconds
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { banner = b }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if banner?.id == b.id { withAnimation(.easeOut(duration: 0.25)) { banner = nil } }
        }
    }
}

struct ShareItem: Identifiable {
    let urls: [URL]
    let id = UUID()
    init(url: URL) { urls = [url] }
    init(urls: [URL]) { self.urls = urls }
}

// MARK: - Filmstrip

/// Isolated top-bar Favorite button that follows live filmstrip scrubbing at 120 fps without
/// re-evaluating `PhotoViewer.body` or the 200-page pager.
private struct LiveFavoriteButton: View {
    let store: ShotStore
    let scrubState: FilmstripScrubState
    let fallbackShot: Shot?
    let action: (Shot) -> Void

    var body: some View {
        let shot = scrubState.shotID.flatMap { store.shot($0) } ?? fallbackShot
        let isFav = shot?.favorite == true
        Button {
            if let shot { action(shot) }
        } label: {
            Image(systemName: isFav ? "heart.fill" : "heart")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isFav ? Color.tan : .white)
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .frame(width: 44, height: 44)
        }
        .buttonStyle(PressScaleStyle())
        .disabled(shot == nil)
        .accessibilityIdentifier("viewer.favorite")
        .accessibilityLabel(isFav ? "Unfavorite" : "Favorite")
    }
}

/// Isolated top-bar Keep button that follows live filmstrip scrubbing without touching the pager.
private struct LiveKeepButton: View {
    let store: ShotStore
    let scrubState: FilmstripScrubState
    let fallbackShot: Shot?
    let action: (Shot) -> Void

    var body: some View {
        let shot = scrubState.shotID.flatMap { store.shot($0) } ?? fallbackShot
        let isKept = shot?.keep == true
        Button {
            if let shot { action(shot) }
        } label: {
            Image(systemName: isKept ? "bookmark.fill" : "bookmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isKept ? Color.tan : .white)
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .frame(width: 44, height: 44)
        }
        .buttonStyle(PressScaleStyle())
        .disabled(shot == nil)
        .accessibilityIdentifier("viewer.keep")
    }
}

/// Isolated bottom-bar Versions button that follows live filmstrip scrubbing without touching the pager.
private struct LiveVersionsButton: View {
    let store: ShotStore
    let scrubState: FilmstripScrubState
    let fallbackShot: Shot?
    let working: Bool
    let editPending: Bool
    let awaitingFirstSettle: (Shot) -> Bool
    let onCompare: (Shot) -> Void
    let onNewVersion: (Shot) -> Void

    var body: some View {
        let shot = scrubState.shotID.flatMap { store.shot($0) } ?? fallbackShot
        let extra = shot.flatMap { store.versionCounts[$0.id] } ?? 0
        Button {
            if let shot { onCompare(shot) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.on.square")
                    .font(.system(size: 16, weight: .semibold))
                if extra > 0 {
                    Text("\(extra + 1)")
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                }
            }
            .foregroundStyle(extra > 0 ? Color.tan : .white)
            .padding(.horizontal, extra > 0 ? 11 : 0)
            .frame(minWidth: 44, minHeight: 44, maxHeight: 44)
            .background(.ultraThinMaterial, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleStyle(scale: 0.94))
        .contextMenu {
            if let shot {
                Button { onCompare(shot) } label: {
                    Label(extra > 0 ? "Compare \(extra + 1) Edits" : "Versions & Compare", systemImage: "square.on.square")
                }
                Button { onNewVersion(shot) } label: {
                    Label("New Edit Version", systemImage: "plus.square.on.square")
                }
                .disabled(awaitingFirstSettle(shot) || editPending)
            }
        }
        .disabled(shot == nil || working)
        .accessibilityIdentifier("viewer.versions")
        .accessibilityLabel(extra > 0 ? "Compare \(extra + 1) edit versions" : "Edit versions and compare")
    }
}

/// Isolated viewer info bar that follows live filmstrip scrubbing without re-evaluating
/// `PhotoViewer.body` or the heavy 200-page pager.
struct LiveInfoLine: View {
    let store: ShotStore
    let scrubState: FilmstripScrubState
    let fallbackShot: Shot?

    var body: some View {
        if let shot = scrubState.shotID.flatMap({ store.shot($0) }) ?? fallbackShot {
            HStack(spacing: 8) {
                Text(shot.badge)
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                    .accessibilityIdentifier("viewer.info.badge")
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(shot.captured, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                        if let zoom = shot.groupZoom {
                            Text("· \(LensZoom.label(zoom))× of all")
                                .accessibilityIdentifier("viewer.info.lens")
                        }
                        if let look = Look.displayName((store.cachedRecipe(for: shot.id) ?? store.recipe(for: shot.id)).look) {
                            Text("· \(look)").foregroundStyle(Color.tan)
                                .accessibilityIdentifier("viewer.info.look")
                        }
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    if !shot.exposureLine.isEmpty || shot.exposureNote.clipped != nil || shot.exposureNote.dark {
                        HStack(spacing: 6) {
                            if !shot.exposureLine.isEmpty {
                                Text(shot.exposureLine).foregroundStyle(.secondary)
                            }
                            if let clipped = shot.exposureNote.clipped {
                                Label(clipped, systemImage: "arrowtriangle.up.fill")
                                    .foregroundStyle(Color(red: 1, green: 0.4, blue: 0.35))
                                    .accessibilityIdentifier("viewer.info.clipped")
                            }
                            if shot.exposureNote.dark {
                                Label("dark", systemImage: "arrowtriangle.down.fill")
                                    .foregroundStyle(Color(red: 0.45, green: 0.65, blue: 1))
                                    .accessibilityIdentifier("viewer.info.dark")
                            }
                        }
                        .font(.system(size: 10))
                        .labelStyle(TightLabel())
                        .lineLimit(1)
                    }
                }
                Spacer()
                if shot.favorite {
                    Label("Favorite", systemImage: "heart.fill")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.tan)
                        .accessibilityIdentifier("viewer.info.favorite")
                } else if shot.keep {
                    Label("Kept", systemImage: "bookmark.fill")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.tan)
                } else if let days = ShotRetention.daysLeft(shot, now: Date()) {
                    Text(days == 1 ? "1 day left" : "\(days) days left")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
            .accessibilityIdentifier("viewer.info")
        }
    }
}

/// Lightweight full-screen preview shown only while actively scrubbing the bottom filmstrip.
/// Uses the exact same full-screen `.ignoresSafeArea()` bounds as `ZoomableImageView` so
/// handing off on release never shifts scale or position.
private struct ScrubPreviewOverlay: View {
    let store: ShotStore
    let scrubState: FilmstripScrubState

    @State private var upgradedID: UUID?
    @State private var upgradedImage: UIImage?

    var body: some View {
        if let id = scrubState.shotID, let shot = store.shot(id) {
            let shown: UIImage? = (upgradedID == id ? upgradedImage : nil)
                ?? store.cachedImage(shot, .preview)
                ?? store.cachedImage(shot, .thumb)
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
            .task(id: id) {
                upgradedID = nil
                upgradedImage = nil
                if store.cachedImage(shot, .preview) != nil { return }
                if store.cachedImage(shot, .thumb) == nil,
                   let thumb = await store.image(shot, .thumb),
                   !Task.isCancelled, scrubState.shotID == id {
                    upgradedID = id
                    upgradedImage = thumb
                }
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled, scrubState.shotID == id else { return }
                if let loaded = await store.image(shot, .preview), !Task.isCancelled, scrubState.shotID == id {
                    upgradedID = id
                    upgradedImage = loaded
                }
            }
        }
    }
}

/// Native UIKit `UICollectionView` centered square filmstrip scrubber:
/// - Every thumbnail is a fixed 42×42 square (`pitch = 46pt`) laid out with exact flow
///   geometry so `contentOffset.x == i * 46` places item `i` dead-center inside the
///   stationary white frame with 0.00px drift.
/// - `scrollViewWillEndDragging` snaps every flick/release to exact `round(x / 46) * 46`.
/// - `scrollViewDidScroll` emits the exact centered shot at 120 fps via `scrubState` with
///   zero SwiftUI view invalidations on the cells or the 200-page pager.
/// - Reusable across the main camera roll (`PhotoViewer`), albums & tries (`AlbumView`), and
///   side-by-side compare (`AlbumCompareView`).
struct Filmstrip: View {
    let store: ShotStore
    let shots: [Shot]
    let membershipKey: Int
    @Binding var selectedID: String?
    let scrubState: FilmstripScrubState
    var attempt: AlbumTry? = nil
    var tick: Int = 0
    var showFavoriteBadge: Bool = true
    var cellAccessibilityID: String = "viewer.filmstrip.cell"

    static let cellSide: CGFloat = 42
    static let spacing: CGFloat = 4
    static let pitch: CGFloat = cellSide + spacing

    /// Convenience initializer for the main camera roll (`store.orderedShots`).
    init(store: ShotStore, selectedID: Binding<String?>, scrubState: FilmstripScrubState) {
        self.store = store
        self.shots = store.orderedShots
        self.membershipKey = store.membershipVersion
        self._selectedID = selectedID
        self.scrubState = scrubState
    }

    /// General initializer for any shot list (e.g. an Album or Album Try).
    init(store: ShotStore, shots: [Shot], selectedID: Binding<String?>,
         scrubState: FilmstripScrubState, attempt: AlbumTry? = nil, tick: Int = 0,
         showFavoriteBadge: Bool = true, cellAccessibilityID: String = "viewer.filmstrip.cell") {
        self.store = store
        self.shots = shots
        var hasher = Hasher()
        hasher.combine(shots.count)
        for s in shots { hasher.combine(s.id) }
        self.membershipKey = hasher.finalize()
        self._selectedID = selectedID
        self.scrubState = scrubState
        self.attempt = attempt
        self.tick = tick
        self.showFavoriteBadge = showFavoriteBadge
        self.cellAccessibilityID = cellAccessibilityID
    }

    var body: some View {
        ZStack {
            FilmstripCollectionRepresentable(
                store: store,
                shots: shots,
                membershipVersion: membershipKey,
                selectedID: $selectedID,
                scrubState: scrubState,
                attempt: attempt,
                tick: tick,
                showFavoriteBadge: showFavoriteBadge,
                cellAccessibilityID: cellAccessibilityID)

            // Stationary centered white selection border — exact 42×42 square frame.
            if !shots.isEmpty {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(Color.white, lineWidth: 2)
                    .frame(width: Self.cellSide + 2, height: Self.cellSide + 2)
                    .shadow(color: .black.opacity(0.6), radius: 3)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct FilmstripCollectionRepresentable: UIViewRepresentable {
    let store: ShotStore
    let shots: [Shot]
    let membershipVersion: Int
    @Binding var selectedID: String?
    let scrubState: FilmstripScrubState
    let attempt: AlbumTry?
    let tick: Int
    let showFavoriteBadge: Bool
    let cellAccessibilityID: String

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> FilmstripCollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = CGSize(width: Filmstrip.cellSide, height: Filmstrip.cellSide)
        layout.minimumLineSpacing = Filmstrip.spacing
        layout.minimumInteritemSpacing = 0

        let cv = FilmstripCollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.showsHorizontalScrollIndicator = false
        cv.showsVerticalScrollIndicator = false
        cv.contentInsetAdjustmentBehavior = .never
        cv.alwaysBounceHorizontal = true
        cv.decelerationRate = .normal
        cv.dataSource = context.coordinator
        cv.delegate = context.coordinator
        cv.register(FilmstripThumbnailCell.self, forCellWithReuseIdentifier: FilmstripThumbnailCell.reuseID)
        cv.onWidthChanged = { [weak coord = context.coordinator] view in
            coord?.handleWidthChange(view)
        }
        context.coordinator.collectionView = cv
        return cv
    }

    func updateUIView(_ cv: FilmstripCollectionView, context: Context) {
        let c = context.coordinator
        c.parent = self
        c.syncDataAndSelection(in: cv)
    }

    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        var parent: FilmstripCollectionRepresentable
        weak var collectionView: FilmstripCollectionView?

        private var shots: [Shot] = []
        private var indexByID: [UUID: Int] = [:]
        private var lastMembershipVersion = Int.min
        private var lastSyncedSelectedID: String?
        private var didInitialPosition = false
        private var isUserScrolling = false
        private var lastLiveIndex: Int?

        init(parent: FilmstripCollectionRepresentable) {
            self.parent = parent
            self.shots = parent.shots
            super.init()
            rebuildIndex()
        }

        private func rebuildIndex() {
            var map: [UUID: Int] = Dictionary(minimumCapacity: shots.count)
            for (i, s) in shots.enumerated() { map[s.id] = i }
            indexByID = map
        }

        private func index(for idString: String?) -> Int? {
            guard let idString, let uuid = UUID(uuidString: idString) else { return nil }
            return indexByID[uuid]
        }

        private func indexForOffset(_ x: CGFloat) -> Int {
            guard !shots.isEmpty else { return 0 }
            let raw = Int((x / Filmstrip.pitch).rounded())
            return min(max(raw, 0), shots.count - 1)
        }

        func handleWidthChange(_ cv: FilmstripCollectionView) {
            guard cv.bounds.width > 0 else { return }
            if let layout = cv.collectionViewLayout as? UICollectionViewFlowLayout {
                let inset = max(0, (cv.bounds.width - Filmstrip.cellSide) / 2)
                let vertical = max(0, (cv.bounds.height - Filmstrip.cellSide) / 2)
                layout.sectionInset = UIEdgeInsets(top: vertical, left: inset, bottom: vertical, right: inset)
                layout.invalidateLayout()
                cv.layoutIfNeeded()
            }
            if !isUserScrolling, let idx = index(for: parent.selectedID) {
                let targetX = CGFloat(idx) * Filmstrip.pitch
                cv.setContentOffset(CGPoint(x: targetX, y: 0), animated: false)
                didInitialPosition = true
                lastSyncedSelectedID = parent.selectedID
            }
        }

        func syncDataAndSelection(in cv: FilmstripCollectionView) {
            let membershipChanged = parent.membershipVersion != lastMembershipVersion
            shots = parent.shots

            if membershipChanged {
                lastMembershipVersion = parent.membershipVersion
                rebuildIndex()
                cv.reloadData()
                cv.layoutIfNeeded()
            } else {
                // Refresh any visible cells whose shot revision, favorite state, or active try changed.
                for ip in cv.indexPathsForVisibleItems where ip.item < shots.count {
                    if let cell = cv.cellForItem(at: ip) as? FilmstripThumbnailCell {
                        cell.configure(shot: shots[ip.item], store: parent.store,
                                       attempt: parent.attempt, tick: parent.tick,
                                       showFavoriteBadge: parent.showFavoriteBadge,
                                       accessibilityID: parent.cellAccessibilityID)
                    }
                }
            }

            guard cv.bounds.width > 0, !isUserScrolling else { return }
            let targetID = parent.selectedID
            guard membershipChanged || !didInitialPosition || targetID != lastSyncedSelectedID else { return }
            guard let idx = index(for: targetID) else { return }

            let targetX = CGFloat(idx) * Filmstrip.pitch
            let animated = didInitialPosition && !membershipChanged
            didInitialPosition = true
            lastSyncedSelectedID = targetID
            if abs(cv.contentOffset.x - targetX) > 0.5 {
                cv.setContentOffset(CGPoint(x: targetX, y: 0), animated: animated)
            }
        }

        // MARK: UICollectionViewDataSource

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            shots.count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: FilmstripThumbnailCell.reuseID,
                                                          for: indexPath) as! FilmstripThumbnailCell
            if indexPath.item < shots.count {
                cell.configure(shot: shots[indexPath.item], store: parent.store,
                               attempt: parent.attempt, tick: parent.tick,
                               showFavoriteBadge: parent.showFavoriteBadge,
                               accessibilityID: parent.cellAccessibilityID)
            }
            return cell
        }

        // MARK: Tap

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
            guard indexPath.item < shots.count else { return }
            let shot = shots[indexPath.item]
            let idString = shot.id.uuidString
            isUserScrolling = false
            lastLiveIndex = nil
            parent.scrubState.shotID = nil
            Haptics.selectionChanged()
            lastSyncedSelectedID = idString
            collectionView.setContentOffset(CGPoint(x: CGFloat(indexPath.item) * Filmstrip.pitch, y: 0), animated: true)
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { parent.selectedID = idString }
        }

        // MARK: Exact Center-Snapping Live Scrub

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isUserScrolling = true
            lastLiveIndex = nil
            emitLiveIndex(from: scrollView, haptic: false)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard isUserScrolling else { return }
            emitLiveIndex(from: scrollView, haptic: true)
        }

        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                       targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            guard !shots.isEmpty else { return }
            let snappedIndex = indexForOffset(targetContentOffset.pointee.x)
            targetContentOffset.pointee.x = CGFloat(snappedIndex) * Filmstrip.pitch
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { finishUserScroll(scrollView) }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            finishUserScroll(scrollView)
        }

        private func emitLiveIndex(from scrollView: UIScrollView, haptic: Bool) {
            guard !shots.isEmpty else { return }
            let idx = indexForOffset(scrollView.contentOffset.x)
            guard idx != lastLiveIndex else { return }
            let shouldTick = haptic && lastLiveIndex != nil
            lastLiveIndex = idx
            let shot = shots[idx]
            if shouldTick { Haptics.selectionChanged() }
            if parent.scrubState.shotID != shot.id {
                parent.scrubState.shotID = shot.id
            }
        }

        private func finishUserScroll(_ scrollView: UIScrollView) {
            guard !shots.isEmpty else {
                isUserScrolling = false
                parent.scrubState.shotID = nil
                return
            }
            let idx = indexForOffset(scrollView.contentOffset.x)
            let exactX = CGFloat(idx) * Filmstrip.pitch
            if abs(scrollView.contentOffset.x - exactX) > 0.5 {
                scrollView.setContentOffset(CGPoint(x: exactX, y: 0), animated: false)
            }
            let shot = shots[idx]
            let idString = shot.id.uuidString

            // Ensure overlay holds the exact final shot while the pager commits underneath.
            parent.scrubState.shotID = shot.id
            lastSyncedSelectedID = idString
            isUserScrolling = false
            lastLiveIndex = nil

            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { parent.selectedID = idString }

            // Release overlay once the pager has positioned on `idString` (no single-frame flash).
            let settledID = shot.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                guard let self, !self.isUserScrolling, self.parent.scrubState.shotID == settledID else { return }
                self.parent.scrubState.shotID = nil
            }
        }
    }
}

/// `UICollectionView` subclass that keeps `sectionInset` synchronized with its live width
/// so item 0 and item N-1 always center dead-on in the stationary selection reticle.
private final class FilmstripCollectionView: UICollectionView {
    var onWidthChanged: ((FilmstripCollectionView) -> Void)?
    private var lastBoundsSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastBoundsSize, bounds.width > 0, bounds.height > 0 {
            lastBoundsSize = bounds.size
            onWidthChanged?(self)
        }
    }
}

/// Reusable 42×42 square thumbnail cell (UIKit-backed for 120 fps zero-diff scrolling).
/// Supports both Main thumbnails and Album Try thumbnails, plus a subtle favorite heart badge.
private final class FilmstripThumbnailCell: UICollectionViewCell {
    static let reuseID = "FilmstripThumbnailCell"

    private struct CellKey: Equatable {
        let shotID: UUID
        let shotRevision: Int
        let attemptID: UUID?
        let tick: Int
    }

    private let imageView = UIImageView()
    private let heartView = UIImageView()
    private var currentKey: CellKey?
    private var loadTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor(white: 0.12, alpha: 1)
        contentView.layer.cornerRadius = 4
        contentView.layer.masksToBounds = true

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.frame = contentView.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(imageView)

        let cfg = UIImage.SymbolConfiguration(pointSize: 8.5, weight: .bold)
        heartView.image = UIImage(systemName: "heart.fill", withConfiguration: cfg)
        heartView.tintColor = UIColor(Color.tan)
        heartView.contentMode = .scaleAspectFit
        heartView.layer.shadowColor = UIColor.black.cgColor
        heartView.layer.shadowOpacity = 0.85
        heartView.layer.shadowRadius = 1.5
        heartView.layer.shadowOffset = .zero
        heartView.frame = CGRect(x: frame.width - 13, y: frame.height - 13, width: 10, height: 10)
        heartView.autoresizingMask = [.flexibleLeftMargin, .flexibleTopMargin]
        heartView.isHidden = true
        contentView.addSubview(heartView)

        isAccessibilityElement = true
        accessibilityIdentifier = "viewer.filmstrip.cell"
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        currentKey = nil
        imageView.image = nil
        heartView.isHidden = true
    }

    @MainActor
    func configure(shot: Shot, store: ShotStore, attempt: AlbumTry? = nil, tick: Int = 0,
                   showFavoriteBadge: Bool = true, accessibilityID: String = "viewer.filmstrip.cell") {
        accessibilityIdentifier = accessibilityID
        // Always sync the favorite heart badge immediately (hearting doesn't bump shot.revision).
        heartView.isHidden = !(showFavoriteBadge && shot.favorite)

        let key = CellKey(shotID: shot.id, shotRevision: shot.revision,
                          attemptID: attempt?.id, tick: attempt == nil ? 0 : tick)
        if key == currentKey, imageView.image != nil { return }
        loadTask?.cancel()
        loadTask = nil
        currentKey = key

        if let attempt {
            if let v = store.existingTryVersion(attempt.id, for: shot.id),
               let cached = store.cachedVersionPreview(shotID: shot.id, versionID: v.id,
                                                       revision: v.revision, maxSide: 360) {
                imageView.image = cached
                return
            }
            // Show Main thumb immediately while the try thumb renders so scrubbing never flashes black.
            imageView.image = store.cachedImage(shot, .thumb)
            loadTask = Task { [weak self] in
                guard let version = store.tryVersion(attempt, for: shot.id) else { return }
                let loaded = await store.versionPreview(shot: shot, version: version, maxSide: 360)
                guard !Task.isCancelled, let self, self.currentKey == key else { return }
                if let loaded { self.imageView.image = loaded }
            }
            return
        }

        if let cached = store.cachedImage(shot, .thumb) {
            imageView.image = cached
            return
        }
        imageView.image = nil
        loadTask = Task { [weak self] in
            let loaded = await store.image(shot, .thumb)
            guard !Task.isCancelled, let self, self.currentKey == key else { return }
            self.imageView.image = loaded
        }
    }
}

/// A shot's graded thumbnail (the camera's preview until it's developed).
struct ShotThumbnail: View {
    let shot: Shot
    let store: ShotStore
    @State private var image: UIImage?
    @State private var loadedRevision: Int?

    init(shot: Shot, store: ShotStore) {
        self.shot = shot
        self.store = store
        if let cached = store.cachedImage(shot, .thumb) {
            _image = State(initialValue: cached)
            _loadedRevision = State(initialValue: shot.revision)
        }
    }

    var body: some View {
        let shown = (loadedRevision == shot.revision ? image : nil)
            ?? store.cachedImage(shot, .thumb)
            ?? image
        Color(white: 0.12)
            .overlay {
                if let shown {
                    Image(uiImage: shown).resizable().scaledToFill()
                }
            }
            .task(id: ShotImageKey(id: shot.id, revision: shot.revision)) {
                let revision = shot.revision
                if loadedRevision == revision, image != nil { return }
                if let cached = store.cachedImage(shot, .thumb) {
                    image = cached
                    loadedRevision = revision
                    return
                }
                if let loaded = await store.image(shot, .thumb) {
                    image = loaded
                    loadedRevision = revision
                }
            }
    }
}

// MARK: - Pages

private struct PendingPage: View {
    /// The camera's quick preview, once it has arrived.
    let image: UIImage?

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .blur(radius: 6)
                    .opacity(0.8)
                    .transition(.opacity)
            }
            VStack(spacing: 10) {
                ProgressView().tint(.white).controlSize(.large)
                Text("Developing…").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            }
        }
        .animation(.easeOut(duration: 0.2), value: image != nil)
    }
}

private struct ShotPage: View, Equatable {
    let shot: Shot
    let store: ShotStore
    var isCurrent = true
    /// Its look is still being developed: show the camera's preview blurred under
    /// "Developing…" rather than as if it were the finished shot.
    var developing = false
    /// True once developing has exceeded the safety timeout so safe recovery controls appear.
    var isStuck = false
    /// A zoom-crop just made on this shot: shown (sharp, not "Developing…") until the
    /// re-render of the new crop has loaded.
    var pinned: PhotoViewer.PinnedCrop? = nil
    var cropHandle: ZoomCropHandle? = nil
    let callbacks: ShotPageCallbacks

    @State private var image: UIImage?
    /// The shot revision `image` was loaded for.
    @State private var imageRevision: Int?
    /// A full-resolution render from the RAW for zooming in, made the first time the page is
    /// zoomed.
    @State private var detail: UIImage?
    @State private var detailKey: Int?
    @State private var detailTask: Task<Void, Never>?

    static let detailMaxPixels: CGFloat = 4096

    init(shot: Shot, store: ShotStore, isCurrent: Bool = true, developing: Bool = false,
         isStuck: Bool = false, pinned: PhotoViewer.PinnedCrop? = nil, cropHandle: ZoomCropHandle? = nil,
         callbacks: ShotPageCallbacks) {
        self.shot = shot
        self.store = store
        self.isCurrent = isCurrent
        self.developing = developing
        self.isStuck = isStuck
        self.pinned = pinned
        self.cropHandle = cropHandle
        self.callbacks = callbacks
        if let cached = store.cachedImage(shot, .preview) {
            _image = State(initialValue: cached)
            _imageRevision = State(initialValue: shot.revision)
        }
    }

    static func == (lhs: ShotPage, rhs: ShotPage) -> Bool {
        lhs.shot.id == rhs.shot.id
            && lhs.shot.revision == rhs.shot.revision
            && lhs.shot.pixelWidth == rhs.shot.pixelWidth
            && lhs.shot.pixelHeight == rhs.shot.pixelHeight
            && lhs.isCurrent == rhs.isCurrent
            && lhs.developing == rhs.developing
            && lhs.isStuck == rhs.isStuck
            && lhs.pinned == rhs.pinned
            && lhs.store === rhs.store
            && lhs.callbacks === rhs.callbacks
    }

    var body: some View {
        let pageID = shot.id.uuidString
        let pinnedImage = pinned.flatMap { p in (imageRevision ?? p.revision) <= p.revision ? p.image : nil }
        let displayImage = pinnedImage
            ?? (imageRevision == shot.revision ? image : nil)
            ?? store.cachedImage(shot, .preview)
            ?? image
            ?? store.cachedImage(shot, .thumb)

        ZStack {
            if let displayImage {
                if developing && pinnedImage == nil {
                    Image(uiImage: displayImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .blur(radius: 6)
                        .opacity(0.8)
                        .contentShape(Rectangle())
                        .onTapGesture { callbacks.onTap() }
                    VStack(spacing: 12) {
                        ProgressView().tint(.white).controlSize(.large)
                        Text(isStuck ? "Taking longer than expected" : "Developing…")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                        if isStuck {
                            HStack(spacing: 10) {
                                Button {
                                    store.recoverStuckDevelop(shot.id, retryWithoutML: true)
                                } label: {
                                    Text("Retry (Fast)")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 16)
                                        .frame(minHeight: 44)
                                        .background(Color.tan, in: Capsule())
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("viewer.develop.retryFast")

                                Button {
                                    store.recoverStuckDevelop(shot.id, retryWithoutML: false)
                                } label: {
                                    Text("Cancel")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 16)
                                        .frame(minHeight: 44)
                                        .background(Color.black.opacity(0.68), in: Capsule())
                                        .overlay(Capsule().stroke(Color.white.opacity(0.28), lineWidth: 1))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("viewer.develop.cancel")
                            }
                            .padding(.top, 4)
                        }
                    }
                    .allowsHitTesting(isStuck)
                    .transition(.opacity)
                } else {
                    ZoomableImageView(
                        image: pinnedImage ?? (detailKey == shot.revision ? (detail ?? displayImage) : displayImage),
                        pixelSize: CGSize(width: shot.pixelWidth ?? 4032, height: shot.pixelHeight ?? 3024),
                        isCurrent: isCurrent,
                        onTap: { callbacks.onTap() },
                        onZoom: { scale in
                            callbacks.onZoom(pageID, scale)
                            if scale > 1.3 { loadDetail() }
                        },
                        onTouches: { multi in callbacks.onTouches(multi) },
                        cropHandle: cropHandle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ProgressView().tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { callbacks.onTap() }
            }
        }
        .animation(.easeOut(duration: 0.25), value: developing)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: ShotImageKey(id: shot.id, revision: shot.revision)) {
            let revision = shot.revision
            if imageRevision == revision, image != nil { return }
            if let cached = store.cachedImage(shot, .preview) {
                image = cached
                imageRevision = revision
                return
            }
            let start = CACurrentMediaTime()
            if let loaded = await store.image(shot, .preview) {
                let ms = (CACurrentMediaTime() - start) * 1000
                image = loaded
                imageRevision = revision
                callbacks.onPreviewLoaded(shot.id, ms)
            }
        }
        .onChange(of: isCurrent) { _, current in
            if !current { dropDetail() }
        }
        .onDisappear { dropDetail() }
    }

    /// Zoomed in: render the grade from the RAW at (up to) full size so it stays sharp.
    private func loadDetail() {
        let revision = shot.revision
        guard detailKey != revision, detailTask == nil, isCurrent, !developing else { return }
        let shot = self.shot
        let dir = store.dir(shot.id)
        let recipe = store.recipe(for: shot.id)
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
            guard !Task.isCancelled, let rendered, self.shot.revision == revision else { return }
            detail = rendered
            detailKey = revision
            Diag.log(.viewer, "zoom render \(Int(rendered.size.width))×\(Int(rendered.size.height)) in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        }
    }

    private func dropDetail() {
        detailTask?.cancel()
        detailTask = nil
        detail = nil
        detailKey = nil
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Icon and text close together, the icon small (the viewer's exposure notes).
private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 2) {
            configuration.icon.font(.system(size: 7, weight: .bold))
            configuration.title
        }
    }
}
