import AVFoundation
#if !APP_EXTENSION
import LockedCameraCapture
#endif
import SwiftUI

struct CameraView: View {
    let camera: CameraController
    #if !APP_EXTENSION
    let store: ShotStore
    #else
    /// Most recent shot's thumbnail from the locked session (after capture preview hands off).
    let lockedThumbnail: UIImage?
    let lockedShotCount: Int
    @Binding var showLockedViewer: Bool
    let onOpenSettings: () -> Void
    #endif

    @State private var motion = MotionManager()
    @State private var activeDial: DialKind?
    @State private var showSettings = false
    @State private var showFormat = false
    @State private var showLibrary = false
    #if !APP_EXTENSION
    /// Target shot / mode when unlocked from the Lock Screen extension.
    @State private var viewerLaunchShotID: UUID?
    @State private var viewerLaunchEdit = false
    @State private var viewerLaunchGrid = false
    /// Shown while waiting for iOS to finish handing off a Lock Screen shot for Edit.
    @State private var openingLockedShot = false
    /// Delayed orientation unlock after the viewer slides up over the camera.
    @State private var viewerSettleTask: Task<Void, Never>?
    #endif
    @State private var reticle: CGPoint?
    @State private var reticleLocked = false
    @State private var reticleID = 0
    @State private var pinchStart: CGFloat = 1
    @State private var blink = false
    @State private var panAxis: PanAxis?
    @State private var panStartEV: Float = 0
    @State private var evIndicator: Float?
    @State private var evHideTask: Task<Void, Never>?
    #if !APP_EXTENSION
    /// The library's newest shot, rendered (the thumbnail button once the capture's own
    /// preview hands over).
    @State private var newestThumb: (id: UUID, image: UIImage)?
    #endif

    private enum PanAxis { case vertical, horizontal }
    @Environment(\.scenePhase) private var scenePhase

