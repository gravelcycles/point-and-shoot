import QuartzCore
import SwiftUI

/// Non-`@Observable` imperative bookkeeping & lightweight performance telemetry for
/// `PhotoViewer`. Keeping gesture/frame/perf fields here prevents touch events, hidden-grid
/// callbacks, and `lastIndex` updates from invalidating `PhotoViewer.body` during swipes.
@MainActor
private final class ViewerTracker {
    var lastIndex = 0
    var screenFrame: CGRect = .zero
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
    @State private var selectedID: String?
    @State private var awaitingCapture: Bool
    @State private var chromeHidden = false
    @State private var dragY: CGFloat = 0
    @State private var editing: Shot?
    /// The library grid fills the screen in place of the photo (its own screen, with a way
    /// straight back to the camera).
    @State private var showGrid = false
    @State private var showSettings = false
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
        /// Shots that "Undo" brings back from the trash.
        var undoTrash: [UUID] = []
        let id = UUID()
    }

    init(store: ShotStore, camera: CameraController) {
        self.store = store
        self.camera = camera
        let waiting = camera.capturesInFlight > 0
        _awaitingCapture = State(initialValue: waiting)
        _selectedID = State(initialValue: waiting ? Self.pendingID
                            : (camera.lastSavedShotID?.uuidString ?? store.shots.first?.id.uuidString))
    }

    /// A shot is still saving: show its page ("Developing…") at once, over the camera's
    /// preview when it has arrived, never the previous photo meanwhile.
    private var showPending: Bool { awaitingCapture }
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
                let state = "zoomed=\(pageZoomed ? 1 : 0) pinched=\(uiTestPinched ? 1 : 0) dragY=\(Int(dragY)) last=\(zoomProbe)"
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
        .task { reconcileSelection() }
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
                .fullScreenCover(item: $editing) { shot in
                    EditorView(shot: shot, store: store, defaultGrade: camera.settings.defaultGrade,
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
        }
    }

    private func configureBridges() {
        gridBridge.onSelect = { shot in
            selectedID = shot.id.uuidString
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
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(store.orderedShots) { shot in
                    let id = shot.id.uuidString
                    ShotPage(shot: shot, store: store, isCurrent: id == selectedID,
                             developing: store.developing.contains(shot.id),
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
        .scrollPosition(id: $selectedID)
        .ignoresSafeArea()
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
            .padding(.top, chromeHidden ? 8 : 108)
            .transition(.opacity)
            .accessibilityIdentifier("viewer.zoomCrop")
            .accessibilityLabel("Crop to what's on screen")
        }
    }

    /// Crops the grade to the visible region (composed with any crop it has), saved like any
    /// edit; Edit → Crop → Reset takes it back. The photo flies back to fit as the new crop.
    private func zoomCrop() {
        guard let shot = selectedShot, !awaitingFirstSettle(shot),
              let view = zoomCropHandle.view, let shown = view.cropToVisible() else { return }
        var recipe = store.recipe(for: shot.id)
        let before = recipe.crop
        recipe.crop = CropGeometry.composed(before, region: shown.region)
        pinned = PinnedCrop(shot: shot.id, revision: shot.revision, image: shown.image)
        withAnimation(.easeOut(duration: 0.2)) { canZoomCrop = false }
        Haptics.impact(.light)
        if store.setRecipe(recipe, for: shot.id) {
            Diag.log(.viewer, "zoom crop \(shot.id.uuidString.prefix(8)): \(before) → \(recipe.crop)")
            show(Banner(text: "Cropped · Edit → Crop → Reset to undo"), seconds: 2.4)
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
        if next.selectedID != selectedID { selectedID = next.selectedID }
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
                Spacer()
                moreMenu(shot)
                circleButton(shot?.keep == true ? "bookmark.fill" : "bookmark", id: "viewer.keep",
                             tint: shot?.keep == true ? .tan : .white) {
                    guard let shot else { return }
                    Haptics.impact(.light)
                    store.setKeep(!shot.keep, for: [shot.id])
                    show(Banner(text: shot.keep ? "No longer kept" : "Kept — never moved to the Trash"))
                }
                .disabled(shot == nil)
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
            if let shot {
                infoLine(shot)
            } else if selectedID == Self.pendingID {
                Text("Saving…").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 14)
        .background(
            LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
    }

    private func infoLine(_ shot: Shot) -> some View {
        HStack(spacing: 8) {
            Text(shot.badge)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                .accessibilityIdentifier("viewer.info.badge")
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(shot.captured, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                    // One of an all-lenses group: which lens.
                    if let zoom = shot.groupZoom {
                        Text("· \(LensZoom.label(zoom))× of all")
                            .accessibilityIdentifier("viewer.info.lens")
                    }
                    // The look its grade uses (retired looks keep their names).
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
                        // What the RAW itself recorded (`RawExposureCheck`).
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
            if shot.keep {
                Label("Kept", systemImage: "bookmark.fill")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.tan)
            } else if let days = ShotRetention.daysLeft(shot, now: Date(), storeForever: camera.settings.storeForever) {
                Text(days == 1 ? "1 day left" : "\(days) days left")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("viewer.info")
    }

    private func bottomBar(_ shot: Shot?) -> some View {
        VStack(spacing: 10) {
            HStack {
                circleButton("square.grid.2x2", id: "viewer.grid") { returnToGrid() }
                Spacer()
                Button {
                    if let shot { editing = shot }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 52, height: 44)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                .buttonStyle(PressScaleStyle(scale: 0.94))
                // Not while its first develop is settling the grade (the editor would start
                // from, and save, an unsettled one).
                .disabled(shot == nil || shot.map(awaitingFirstSettle) == true)
                .accessibilityIdentifier("viewer.edit")
                Spacer()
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
                .disabled(shot == nil || working)
                .accessibilityIdentifier("viewer.export")
            }
            .padding(.horizontal, 20)
            Filmstrip(store: store, selectedID: $selectedID, scrubState: scrubState)
                .frame(height: 54)
        }
        .padding(.bottom, 6)
        .padding(.top, 30)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
    }

    /// A RAW shot whose first develop hasn't settled its grade yet (the editor would start
    /// from, and save, an unsettled one). Other queued renders don't block editing.
    private func awaitingFirstSettle(_ shot: Shot) -> Bool {
        shot.isRAW && store.developing.contains(shot.id) && !(store.cachedRecipe(for: shot.id) ?? store.recipe(for: shot.id)).rawInitialized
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
            Button { pasteGrade() } label: { Label("Paste Grade", systemImage: "doc.on.clipboard") }
                .accessibilityIdentifier("viewer.pasteGrade")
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
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .contentTransition(.symbolEffect(.replace))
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
            if !b.undoTrash.isEmpty {
                Button("Undo") {
                    store.restoreAsync(b.undoTrash)
                    if let first = b.undoTrash.first { selectedID = first.uuidString }
                    withAnimation { banner = nil }
                }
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
        .padding(.top, 110)
    }

    // MARK: Actions

    private func trash(_ id: UUID) {
        Haptics.impact(.light)
        // Remove from the roll immediately so the user can keep swiping/working;
        // post "Deleted" once the background trash write completes.
        store.moveToTrashAsync([id]) {
            show(Banner(text: "Deleted", undoTrash: [id]), seconds: 4)
        }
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

    private func export() {
        guard let shot = selectedShot else { return }
        working = true
        Task {
            do {
                try await ShotExporter.exportToPhotos([shot], store: store, options: .init(camera.settings))
                Haptics.success()
                show(Banner(text: "Saved to Photos"))
            } catch {
                show(Banner(text: "Couldn't save to Photos: \(error.localizedDescription)"), seconds: 5)
            }
            working = false
        }
    }

    private func share() {
        guard let shot = selectedShot else { return }
        working = true
        Task {
            let urls = await ShotExporter.shareFiles([shot], store: store, options: .init(camera.settings))
            working = false
            if !urls.isEmpty { shareURL = ShareItem(urls: urls) }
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

extension Color {
    /// Chromagraph-style accent for library actions (export, keep).
    static let tan = Color(red: 0.80, green: 0.70, blue: 0.53)
}

struct ShareItem: Identifiable {
    let urls: [URL]
    let id = UUID()
    init(url: URL) { urls = [url] }
    init(urls: [URL]) { self.urls = urls }
}

// MARK: - Filmstrip

/// Lightweight full-screen preview shown only while actively scrubbing the bottom filmstrip.
/// Reads cached thumb/preview images synchronously (0 ms) without touching the heavy
/// `LazyHStack` / `ZoomableImageView` pager; upgrades to full preview if the finger pauses.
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
            ZStack {
                Color.black.ignoresSafeArea()
                if let shown {
                    Image(uiImage: shown)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                }
            }
            .allowsHitTesting(false)
            .task(id: id) {
                upgradedID = nil
                upgradedImage = nil
                if store.cachedImage(shot, .preview) != nil { return }
                // Cold-cache safety net: if even the thumb isn't cached yet, fetch it immediately (~2 ms).
                if store.cachedImage(shot, .thumb) == nil,
                   let thumb = await store.image(shot, .thumb),
                   !Task.isCancelled, scrubState.shotID == id {
                    upgradedID = id
                    upgradedImage = thumb
                }
                // Wait briefly so rapid flicks don't spawn 2048px decodes for passed frames.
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

/// Centered square filmstrip scrubber:
/// - Every thumbnail is a fixed 42×42 square (never changes size or aspect ratio).
/// - A stationary white frame sits dead-center, so scrolling causes zero cell re-renders
///   and the highlight never lags.
/// - Scrubbing updates `scrubState.shotID` directly from the live scroll geometry (120 fps,
///   zero pager teardown/jumpiness), and commits `selectedID` once when scrolling settles.
/// - Swiping the main photo above smoothly scrolls the strip to center the new photo;
///   tapping any square jumps straight to it.
struct Filmstrip: View {
    let store: ShotStore
    @Binding var selectedID: String?
    let scrubState: FilmstripScrubState

    private static let cellSide: CGFloat = 42
    private static let spacing: CGFloat = 4
    private static let pitch: CGFloat = cellSide + spacing

    /// Non-reactive tracking so scrolling the filmstrip never triggers SwiftUI re-renders
    /// of the `ScrollView` itself (eliminating mid-scroll jumpiness).
    private final class ScrollTracker {
        var isScrubbing = false
        var syncingFromPager = false
        var syncGeneration = 0
        var lastScrubbedIndex: Int?
    }

    @State private var tracker = ScrollTracker()

    var body: some View {
        GeometryReader { geo in
            let sideInset = max(0, (geo.size.width - Self.cellSide) / 2)
            let shots = store.orderedShots
            ZStack {
                ScrollViewReader { proxy in
                    let scroll = ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: Self.spacing) {
                            // Oldest on the left, newest on the right, like the pager above.
                            ForEach(shots) { shot in
                                let id = shot.id.uuidString
                                FilmstripCell(shot: shot, store: store, side: Self.cellSide) {
                                    Haptics.selectionChanged()
                                    scrubState.shotID = nil
                                    selectedID = id
                                    scrollStrip(proxy, to: id, animated: true)
                                }
                                .equatable()
                                .id(id)
                            }
                        }
                        .padding(.horizontal, sideInset)
                        .frame(height: 54)
                        .scrollTargetLayout()
                    }
                    .defaultScrollAnchor(.trailing)
                    .scrollTargetBehavior(.viewAligned)

                    Group {
                        if #available(iOS 18.0, *) {
                            scroll
                                .onScrollPhaseChange { _, phase in
                                    switch phase {
                                    case .interacting, .decelerating:
                                        tracker.syncingFromPager = false
                                        tracker.isScrubbing = true
                                    case .animating, .tracking:
                                        break
                                    case .idle:
                                        let wasScrubbing = tracker.isScrubbing
                                        tracker.syncingFromPager = false
                                        tracker.isScrubbing = false
                                        tracker.lastScrubbedIndex = nil
                                        if wasScrubbing, let finalUUID = scrubState.shotID {
                                            commitScrub(finalUUID)
                                        }
                                    @unknown default:
                                        break
                                    }
                                }
                                .onScrollGeometryChange(for: Int.self) { g in
                                    let centerX = g.visibleRect.midX - sideInset - Self.cellSide / 2
                                    let raw = Int((centerX / Self.pitch).rounded())
                                    return min(max(raw, 0), max(0, shots.count - 1))
                                } action: { _, index in
                                    guard tracker.isScrubbing, !tracker.syncingFromPager,
                                          shots.indices.contains(index),
                                          tracker.lastScrubbedIndex != index else { return }
                                    tracker.lastScrubbedIndex = index
                                    let shot = shots[index]
                                    if scrubState.shotID != shot.id {
                                        Haptics.selectionChanged()
                                        scrubState.shotID = shot.id
                                    }
                                }
                        } else {
                            scroll
                        }
                    }
                    .onAppear {
                        if let id = selectedID {
                            scrollStrip(proxy, to: id, animated: false)
                        }
                    }
                    .onChange(of: selectedID) { _, id in
                        guard let id, !tracker.isScrubbing else { return }
                        scrollStrip(proxy, to: id, animated: true)
                    }
                }

                // Stationary centered selection border: always square, zero lag, zero cell diffs.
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

    private func commitScrub(_ id: UUID) {
        let idString = id.uuidString
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { selectedID = idString }
        // Keep the scrub overlay up for one tick while the pager positions on `idString` so
        // there is never a single-frame flash of the previous page.
        DispatchQueue.main.async {
            if !tracker.isScrubbing && scrubState.shotID == id {
                scrubState.shotID = nil
            }
        }
    }

    private func scrollStrip(_ proxy: ScrollViewProxy, to id: String, animated: Bool) {
        tracker.syncingFromPager = true
        tracker.syncGeneration &+= 1
        let gen = tracker.syncGeneration
        if animated {
            withAnimation(.snappy(duration: 0.22)) { proxy.scrollTo(id, anchor: .center) }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if tracker.syncGeneration == gen { tracker.syncingFromPager = false }
        }
    }
}

private struct FilmstripCell: View, Equatable {
    let shot: Shot
    let store: ShotStore
    let side: CGFloat
    let onTap: () -> Void

    static func == (lhs: FilmstripCell, rhs: FilmstripCell) -> Bool {
        lhs.shot.id == rhs.shot.id
            && lhs.shot.revision == rhs.shot.revision
            && lhs.side == rhs.side
    }

    var body: some View {
        ShotThumbnail(shot: shot, store: store)
            .frame(width: side, height: side)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .accessibilityIdentifier("viewer.filmstrip.cell")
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
         pinned: PhotoViewer.PinnedCrop? = nil, cropHandle: ZoomCropHandle? = nil,
         callbacks: ShotPageCallbacks) {
        self.shot = shot
        self.store = store
        self.isCurrent = isCurrent
        self.developing = developing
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
                    VStack(spacing: 10) {
                        ProgressView().tint(.white).controlSize(.large)
                        Text("Developing…").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    }
                    .allowsHitTesting(false)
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
        let maxPixels = Self.detailMaxPixels
        detailTask = Task {
            let start = Date()
            let rendered = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let image = ShotRenderer.render(shot, in: dir, recipe: recipe, maxSide: maxPixels),
                      let cg = EditPipeline.context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                                  colorSpace: EditPipeline.displayColorSpace)
                else { return nil }
                return UIImage(cgImage: cg)
            }.value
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
