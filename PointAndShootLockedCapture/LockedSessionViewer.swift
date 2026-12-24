import SwiftUI

/// Full-screen viewer for photos taken during THIS locked session.
/// Supports horizontal paging (with a "See All Photos" placeholder page to the left of the
/// oldest session photo so you can swipe left or tap to unlock your full library), Photos-style
/// pinch/double-tap zoom (`ZoomableImageView`), swipe-down to return to shooting, deleting bad
/// shots before import, and unlocking into the main app to edit or browse the full library.
struct LockedSessionViewer: View {
    let store: LockedShotStore
    let camera: CameraController
    let onOpenApp: (LockedCaptureHandoff.Destination, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: String?
    /// The thumbnail under the filmstrip's middle frame (follows `selectedID`, and sets it
    /// while the strip is dragged).
    @State private var stripID: String?
    @State private var awaitingCapture: Bool
    @State private var chromeHidden = false
    @State private var dragY: CGFloat = 0
    @State private var pageZoomed = false
    @State private var pinchedDuringDrag = false
    @State private var lastMultiTouch = Date.distantPast
    @State private var confirmDelete: LockedShot?
    @GestureState private var dismissDragActive = false

    private static let seeAllID = "locked.seeAll"
    private static let pendingID = "locked.pending"
    private var recentlyPinched: Bool { Date().timeIntervalSince(lastMultiTouch) < 0.6 }

    init(store: LockedShotStore, camera: CameraController,
         onOpenApp: @escaping (LockedCaptureHandoff.Destination, String?) -> Void) {
        self.store = store
        self.camera = camera
        self.onOpenApp = onOpenApp
        let waiting = camera.capturesInFlight > 0
        _awaitingCapture = State(initialValue: waiting)
        _selectedID = State(initialValue: waiting ? Self.pendingID
                            : (store.newest?.id.uuidString ?? Self.seeAllID))
    }

    private var selectedShot: LockedShot? {
        guard let selectedID, let id = UUID(uuidString: selectedID) else { return nil }
        return store.shot(id)
    }

    private var selectedIndex: Int? {
        guard let shot = selectedShot else { return nil }
        return store.shots.firstIndex(of: shot)
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(1 - min(Double(dragY) / 400, 0.7))
                .ignoresSafeArea()

            pager
                .offset(y: dragY)
                .scaleEffect(1 - min(dragY / 2400, 0.12))

            if !chromeHidden && dragY == 0 {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    if !store.shots.isEmpty {
                        bottomBar
                    }
                }
                .transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(chromeHidden)
        .confirmationDialog("Delete this photo?", isPresented: Binding(
            get: { confirmDelete != nil },
            set: { if !$0 { confirmDelete = nil } }
        ), titleVisibility: .visible) {
            Button("Delete Photo", role: .destructive) {
                if let shot = confirmDelete { delete(shot) }
                confirmDelete = nil
            }
        } message: {
            Text("This photo won't be imported into your library.")
        }
        .onChange(of: camera.capturesInFlight) { _, inFlight in
            if awaitingCapture && inFlight == 0 {
                awaitingCapture = false
                if selectedID == Self.pendingID || selectedID == nil {
                    selectedID = store.newest?.id.uuidString ?? Self.seeAllID
                }
            }
        }
        .onChange(of: store.shots.map(\.id)) { _, ids in
            if awaitingCapture, let last = ids.last, camera.capturesInFlight == 0 {
                awaitingCapture = false
                selectedID = last.uuidString
            } else if selectedID == nil {
                selectedID = ids.last?.uuidString ?? Self.seeAllID
            }
        }
        .onChange(of: pageZoomed) { _, zoomed in
            if zoomed, dragY != 0 { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragY = 0 } }
        }
        .onChange(of: dismissDragActive) { _, active in
            guard !active else { return }
            if dragY != 0 {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragY = 0 }
            }
        }
        .onChange(of: selectedID) { _, _ in
            pageZoomed = false
            pinchedDuringDrag = false
        }
    }

    // MARK: - Pager

    private var pager: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                LockedSeeAllPage(hasSessionShots: !store.shots.isEmpty) {
                    Haptics.impact(.light)
                    onOpenApp(.library, nil)
                }
                .containerRelativeFrame(.horizontal)
                .id(Self.seeAllID)

                ForEach(store.shots) { shot in
                    let id = shot.id.uuidString
                    LockedShotPage(
                        shot: shot,
                        store: store,
                        renderer: camera.renderer,
                        isCurrent: id == selectedID,
                        onTap: { withAnimation(.easeOut(duration: 0.2)) { chromeHidden.toggle() } },
                        onZoom: { scale in
                            guard id == selectedID else { return }
                            let zoomed = scale > 1.01
                            if zoomed != pageZoomed { pageZoomed = zoomed }
                            if zoomed { pinchedDuringDrag = true }
                        },
                        onTouches: { multi in
                            if multi {
                                lastMultiTouch = Date()
                                pinchedDuringDrag = true
                                if dragY != 0 { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragY = 0 } }
                            } else {
                                pinchedDuringDrag = false
                            }
                        }
                    )
                    .containerRelativeFrame(.horizontal)
                    .id(id)
                }
                if awaitingCapture {
                    LockedPendingPage(image: camera.lastThumbnail)
                        .containerRelativeFrame(.horizontal)
                        .id(Self.pendingID)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $selectedID)
        .scrollDisabled(pageZoomed)
        .ignoresSafeArea()
        .simultaneousGesture(
            DragGesture(minimumDistance: 14)
                .updating($dismissDragActive) { _, state, _ in state = true }
                .onChanged { value in
                    guard !pageZoomed, !pinchedDuringDrag, !recentlyPinched else { return }
                    let dy = value.translation.height
                    let dx = abs(value.translation.width)
                    if dy > 0 && dy > dx * 1.3 {
                        dragY = dy
                    }
                }
                .onEnded { value in
                    if pageZoomed || pinchedDuringDrag || recentlyPinched {
                        if dragY != 0 { withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragY = 0 } }
                        return
                    }
                    if dragY > 90 || (dragY > 30 && value.predictedEndTranslation.height > 200) {
                        dismiss()
                    } else {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { dragY = 0 }
                    }
                }
        )
    }

    // MARK: - Chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                Haptics.impact(.light)
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Back to camera")

            Spacer()

            if let shot = selectedShot, let index = selectedIndex {
                VStack(spacing: 2) {
                    let lookName = Look.named(shot.lookID)?.name
                    let headline = [shot.kindLabel, lookName, "\(index + 1) of \(store.shots.count)"]
                        .compactMap { $0 }
                        .joined(separator: " · ")
                    Text(headline)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .monospacedDigit()
                    if !shot.exposureLine.isEmpty {
                        Text(shot.exposureLine)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .monospacedDigit()
                    }
                }
            } else if selectedID == Self.seeAllID {
                Text("Library")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }

            Spacer()
            Color.clear.frame(width: 44, height: 44)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .background(
            LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
        )
    }

    private var bottomBar: some View {
        VStack(spacing: 12) {
            filmstrip
                .frame(height: 50)

            HStack {
                Button {
                    Haptics.impact(.light)
                    onOpenApp(.library, nil)
                } label: {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel("Open Library in app")

                Spacer()

                if let shot = selectedShot {
                    Button {
                        Haptics.impact(.light)
                        onOpenApp(.edit, shot.fileName)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 15, weight: .semibold))
                            Text("Edit")
                                .font(.system(size: 15, weight: .semibold))
                            Image(systemName: "lock.open.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .opacity(0.75)
                        }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 18)
                        .frame(height: 44)
                        .background(Color.tan, in: Capsule())
                    }
                    .buttonStyle(PressScaleStyle(scale: 0.94))
                    .accessibilityLabel("Edit in Point & Shoot")
                }

                Spacer()

                Button {
                    if let shot = selectedShot {
                        Haptics.impact(.light)
                        confirmDelete = shot
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(PressScaleStyle())
                .disabled(selectedShot == nil)
                .opacity(selectedShot == nil ? 0.35 : 1)
                .accessibilityLabel("Delete photo")
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 10)
        }
        .padding(.top, 16)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
        )
    }

    /// The roll below the photo, like the app's: drag it and the photo follows the thumbnail
    /// under the fixed frame in the middle (it used to scroll without changing the photo).
    /// Tap a thumbnail to bring it to the middle; tap the lock card there to open the library.
    private var filmstrip: some View {
        let cell = CGSize(width: 40, height: 46)
        return GeometryReader { geo in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 4) {
                    ZStack {
                        Color.white.opacity(0.14)
                        Image(systemName: "lock.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .frame(width: cell.width, height: cell.height)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if stripID == Self.seeAllID {
                            Haptics.selectionChanged()
                            onOpenApp(.library, nil)
                        } else {
                            withAnimation(.snappy) { stripID = Self.seeAllID }
                        }
                    }
                    .id(Self.seeAllID)
                    .accessibilityLabel("See all photos")

                    ForEach(store.shots) { shot in
                        let id = shot.id.uuidString
                        ZStack {
                            Color(white: 0.12)
                            if let thumb = shot.thumbnail {
                                Image(uiImage: thumb).resizable().scaledToFill()
                            }
                        }
                        .frame(width: cell.width, height: cell.height)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation(.snappy) { stripID = id } }
                        .id(id)
                    }
                }
                .scrollTargetLayout()
            }
            // Room for the first and last thumbnails to reach the middle.
            .contentMargins(.horizontal, max(0, (geo.size.width - cell.width) / 2), for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $stripID, anchor: .center)
            .overlay {
                // The fixed selection frame the roll moves under.
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.white, lineWidth: 2)
                    .frame(width: cell.width + 4, height: cell.height + 4)
                    .shadow(color: .black.opacity(0.6), radius: 3)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: cell.height + 6)
        .onAppear { stripID = Self.stripItem(selectedID) ?? stripID }
        // Strip → photo, live while dragging.
        .onChange(of: stripID) { _, id in
            guard let id, id != selectedID else { return }
            Haptics.selectionChanged()
            selectedID = id
        }
        // Photo → strip (swiping the photo, a new shot, a delete).
        .onChange(of: selectedID) { _, id in
            guard let item = Self.stripItem(id), item != stripID else { return }
            withAnimation(.snappy) { stripID = item }
        }
    }

    /// The strip's item for a selection (the pending "Developing…" page has none).
    private static func stripItem(_ id: String?) -> String? {
        id == pendingID ? nil : id
    }

    private func delete(_ shot: LockedShot) {
        let oldIndex = store.shots.firstIndex(of: shot)
        store.delete(shot)
        if store.shots.isEmpty {
            selectedID = Self.seeAllID
        } else if let i = oldIndex {
            let nextIndex = min(i, store.shots.count - 1)
            selectedID = store.shots[nextIndex].id.uuidString
        } else {
            selectedID = store.newest?.id.uuidString ?? Self.seeAllID
        }
    }
}