    private var isViewerOpen: Bool {
        #if APP_EXTENSION
        showLockedViewer
        #else
        showLibrary
        #endif
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch camera.authorization {
            case .authorized:
                cameraUI
            case .notDetermined:
                ProgressView().tint(.white)
            default:
                #if APP_EXTENSION
                PermissionView(onOpenApp: onOpenSettings)
                #else
                PermissionView()
                #endif
            }
            #if !APP_EXTENSION
            if openingLockedShot {
                ZStack {
                    Color.black.ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView().tint(.white).controlSize(.large)
                        Text("Opening photo…")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .transition(.opacity)
                .zIndex(5)
            }
            #endif
        }
        .onAppear {
            camera.start()
            motion.start()
            startEnergyLog()
            camera.heldOrientation = motion.bucket
            Task { await camera.syncSettingsFromAppContext() }
            #if !APP_EXTENSION
            consumeLaunchRequest()
            LockedCaptureImporter.startObserving()
            Task { await LockedCaptureImporter.importPending() }
            Task { await importShared() }
            #endif
        }
        #if !APP_EXTENSION
        .onReceive(NotificationCenter.default.publisher(for: LaunchRequests.notification)) { _ in
            consumeLaunchRequest()
        }
        #endif
        .onChange(of: motion.bucket) { _, held in camera.heldOrientation = held }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active where isViewerOpen:
                // Back to the app with the library open: the camera waits for it to close, but
                // orientation restarts now. It used to stay stopped for good, so rotation died
                // after leaving the app from the library (the owner: "sometimes dies after
                // closing screen or switching to another app").
                motion.start()
                startEnergyLog()
                #if !APP_EXTENSION
                Task {
                    await store.reconcileFilesAppChanges()
                    await LockedCaptureImporter.importPending()
                    await importShared()
                }
                #endif
            case .active:
                camera.start()
                motion.start()
                startEnergyLog()
                Task { await camera.syncSettingsFromAppContext() }
                #if !APP_EXTENSION
                Task {
                    // Reconcile any manual Files-app bucket moves BEFORE retention sweeps so a
                    // shot dragged into Permanent/ is never bounced into Recently Deleted/.
                    await store.reconcileFilesAppChanges()
                    store.applyRetention(storeNewForever: camera.settings.storeForever)
                    store.redevelopMissing()
                    await LockedCaptureImporter.importPending()
                    await importShared()
                }
                #endif
            case .background:
                camera.stop()
                motion.stop()
                EnergyLog.shared.stop()
            default:
                break
            }
        }
        .onChange(of: isViewerOpen) { _, open in
            // Hand the camera back while browsing/editing — but only once any shot still
            // developing has been saved.
            if open {
                camera.suspendForBrowsing()
                #if !APP_EXTENSION
                // The viewer turns with the phone once it has slid up over the camera, so
                // the camera underneath never turns sideways.
                viewerSettleTask?.cancel()
                viewerSettleTask = Task {
                    try? await Task.sleep(for: ScreenOrientation.viewerSettle)
                    guard !Task.isCancelled else { return }
                    if showLibrary, ScreenOrientation.screen == .camera { ScreenOrientation.screen = .viewer }
                }
                #endif
            } else {
                #if !APP_EXTENSION
                viewerSettleTask?.cancel()
                viewerSettleTask = nil
                // Upright again as the viewer (and any editor over it) closes.
                ScreenOrientation.screen = .camera
                #endif
                camera.resumeAfterBrowsing()
                motion.start()
                #if !APP_EXTENSION
                viewerLaunchShotID = nil
                viewerLaunchEdit = false
                viewerLaunchGrid = false
                #endif
            }
        }
        .onChange(of: camera.toast) { _, toast in
            if let toast { Diag.log(.ui, "toast: \(toast)") }
        }
        #if !APP_EXTENSION
        .task(id: newestKey) { await loadNewestThumb() }
        .onChange(of: camera.capturesInFlight) { _, _ in handOffThumbnail() }
        .onChange(of: camera.lastSavedShotID) { _, _ in handOffThumbnail() }
        .onChange(of: store.developing) { _, _ in handOffThumbnail() }
        .fullScreenCover(isPresented: $showLibrary) {
            PhotoViewer(store: store, camera: camera,
                        initialShotID: viewerLaunchShotID,
                        openEditor: viewerLaunchEdit,
                        openGrid: viewerLaunchGrid)
        }
        .modifier(LockedHandoffModifier { activity in
            Task { await handleLockedHandoff(activity) }
        })
        #endif
        .preferredColorScheme(.dark)
    }

    // MARK: - Layout

    private var cameraUI: some View {
        VStack(spacing: 0) {
            #if APP_EXTENSION
            TopBar(camera: camera, rotation: motion.iconRotation, showSettings: $showSettings,
                   showFormat: $showFormat, onOpenFullApp: onOpenSettings)
                .padding(.horizontal, 12)
                .frame(height: 50)
                // Above the viewfinder, so its dropdowns can hang over it.
                .zIndex(1)
                .sheet(isPresented: $showFormat) {
                    CaptureFormatPanel(camera: camera)
                        .presentationDetents([.height(CaptureFormatPanel.height(camera))])
                        .presentationDragIndicator(.visible)
                }
            #else
            TopBar(camera: camera, rotation: motion.iconRotation, showSettings: $showSettings, showFormat: $showFormat)
                .padding(.horizontal, 12)
                .frame(height: 50)
                // Above the viewfinder, so its dropdowns can hang over it.
                .zIndex(1)
                .sheet(isPresented: $showFormat) {
                    CaptureFormatPanel(camera: camera)
                }
            #endif
            ZStack(alignment: .bottom) {
                previewArea
                    .frame(maxHeight: .infinity, alignment: .top)
                bottomControls
            }
        }
        .background(CaptureEventView(enabled: hardwareShutterEnabled) {
            guard !isViewerOpen else { return }
            camera.shutterPressed()
        })
        .onChange(of: camera.shutterBlink) { _, _ in
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { blink = true }
            DispatchQueue.main.async {
                withAnimation(.easeOut(duration: 0.28)) { blink = false }
            }
        }
        .task(id: camera.toast) {
            guard camera.toast != nil else { return }
            try? await Task.sleep(for: .seconds(2.6))
            withAnimation { camera.toast = nil }
        }
        .onChange(of: camera.aeafLocked) { _, locked in
            if !locked && reticleLocked {
                reticle = nil
                reticleLocked = false
            }
        }
    }

    private var hardwareShutterEnabled: Bool {
        #if APP_EXTENSION
        // LockedCameraCapture extensions require AVCaptureEventInteraction to remain active.
        !showLockedViewer
        #else
        camera.settings.volumeShutter && !showLibrary
        #endif
    }

    private var previewArea: some View {
        let s = camera.settings
        return ZStack {
            PreviewView(
                renderer: camera.renderer,
                onTap: { p, size in handleTap(p, size: size, lock: false) },
                onDoubleTap: {
                    #if !APP_EXTENSION
                    camera.haptic(.light)
                    showSettings = true
                    #endif
                },
                onLongPress: { p, size in handleTap(p, size: size, lock: true) },
                onPinch: { scale, state in
                    if camera.allLensesActive {
                        if state == .began {
                            camera.haptic(.light)
                            camera.toast = "All lenses: each lens shoots its own view"
                        }
                        return
                    }
                    if camera.settings.zoomLocked {
                        // RAW is the full sensor frame: say why nothing zooms, once per pinch.
                        if state == .began {
                            camera.haptic(.light)
                            camera.toast = "No zoom in \(camera.settings.zoomLockReason): RAW is the full frame"
                        }
                        return
                    }
                    if state == .began { pinchStart = camera.relativeZoom }
                    camera.setRelativeZoom(pinchStart * scale)
                },
                onPan: handlePan)

            if camera.allLensesActive {
                // Where the 1× and 2× photos land in the 0.5 view the viewfinder shows.
                AllLensesGuides(guides: AllLenses.guides(relativeZooms: camera.lenses
                    .filter { $0.position == .back && $0.zoom == 1 }.map(\.relativeZoom)),
                                rotation: motion.iconRotation)
            }
            if s.showGrid { GridOverlay() }
            if let ratio = s.frameLines.ratio { FrameLinesOverlay(ratio: ratio, landscape: motion.isLandscape) }
            if s.showLevel { LevelOverlay(motion: motion) }

            if let reticle {
                FocusReticle(locked: reticleLocked)
                    .id(reticleID)
                    .position(reticle)
            }

            if let ev = evIndicator {
                GeometryReader { geo in
                    let anchor = reticle ?? CGPoint(x: geo.size.width - 40, y: geo.size.height / 2)
                    ExposureDragIndicator(ev: ev)
                        .position(x: min(anchor.x + 56, geo.size.width - 22), y: anchor.y)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            VStack {
                HStack(alignment: .top) {
                    if s.showHistogram { LiveHistogram(camera: camera) }
                    Spacer()
                }
                .padding(10)
                if let toast = camera.toast {
                    Toast(text: toast)
                        .padding(.horizontal, 24)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                Spacer()
            }
            .allowsHitTesting(false)

            if let count = camera.countdown {
                Text("\(count)")
                    .font(.system(size: 120, weight: .thin, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(radius: 12)
                    .contentTransition(.numericText(countsDown: true))
                    .rotationEffect(motion.iconRotation)
                    .allowsHitTesting(false)
            }

            Color.black.opacity(blink ? 0.85 : 0).allowsHitTesting(false)
        }
        .aspectRatio(3.0 / 4.0, contentMode: .fit)
        .clipped()
    }

    private var bottomControls: some View {
        VStack(spacing: 8) {
            // Anchored directly above the controls so they stay visible and tappable on all
            // screen sizes (SE / mini / 6.1" Pro), never buried behind bottomControls.
            TooCloseHint(camera: camera)
            if camera.exposureMode == .manual {
                LiveExposureMeter(camera: camera)
                    .allowsHitTesting(false)
            }
            VStack(spacing: 10) {
                ZStack {
                    if let dial = activeDial {
                        DialPanel(kind: dial, camera: camera)
                            .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .opacity))
                    } else {
                        LensPicker(camera: camera, rotation: motion.iconRotation)
                            .transition(.opacity)
                    }
                }
                .frame(height: activeDial == .look ? 78 : 48)
                .animation(.snappy(duration: 0.25), value: activeDial)
                // Closing the WB dial disarms its eyedropper, so a later tap focuses as usual.
                .onChange(of: activeDial) { _, dial in
                    if dial != .wb { camera.pickingWhiteBalance = false }
                }

                ControlStrip(camera: camera, active: $activeDial)

            HStack {
                #if APP_EXTENSION
                ThumbnailButton(image: rollThumbnail, rotation: motion.iconRotation, badgeCount: lockedShotCount) {
                    showLockedViewer = true
                }
                .accessibilityIdentifier("camera.thumbnail")
                #else
                ThumbnailButton(image: rollThumbnail, rotation: motion.iconRotation) {
                    showLibrary = true
                }
                .accessibilityIdentifier("camera.thumbnail")
                // The last photo's RAW clipped (`RawExposureCheck`): a small red dot.
                .overlay(alignment: .topTrailing) {
                    if camera.settings.exposureWarnings, let newest = store.newest,
                       newest.id == camera.lastSavedShotID, newest.exposureNote.clipped != nil {
                        Circle().fill(Color(red: 1, green: 0.25, blue: 0.2))
                            .frame(width: 9, height: 9)
                            .overlay(Circle().stroke(.black.opacity(0.6), lineWidth: 1))
                            .offset(x: 2, y: -2)
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("camera.thumbnail.clipped")
                    }
                }
                .overlay(alignment: .top) { RollCountProbe(store: store).offset(y: -12) }
                .overlay(alignment: .bottom) { ViewerEventProbeView().offset(y: 12) }
                #endif
                Spacer()
                ShutterButton(countingDown: camera.countdown != nil,
                              burstCount: camera.burstCount,
                              onTap: { camera.shutterPressed() },
                              onBurstStart: { camera.startBurst() },
                              onBurstEnd: { camera.stopBurst() })
                Spacer()
                Button {
                    camera.flipCamera()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                        .rotationEffect(motion.iconRotation)
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel("Switch camera")
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 6)
            }
            .foregroundStyle(.white)
            // Taps in the gaps between controls belong to the controls, not to tap-to-focus on
            // the viewfinder underneath.
            .background(Color.black.opacity(0.001))
            .padding(.top, 6)
            .background(
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black.opacity(0.7), location: 0.25),
                    .init(color: .black, location: 0.6),
                ], startPoint: .top, endPoint: .bottom)
                .padding(.top, -20)
                .opacity(controlsNeedScrim ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: controlsNeedScrim)
                .allowsHitTesting(false)
            )
        }
    }

    /// The dark fade behind the controls is only for an open dial panel, whose labels sit on
    /// the picture. Otherwise the 3:4 picture ends above the strip, and the fade only
    /// darkened its bottom ~70 pt behind the lens buttons (the owner: "the bottom part where
    /// the zoom sizes are is darker than the rest"); the lens buttons carry their own discs.
    private var controlsNeedScrim: Bool {
        activeDial != nil
    }

    /// A just-taken shot shows instantly from the capture; once the library has developed
    /// it the library takes over, so deletes and edits are reflected.
    /// Battery and heat every two minutes with what's running (`EnergyLog`).
    private func startEnergyLog() {
        let camera = camera
        EnergyLog.shared.start { EnergyLog.describe(camera.settings, sessionRunning: camera.isSessionRunning) }
    }

    private var rollThumbnail: UIImage? {
        #if APP_EXTENSION
        camera.lastThumbnail ?? lockedThumbnail
        #else
        camera.lastThumbnail ?? (newestThumb?.id == store.newest?.id ? newestThumb?.image : nil)
        #endif
    }

    #if !APP_EXTENSION
    private var newestKey: String {
        store.newest.map { "\($0.id)-\($0.revision)" } ?? "none"
    }

    private func loadNewestThumb() async {
        guard let newest = store.newest else {
            newestThumb = nil
            handOffThumbnail()
            return
        }
        if let image = await store.image(newest, .thumb) { newestThumb = (newest.id, image) }
        handOffThumbnail()
    }

    private func handOffThumbnail() {
        let release = ThumbnailHandoff.shouldRelease(
            hasCaptureThumbnail: camera.lastThumbnail != nil,
            capturesInFlight: camera.capturesInFlight,
            lastSavedID: camera.lastSavedShotID,
            developing: store.developing,
            libraryContains: { store.shot($0)?.trashedAt == nil && store.shot($0) != nil },
            shownID: newestThumb?.id,
            newestID: store.newest?.id)
        if release { camera.releaseCaptureThumbnail() }
    }
    #endif

    // MARK: - Actions

    /// One finger on the viewfinder: vertical drag = exposure compensation (like the
    /// built-in camera, but in ⅓-stop clicks). A sideways drag does nothing (there's one mode).
    private func handlePan(_ t: CGPoint, _ velocity: CGPoint, _ state: UIGestureRecognizer.State) {
        switch state {
        case .began, .changed:
            if panAxis == nil {
                guard abs(t.x) > 8 || abs(t.y) > 8 else { return }
                panAxis = abs(t.y) > abs(t.x) ? .vertical : .horizontal
                panStartEV = camera.exposureBias
                // Once per drag, not on every touch event (that re-rendered the screen).
                if panAxis == .vertical && camera.exposureMode == .manual {
                    camera.toast = "Manual exposure — use the ISO / shutter dials"
                }
            }
            guard panAxis == .vertical, camera.exposureMode != .manual else { return }
            let raw = panStartEV - Float(t.y) / 170
            let snapped = (max(-3, min(3, raw)) * 3).rounded() / 3
            if snapped != camera.exposureBias {
                camera.setExposureBias(snapped)
                if camera.settings.haptics { Haptics.selectionChanged() }
            }
            evHideTask?.cancel()
            withAnimation(.easeOut(duration: 0.12)) { evIndicator = snapped }
        case .cancelled, .failed:
            // e.g. a second finger turned it into a pinch: restore EV so staggered pinches
            // never leave a silent exposure shift behind.
            if panAxis == .vertical, camera.exposureBias != panStartEV {
                camera.setExposureBias(panStartEV)
            }
            panAxis = nil
            withAnimation(.easeOut(duration: 0.3)) { evIndicator = nil }
        default:
            if panAxis == .vertical {
                evHideTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.2))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.3)) { evIndicator = nil }
                }
            }
            panAxis = nil
        }
    }

    #if !APP_EXTENSION
    /// RAWs shared to the app from Photos or Files while it was away.
    private func importShared() async {
        let outcome = await SharedImport.importInbox(store: store)
        if outcome.imported > 0 { camera.toast = SharedImport.toast(outcome.imported) }
        let grade = camera.settings.startingGrade ?? EditRecipe()
        await ImportDuplicates.resolve(outcome.duplicates, store: store, grade: grade)
    }

    /// Action button / Siri / Shortcuts asked for the camera: close the library.
    private func consumeLaunchRequest() {
        guard LaunchRequests.pending else { return }
        LaunchRequests.pending = false
        showLibrary = false
    }

    /// Unlocked from the Lock Screen extension (Edit / Library / Settings).
    @MainActor
    private func handleLockedHandoff(_ activity: NSUserActivity) async {
        Task { await camera.syncSettingsFromAppContext() }
        let rawDest = activity.userInfo?[LockedCaptureHandoff.destinationKey] as? String
        let dest = rawDest.flatMap(LockedCaptureHandoff.Destination.init(rawValue:)) ?? .camera
        let fileName = activity.userInfo?[LockedCaptureHandoff.fileNameKey] as? String
        Diag.log(.importer, "handoff: dest=\(dest.rawValue), file=\(fileName ?? "-")")

        switch dest {
        case .settings:
            // Open immediately; any Lock Screen photos import in the background.
            showLibrary = false
            showSettings = true
            Task { await LockedCaptureImporter.importPending() }
        case .library:
            // Open immediately; new Lock Screen shots pop into the grid as iOS delivers them.
            viewerLaunchShotID = nil
            viewerLaunchEdit = false
            viewerLaunchGrid = true
            if showLibrary {
                showLibrary = false
                try? await Task.sleep(for: .milliseconds(30))
            }
            showLibrary = true
            Task { await LockedCaptureImporter.importPending() }
        case .viewer, .edit:
            // Wait for iOS to finish handing off this specific Lock Screen shot (~1–1.5s for ProRAW)
            // behind a clean dark screen instead of flashing the live camera.
            let alreadyImported = fileName.flatMap { LockedCaptureImporter.importedShotID(forFileName: $0) }
            let shotID: UUID?
            if let alreadyImported {
                shotID = alreadyImported
            } else if let fileName {
                openingLockedShot = true
                defer { openingLockedShot = false }
                shotID = await LockedCaptureImporter.waitForImport(fileName: fileName) ?? store.newest?.id
            } else {
                _ = await LockedCaptureImporter.importPending()
                shotID = store.newest?.id
            }
            Diag.log(.importer, "handoff opening viewer: shot=\(shotID?.uuidString.prefix(8) ?? "none") edit=\(dest == .edit)")
            viewerLaunchShotID = shotID
            viewerLaunchEdit = (dest == .edit) && shotID != nil
            viewerLaunchGrid = false
            if showLibrary {
                showLibrary = false
                try? await Task.sleep(for: .milliseconds(30))
            }
            showLibrary = true
        case .camera:
            showLibrary = false
            Task { await LockedCaptureImporter.importPending() }
        }
    }
    #endif

    private func handleTap(_ p: CGPoint, size: CGSize, lock: Bool) {
        // The WB eyedropper is armed: this tap picks white balance, not focus.
        if camera.pickingWhiteBalance && !lock && size.width > 0 && size.height > 0 {
            camera.pickWhiteBalance(at: CGPoint(x: p.x / size.width, y: p.y / size.height))
            reticle = p
            reticleLocked = false
            reticleID += 1
            let id = reticleID
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                if reticleID == id { withAnimation(.easeOut(duration: 0.3)) { reticle = nil } }
            }
            return
        }
        if activeDial != nil && !lock {
            withAnimation(.snappy) { activeDial = nil }
        }
        guard camera.focusMode != .manual || lock else { return }
        let devicePoint = camera.devicePoint(fromViewPoint: p, viewSize: size)
        camera.focus(at: devicePoint, lock: lock)
        reticle = p
        reticleLocked = lock
        reticleID += 1
        let id = reticleID
        if !lock {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                if reticleID == id { withAnimation(.easeOut(duration: 0.3)) { reticle = nil } }
            }
        }
    }
}

func cycled<T: Equatable>(_ value: T, in options: [T]) -> T {
    guard !options.isEmpty else { return value }
    guard let i = options.firstIndex(of: value) else { return options[0] }
    return options[(i + 1) % options.count]
}

/// Green = fix, pulsing yellow = searching, red slashed = denied, dim slashed = off.
/// Tap to toggle GPS geotagging on or off.
struct GPSIndicator: View {
    let tagger: LocationTagger
    let rotation: Angle
    let action: () -> Void
    @State private var pulse = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(color)
                .opacity(isSearching && pulse ? 0.35 : 1)
                .frame(width: 30, height: 44)
                .rotationEffect(rotation)
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityIdentifier("topbar.gps")
        .accessibilityLabel("GPS")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Toggles geotagging")
        .onAppear { updatePulse() }
        .onChange(of: isSearching) { _, _ in updatePulse() }
    }

    private func updatePulse() {
        if isSearching {
            withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
        } else {
            withAnimation(.default) { pulse = false }
        }
    }

    private var accessibilityValue: String {
        switch tagger.fix {
        case .off: "Off"
        case .denied: "Denied"
        case .searching: "Searching"
        case .good, .rough: "On"
        }
    }

    private var isSearching: Bool {
        if case .searching = tagger.fix { return true }
        return false
    }

    private var symbol: String {
        switch tagger.fix {
        case .off, .denied: "location.slash"
        case .searching: "location"
        case .good, .rough: "location.fill"
        }
    }

    private var color: Color {
        switch tagger.fix {
        case .off: .white.opacity(0.4)
        case .denied: .red.opacity(0.8)
        case .searching: .yellow
        case .rough: .yellow
        case .good: .green
        }
    }
}