// MARK: - Pages

/// Placeholder "See All Photos" photo card on the left edge of the locked session roll.
/// Tap to unlock and open the full library in Point & Shoot.
private struct LockedSeeAllPage: View {
    let hasSessionShots: Bool
    let onUnlock: () -> Void

    var body: some View {
        Button(action: onUnlock) {
            ZStack {
                Color.black
                VStack(spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
                            )
                        VStack(spacing: 14) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.system(size: 46, weight: .thin))
                                .foregroundStyle(.white.opacity(0.85))
                            Text("See All Photos")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                            Text(hasSessionShots
                                 ? "Unlock iPhone to view earlier photos and edit your library."
                                 : "Photos taken while locked appear here. Unlock to view your full library.")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.65))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                            Label("Unlock & Open Library", systemImage: "lock.open.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 20).padding(.vertical, 11)
                                .background(Color.tan, in: Capsule())
                                .padding(.top, 4)
                        }
                        .padding(.vertical, 32)
                    }
                    .aspectRatio(3.0 / 4.0, contentMode: .fit)
                    .padding(.horizontal, 28)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("See all photos. Unlock to open library.")
    }
}

private struct LockedPendingPage: View {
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
            }
            VStack(spacing: 10) {
                ProgressView().tint(.white).controlSize(.large)
                Text("Saving…").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            }
        }
    }
}

private struct LockedShotPage: View {
    let shot: LockedShot
    let store: LockedShotStore
    let renderer: PreviewRenderer
    var isCurrent: Bool
    var onTap: () -> Void
    var onZoom: (CGFloat) -> Void
    var onTouches: (Bool) -> Void

    @State private var displayImage: UIImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image = displayImage ?? shot.thumbnail {
                    ZoomableImageView(
                        image: image,
                        pixelSize: shot.pixelSize,
                        isCurrent: isCurrent,
                        onTap: onTap,
                        onZoom: onZoom,
                        onTouches: onTouches
                    )
                    .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    ProgressView().tint(.white)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onTap)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .task(id: "\(shot.id)-\(isCurrent)") {
                if isCurrent {
                    if displayImage == nil {
                        displayImage = await store.loadDisplayImage(for: shot, renderer: renderer)
                    }
                } else {
                    // Release off-screen full preview bitmaps so extension RAM stays low.
                    displayImage = nil
                }
            }
            .onDisappear { displayImage = nil }
        }
    }
}