/// The telephoto can't focus as close as the subject: says so at the foot of the viewfinder,
/// and a tap switches to the main lens cropped to the same framing (in Bayer RAW, where
/// zoom is locked, it only says to step back). Its own view, so the camera screen doesn't
/// redraw on focus readings.
private struct TooCloseHint: View {
    let camera: CameraController

    var body: some View {
        Group {
            if let lens = camera.tooCloseLens, lens == camera.currentLens {
                let zoom = LensZoom.label(lens.relativeZoom)
                Group {
                    if camera.settings.zoomLocked {
                        Label("Too close for \(zoom)× · step back", systemImage: "camera.macro")
                            .padding(.horizontal, 14).frame(height: 36)
                    } else {
                        Button {
                            camera.useMainLensForCloseFocus()
                        } label: {
                            Label("Too close for \(zoom)× · use 1× lens", systemImage: "camera.macro")
                                .padding(.horizontal, 14).frame(minHeight: 44)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(PressScaleStyle())
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.tan)
                .background(.ultraThinMaterial, in: Capsule())
                .environment(\.colorScheme, .dark)
                .accessibilityIdentifier("camera.tooClose")
                .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.25), value: camera.tooCloseLens?.id)
    }
}

// MARK: - Bottom controls

struct LensPicker: View {
    let camera: CameraController
    let rotation: Angle

    /// The chips on this side: none while all lenses shoot at once; cropped "lenses"
    /// (zoom ≠ 1) are digital zoom, hidden while zoom is locked for RAW.
    private func shownLenses(_ position: AVCaptureDevice.Position) -> [Lens] {
        if camera.allLensesActive { return [] }
        let locked: Bool = camera.settings.zoomLocked
        return camera.lenses.filter { (lens: Lens) -> Bool in
            lens.position == position && (!locked || lens.zoom == 1)
        }
    }

    var body: some View {
        let position = camera.currentLens?.position ?? .back
        HStack(spacing: 10) {
            // All lenses at once: one chip, since every press shoots every lens.
            if camera.allLensesActive {
                Button {
                    camera.haptic(.light)
                    camera.toast = "Every lens shoots each photo (Preferences → Camera → Experimental)"
                } label: {
                    Text("ALL")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Color.black.opacity(0.5)))
                        .overlay(Circle().stroke(Color.tan, lineWidth: 1.2))
                        .foregroundStyle(Color.tan)
                        .rotationEffect(rotation)
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityIdentifier("lens.all")
                .accessibilityLabel("All lenses")
            }
            ForEach(shownLenses(position)) { lens in
                let selected = lens == camera.currentLens
                // Relative to the main lens, like the Camera app: 0.5, 1×, 2, 3. The chosen
                // lens follows a pinch (1.4×).
                let zoom = selected ? camera.relativeZoom : lens.relativeZoom
                let label = LensZoom.label(zoom)
                Button {
                    camera.select(lens: lens)
                } label: {
                    Text(selected ? label + "×" : label)
                        .font(.system(size: selected ? 14 : 12, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(width: selected ? 44 : 38, height: selected ? 44 : 38)
                        .background(Circle().fill(Color.black.opacity(0.5)))
                        .overlay(Circle().stroke(selected ? Color.tan : Color.white.opacity(0.15), lineWidth: 1.2))
                        .foregroundStyle(selected ? Color.tan : Color.white)
                        .rotationEffect(rotation)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel("\(LensZoom.label(lens.relativeZoom))× lens")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(.snappy(duration: 0.25), value: camera.currentLens?.id)
    }
}

struct ShutterButton: View {
    let countingDown: Bool
    var burstCount: Int = 0
    let onTap: () -> Void
    var onBurstStart: () -> Void = {}
    var onBurstEnd: () -> Void = {}

    @State private var pressed = false
    @State private var bursting = false
    @State private var holdTask: Task<Void, Never>?
    /// Resets itself when the touch is cancelled (Control Center, a call, an alert), where
    /// DragGesture.onEnded never fires — otherwise a burst would run away.
    @GestureState private var touching = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(bursting ? Color.tan : Color.white, lineWidth: 4)
                .frame(width: 78, height: 78)
            Circle()
                .fill(countingDown ? Color.tan : Color.white)
                .frame(width: 64, height: 64)
                .scaleEffect(bursting ? 0.82 : 1)
            if bursting && burstCount > 0 {
                Text("\(burstCount)")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.black)
                    .contentTransition(.numericText())
            }
        }
        .scaleEffect(pressed ? 0.9 : 1)
        .animation(.spring(response: 0.22, dampingFraction: 0.6), value: pressed)
        .animation(.snappy(duration: 0.12), value: burstCount)
        .contentShape(Circle())
        // Tap = shoot. Hold = burst until you let go (off while every photo is a RAW:
        // `CameraController.burstEnabled`).
        .gesture(
            DragGesture(minimumDistance: 0)
                .updating($touching) { _, state, _ in state = true }
                .onChanged { _ in
                    guard !pressed else { return }
                    pressed = true
                    guard !countingDown else { return }
                    holdTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(380))
                        guard !Task.isCancelled, pressed else { return }
                        bursting = true
                        onBurstStart()
                    }
                }
                .onEnded { _ in
                    pressed = false
                    holdTask?.cancel()
                    holdTask = nil
                    if bursting {
                        bursting = false
                        onBurstEnd()
                    } else {
                        onTap()
                    }
                }
        )
        .onChange(of: touching) { _, isTouching in
            guard !isTouching else { return }
            // Safety net for a *cancelled* touch. Deferred one tick so a normal release is
            // handled by onEnded first (otherwise ending a burst could also fire a tap).
            DispatchQueue.main.async {
                holdTask?.cancel()
                holdTask = nil
                pressed = false
                if bursting {
                    bursting = false
                    onBurstEnd()
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Take photo")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onTap() }
    }
}

struct ThumbnailButton: View {
    let image: UIImage?
    let rotation: Angle
    var badgeCount: Int = 0
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.scale.combined(with: .opacity))
                        .id(ObjectIdentifier(image))
                } else {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 18))
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .frame(width: 52, height: 52)
            .background(Color.white.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.3), lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.black)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.yellow, in: Capsule())
                        .offset(x: 6, y: -6)
                }
            }
            .rotationEffect(rotation)
            .animation(.spring(response: 0.35, dampingFraction: 0.75), value: image.map { ObjectIdentifier($0) })
        }
        .buttonStyle(PressScaleStyle())
    }
}

struct PressScaleStyle: ButtonStyle {
    var scale: CGFloat = 0.88

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // The whole frame is tappable, not just the glyphs: transparent padding is
            // otherwise ignored by hit testing and taps fall through to the viewfinder.
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

struct PermissionView: View {
    var onOpenApp: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.aperture")
                .font(.system(size: 48, weight: .thin))
            Text("Camera access is off")
                .font(.title3.weight(.semibold))
            Text("Point & Shoot needs the camera to, well, shoot.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            #if APP_EXTENSION
            if let onOpenApp {
                Button("Open Point & Shoot", action: onOpenApp)
                    .buttonStyle(.borderedProminent)
                    .tint(.yellow)
                    .foregroundStyle(.black)
            }
            #else
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent)
            .tint(.tan)
            .foregroundStyle(.black)
            #endif
        }
        .foregroundStyle(.white)
        .padding()
    }
}

#if !APP_EXTENSION
private struct LockedHandoffModifier: ViewModifier {
    let onActivity: (NSUserActivity) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onContinueUserActivity(NSUserActivityTypeLockedCameraCapture, perform: onActivity)
        } else {
            content
        }
    }
}
#endif

/// All lenses at once: thin outlines in the widest lens's view showing the frame each
/// narrower lens will capture, labelled with its zoom (1×, 2).
struct AllLensesGuides: View {
    let guides: [(zoom: CGFloat, fraction: CGFloat)]
    /// The labels turn with the phone, like every other number on the camera screen.
    let rotation: Angle

    var body: some View {
        GeometryReader { geo in
            ForEach(guides, id: \.zoom) { g in
                let w = geo.size.width * g.fraction, h = geo.size.height * g.fraction
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .strokeBorder(Color.white.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    Text(LensZoom.label(g.zoom) + "×")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(Color.black.opacity(0.45), in: Capsule())
                        .rotationEffect(rotation)
                        .padding(4)
                }
                .frame(width: w, height: h)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
