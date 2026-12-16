import SwiftUI
import UIKit

extension EditRecipe {
    /// The crop tool's part of the grade (stored exactly as before).
    var cropState: CropState {
        get { CropState(crop: crop, straighten: straighten, quarterTurns: quarterTurns, flipped: flipped) }
        set {
            crop = newValue.crop
            straighten = newValue.straighten
            quarterTurns = newValue.quarterTurns
            flipped = newValue.flipped
        }
    }
}

/// The crop tool, like Photos': the crop box always fills the canvas, the rest of the photo
/// shows dimmed around it, and after every change the box and the photo spring together
/// so the box is centred and as large as it fits again.
///
/// It owns the live geometry (the box, where the photo is drawn, straighten) and drives the
/// canvas and the overlay directly, frame by frame (`CanvasPlacement`, `CropInteractionView`),
/// never through SwiftUI: only the panel's values (straighten, the aspect, Reset, Auto) are
/// observed. The canvas draws the graded photo before straighten and crop once into a bitmap
/// and turns, scales and moves that, so no gesture or animation re-renders the edit.
/// The grade is written (`onCommit`) when a gesture ends, never during it.
@MainActor
@Observable
final class CropController {
    // MARK: Observed by the panel

    /// Straighten as last set (degrees, clockwise). Not updated per animation frame.
    private(set) var straighten: Double = 0
    private(set) var aspect: CropAspect = .free
    /// The aspect preset's way round.
    private(set) var portrait = false
    /// Something differs from the full, upright photo: Photos shows Reset.
    private(set) var isModified = false
    /// The straighten that levels the horizon Vision found, if any.
    private(set) var autoAngle: Double?
    /// A quarter turn, flip or reset is animating (the panel's buttons wait).
    private(set) var animatingGeometry = false
    /// UI tests read the stored crop ("x,y,w,h", three decimals).
    private(set) var probe = "0.000,0.000,1.000,1.000"

    /// Auto is worth offering: the horizon is more than half a degree off level.
    var offersAuto: Bool {
        guard let autoAngle else { return false }
        return abs(autoAngle - straighten) > 0.5
    }

    // MARK: Hooks

    @ObservationIgnored let canvas = CanvasPlacement()
    @ObservationIgnored weak var overlay: CropInteractionView?
    /// Writes the crop into the grade.
    @ObservationIgnored var onCommit: (CropState) -> Void = { _ in }
    /// A change is starting (the editor pushes an undo step), once per edit.
    @ObservationIgnored var onBeginChange: () -> Void = {}
    @ObservationIgnored var reduceMotion = false

    // MARK: Live geometry (per frame, never observed)

    /// The stored geometry as last written (turns and flip always current).
    @ObservationIgnored private(set) var state = CropState.original
    @ObservationIgnored private(set) var crop = CropGeometry.full
    /// Where the (straightened) frame is drawn, in canvas points.
    @ObservationIgnored private(set) var frame = CGRect.zero
    @ObservationIgnored private(set) var liveStraighten: Double = 0
    /// The base image's aspect (the photo turned, before straighten).
    @ObservationIgnored private(set) var baseAspect: CGFloat = 1
    @ObservationIgnored private(set) var canvasSize = CGSize.zero
    /// The box's chrome (dim, border, handles): 0 entering and leaving, 1 at rest.
    @ObservationIgnored private(set) var reveal: CGFloat = 0
    @ObservationIgnored private(set) var fingersDown = false
    @ObservationIgnored private(set) var straightening = false
    @ObservationIgnored private(set) var isActive = false

    @ObservationIgnored private var pose: Pose?
    @ObservationIgnored private var pendingEnter = false
    @ObservationIgnored private var enterToken = 0
    @ObservationIgnored private var awaitingSwap = false
    @ObservationIgnored private var swapToken = 0
    @ObservationIgnored private var editOpen = false
    @ObservationIgnored private var settleTask: Task<Void, Never>?

    // Gestures.
    private enum Mode: Equatable { case none, resize(CropHandle, start: CGRect), content }
    @ObservationIgnored private var mode = Mode.none
    @ObservationIgnored private var gestureBox = CGRect.zero
    @ObservationIgnored private var rawFrame = CGRect.zero
    @ObservationIgnored private var edgeHits = 0
    @ObservationIgnored private var contentPastEdge = false
    @ObservationIgnored private var straightenStart: (angle: Double, crop: CGRect, box: CGRect)?
    @ObservationIgnored private var implicitStraighten = false

    // Animation.
    private struct Pose {
        var placement: CropPlacement
        var quad: CropQuad
    }
    private enum Track {
        case standard(frame: (CGRect, CGRect), crop: (CGRect, CGRect), angle: (Double, Double), reveal: (CGFloat, CGFloat))
        /// A turn, flip or reset: the old image and box carried along a placement. `follow`
        /// draws the old crop through it (the box turns with the photo); otherwise the box
        /// morphs from one rect to the other.
        case pose(from: Pose, to: Pose, follow: (crop: CGRect, straighten: Double, aspect: CGFloat)?)
    }
    private struct Animation {
        var track: Track
        var start: CFTimeInterval
        var duration: Double
        var spring: Bool
        var completion: (() -> Void)?
    }
    @ObservationIgnored private var animation: Animation?
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var linkTarget: DisplayLinkTarget?

    /// Photos' feel: a quick spring with a trace of overshoot.
    static let springResponse = 0.42
    static let springDamping = 0.86
    /// The beat after a resize before the box springs back to fill the canvas.
    static let settleDelay = 0.45
    /// Margins around the resting box (handles and their touch zones fit inside).
    static let margin = CGSize(width: 26, height: 24)
    /// The smallest box on screen.
    static let minBox: CGFloat = 60
    /// A resize keeps the box this far inside the canvas.
    static let dragInset: CGFloat = 8
    /// Half a handle's touch zone (44 pt or more, like Photos).
    static let touchZone: CGFloat = 24

    init() {
        canvas.contentChanged = { [weak self] _ in self?.finishSwap() }
    }

    // MARK: Derived

    private var area: CGRect {
        CGRect(origin: .zero, size: canvasSize).insetBy(dx: Self.margin.width, dy: Self.margin.height)
    }
    private var wholeCanvas: CGRect { CGRect(origin: .zero, size: canvasSize) }
    private func fitted(_ c: CGRect, aspect: CGFloat? = nil) -> CGRect {
        CropGeometry.fittedFrame(crop: c, aspect: aspect ?? baseAspect, in: area)
    }
    var box: CGRect { CropGeometry.box(crop: crop, frame: frame) }
    /// The box as the overlay draws it (a quadrilateral while a turn or flip animates).
    var displayQuad: CropQuad { pose?.quad ?? CropQuad(rect: box) }
    /// Handles and grids show on an upright box at rest.
    var showsHandles: Bool { pose == nil && isActive }
    private var ready: Bool { isActive && canvasSize.width > 0 && !animatingGeometry && !awaitingSwap }
    private var lockedAspect: CGFloat? {
        aspect.ratio(imageAspect: baseAspect, portrait: portrait).map { $0 / baseAspect }
    }

    // MARK: Entering and leaving

    /// Crop opens: the cropped photo opens out to the whole photo, dimmed around the box
    /// where the crop was.
    func enter(_ s: CropState, baseAspect a: CGFloat) {
        stopAnimation()
        cancelSettle()
        isActive = true
        awaitingSwap = false
        pose = nil
        load(s, baseAspect: a)
        guard canvasSize.width > 0 else { pendingEnter = true; return }
        startEnter()
    }

    private func startEnter() {
        pendingEnter = false
        // Where the cropped photo was: fitted into the whole canvas, no chrome.
        frame = CropGeometry.fittedFrame(crop: crop, aspect: baseAspect, in: wholeCanvas)
        reveal = 0
        render()
        guard !reduceMotion else {
            frame = fitted(crop)
            reveal = 1
            render()
            return
        }
        // Once the canvas has the photo's bitmap (or a moment has passed), so the
        // animation never renders the edit per frame.
        enterToken += 1
        let token = enterToken
        canvas.rasterReady = { [weak self] in self?.runEnter(token) }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(0.6))
            self?.runEnter(token)
        }
    }

    private func runEnter(_ token: Int) {
        guard token == enterToken, isActive else { return }
        enterToken += 1
        canvas.rasterReady = nil
        guard animation == nil, !fingersDown else { return }
        run(.standard(frame: (frame, fitted(crop)), crop: (crop, crop),
                      angle: (liveStraighten, liveStraighten), reveal: (reveal, 1)))
    }

    /// Leaving Crop (another tool, ✓): the box's piece of photo grows to fill the canvas and
    /// the dim fades, ending exactly where the cropped photo will be drawn.
    func leave(completion: @escaping () -> Void) {
        guard isActive else { completion(); return }
        cancelSettle()
        if animatingGeometry || awaitingSwap {
            // A turn still animating is dropped (nothing is stored until it lands); one
            // waiting for its new image is stored already and just stops waiting.
            stopAnimation()
            pose = nil
            awaitingSwap = false
            animatingGeometry = false
        }
        stopAnimation()
        straightening = false
        straightenStart = nil
        mode = .none
        let target = CropGeometry.settled(crop)
        if editOpen || target != state.crop || liveStraighten != state.straighten { commit(target) }
        crop = target
        guard canvasSize.width > 0, !reduceMotion else { deactivate(); completion(); return }
        let end = CropGeometry.fittedFrame(crop: crop, aspect: baseAspect, in: wholeCanvas)
        run(.standard(frame: (frame, end), crop: (crop, crop), angle: (liveStraighten, liveStraighten),
                      reveal: (reveal, 0)), spring: false, duration: 0.26) { [weak self] in
            self?.deactivate()
            completion()
        }
    }

    /// Writes any pending change now (✓ or export while in Crop).
    func commitNow() {
        guard isActive else { return }
        cancelSettle()
        let target = CropGeometry.settled(crop)
        if editOpen || target != state.crop || liveStraighten != state.straighten { commit(target) }
    }

    private func deactivate() {
        isActive = false
        enterToken += 1
        canvas.rasterReady = nil
        overlay?.refresh()
        // The canvas's placement is dropped by SwiftUI with the tool switch, in the same
        // update that hands it the cropped photo.
    }

    private func load(_ s: CropState, baseAspect a: CGFloat) {
        state = s
        crop = CropGeometry.clamped(s.crop)
        liveStraighten = s.straighten
        if straighten != s.straighten { straighten = s.straighten }
        baseAspect = a > 0 ? a : 1
        editOpen = false
        updatePanel()
    }

    /// The grade changed from outside (undo, a reset from the menu, a paste, loading).
    func sync(_ s: CropState, baseAspect a: CGFloat) {
        guard isActive, !animatingGeometry, !awaitingSwap else { return }
        guard s != state || abs(a - baseAspect) > 1e-6 else { return }
        stopAnimation()
        cancelSettle()
        load(s, baseAspect: a)
        guard canvasSize.width > 0 else { pendingEnter = true; return }
        if pendingEnter { startEnter(); return }
        frame = fitted(crop)
        reveal = 1
        render()
    }

    func setCanvas(_ size: CGSize) {
        guard size != canvasSize, size.width > 0, size.height > 0 else { return }
        canvasSize = size
        guard isActive else { return }
        if pendingEnter { startEnter(); return }
        if animation == nil, !fingersDown, pose == nil {
            frame = fitted(crop)
            render()
        }
    }

    func setHorizon(_ degrees: Double?) {
        if autoAngle != degrees { autoAngle = degrees }
    }

    // MARK: Panel actions

    func setAspect(_ a: CropAspect) {
        guard ready else { return }
        Haptics.selectionChanged()
        aspect = a
        // Its natural way round: Original as the photo is; the rest as the crop is now.
        if a == .original {
            portrait = baseAspect < 1
        } else if a.hasOrientation {
            portrait = CropGeometry.pixelAspect(of: crop, aspect: baseAspect) < 1
        }
        applyAspect(within: CropGeometry.settled(crop))
    }

    func toggleOrientation() {
        guard ready, aspect.hasOrientation else { return }
        Haptics.selectionChanged()
        portrait.toggle()
        // The other way round, centred where the crop is, as large as the photo allows.
        let c = CropGeometry.settled(crop)
        var whole = CropGeometry.full
        whole.origin = CGPoint(x: c.midX - 0.5, y: c.midY - 0.5)
        applyAspect(within: whole)
    }

    /// The largest box of the chosen aspect centred in `region`; then the fill.
    private func applyAspect(within region: CGRect) {
        guard let na = lockedAspect else { return }   // Freeform: nothing moves
        stopAnimation()
        cancelSettle()
        var target = CropGeometry.centered(aspect: na, in: region)
        target = CropGeometry.clamped(target)
        guard target != crop else { return }
        markChanged()
        commit(target)
        run(.standard(frame: (frame, frame), crop: (crop, target), angle: (liveStraighten, liveStraighten),
                      reveal: (reveal, 1)), spring: false, duration: 0.22) { [weak self] in
            self?.settle(after: 0.05)
        }
    }

    /// Photos' rotate: a quarter turn counter-clockwise, the box turning with the photo.
    func rotate() {
        guard ready else { return }
        Haptics.impact(.light)
        animateGeometry(to: CropGeometry.rotatedCounterClockwise(currentState, aspect: baseAspect), follow: true)
    }

    /// Photos' flip: mirrored left ↔ right, the photo turning over like a card.
    func flip() {
        guard ready else { return }
        Haptics.impact(.light)
        animateGeometry(to: CropGeometry.flippedHorizontally(currentState, aspect: baseAspect), follow: true)
    }

    /// Back to the whole, upright, unflipped photo (crops are never destructive).
    func reset() {
        guard ready else { return }
        Haptics.impact(.medium)
        aspect = .free
        let s0 = currentState
        if s0.turns == 0 && !s0.flipped {
            stopAnimation()
            cancelSettle()
            markChanged()
            let full = CropGeometry.full
            run(.standard(frame: (frame, fitted(full)), crop: (crop, full), angle: (liveStraighten, 0),
                          reveal: (reveal, 1))) { [weak self] in
                self?.commit(full)
            }
        } else {
            animateGeometry(to: .original, follow: false)
        }
    }

    /// Levels the horizon Vision found, keeping the crop inside the photo.
    func autoStraighten() {
        guard ready, let target = autoAngle else { return }
        Haptics.impact(.light)
        stopAnimation()
        cancelSettle()
        markChanged()
        let c = CropGeometry.straightened(CropGeometry.settled(crop), from: liveStraighten, to: target, aspect: baseAspect)
        run(.standard(frame: (frame, fitted(c)), crop: (crop, c), angle: (liveStraighten, target),
                      reveal: (reveal, 1))) { [weak self] in
            self?.commit(c)
        }
    }

    private var currentState: CropState {
        var s = state
        s.crop = CropGeometry.settled(crop)
        s.straighten = liveStraighten
        return s
    }

    private func animateGeometry(to s1: CropState, follow: Bool) {
        stopAnimation()
        cancelSettle()
        markChanged()
        let s0 = currentState
        let m = CropGeometry.mapping(from: s0, to: s1)
        let a1 = CropGeometry.aspect(baseAspect, after: m)
        let f1 = fitted(s1.crop, aspect: a1)
        let p1 = CropGeometry.placement(frame: f1, straighten: s1.straighten, aspect: a1)
        let from = Pose(placement: CropGeometry.placement(frame: frame, straighten: liveStraighten, aspect: baseAspect),
                        quad: CropQuad(rect: box))
        let to = Pose(placement: CropGeometry.equivalentPlacement(p1, map: m, oldAspect: baseAspect),
                      quad: CropQuad(rect: CropGeometry.box(crop: s1.crop, frame: f1)))
        let carried: (crop: CGRect, straighten: Double, aspect: CGFloat)?
        if follow { carried = (crop: s0.crop, straighten: s0.straighten, aspect: baseAspect) } else { carried = nil }
        animatingGeometry = true
        reveal = max(reveal, 1)
        run(.pose(from: from, to: to, follow: carried)) { [weak self] in
            guard let self else { return }
            // The new geometry, still drawn on the old image (the end pose looks exactly the
            // same) until the canvas has the new one.
            self.awaitingSwap = true
            self.swapToken += 1
            let token = self.swapToken
            // A locked aspect turns with the photo.
            if follow, m.swapsAxes, self.aspect.hasOrientation { self.portrait.toggle() }
            self.load(s1, baseAspect: a1)
            self.editOpen = true
            self.frame = f1
            self.commit(s1.crop)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(0.6))
                if self?.swapToken == token { self?.finishSwap() }
            }
        }
    }

    /// The canvas has the new image (or it's taken too long): draw it with the plain placement.
    private func finishSwap() {
        guard awaitingSwap else { return }
        awaitingSwap = false
        pose = nil
        // Called during SwiftUI's update of the canvas: observed state changes after it.
        Task { @MainActor [weak self] in self?.animatingGeometry = false }
        render()
    }

    // MARK: Straighten

    func beginStraighten() {
        guard ready else { return }
        stopAnimation()
        cancelSettle()
        guard !straightening else { return }
        straightening = true
        let c = CropGeometry.settled(crop)
        crop = c
        straightenStart = (liveStraighten, c, CropGeometry.box(crop: c, frame: frame))
        overlay?.fingersChanged()
    }

    /// The dial: the photo turns (and grows just enough) about the box's centre while the box
    /// stays still; the crop is kept inside the photo.
    func setStraighten(_ degrees: Double) {
        if !straightening {
            beginStraighten()
            implicitStraighten = straightening
        }
        guard let start = straightenStart else { return }
        if degrees == liveStraighten { return }
        if abs(degrees) < 0.001 && abs(liveStraighten) >= 0.001 { Haptics.impact(.medium) }   // the detent at 0°
        markChanged()
        crop = CropGeometry.straightened(start.crop, from: start.angle, to: degrees, aspect: baseAspect)
        liveStraighten = degrees
        straighten = degrees
        frame = CropGeometry.frame(box: start.box, crop: crop)
        render()
        if implicitStraighten { endStraighten() }
    }

    func endStraighten() {
        guard straightening else { return }
        straightening = false
        straightenStart = nil
        implicitStraighten = false
        overlay?.fingersChanged()
        if editOpen { commit(CropGeometry.settled(crop)) }
        settle(after: Self.settleDelay)
    }

    // MARK: Gestures (from `CropInteractionView`)

    /// The first finger came down, or the last one lifted.
    func fingers(down: Bool) {
        guard isActive else { return }
        if down {
            guard !fingersDown else { return }
            fingersDown = true
            cancelSettle()
            // Caught mid-spring: hold it where it is (not a turn: that must finish).
            if animation != nil, pose == nil, !animatingGeometry { stopAnimation() }
            overlay?.fingersChanged()
        } else {
            guard fingersDown else { return }
            fingersDown = false
            mode = .none
            overlay?.fingersChanged()
            let edited = editOpen
            let target = CropGeometry.settled(crop)
            if edited { commit(target) }
            // Pushed past the photo (or a spring caught mid-way): spring back now; after an
            // edit, Photos' beat first.
            settle(after: edited && target == crop ? Self.settleDelay : 0)
        }
    }

    /// Which handle (if any) a touch at `p` grabs: corners first, then the whole of each edge.
    func handle(at p: CGPoint) -> CropHandle? {
        guard showsHandles else { return nil }
        let r = box
        let t = Self.touchZone
        guard p.x >= r.minX - t, p.x <= r.maxX + t, p.y >= r.minY - t, p.y <= r.maxY + t else { return nil }
        let dl = abs(p.x - r.minX), dr = abs(p.x - r.maxX), dt = abs(p.y - r.minY), db = abs(p.y - r.maxY)
        let horizontal: Int = (dl <= t || dr <= t) ? (dl <= dr ? -1 : 1) : 0
        let vertical: Int = (dt <= t || db <= t) ? (dt <= db ? -1 : 1) : 0
        switch (horizontal, vertical) {
        case (-1, -1): return .topLeft
        case (1, -1): return .topRight
        case (-1, 1): return .bottomLeft
        case (1, 1): return .bottomRight
        case (-1, 0): return .left
        case (1, 0): return .right
        case (0, -1): return .top
        case (0, 1): return .bottom
        default: return nil
        }
    }

    func beginResize(_ h: CropHandle) {
        guard ready, !straightening else { return }
        stopAnimation()
        cancelSettle()
        let c = CropGeometry.settled(crop)
        crop = c
        mode = .resize(h, start: c)
        edgeHits = photoEdges(c)
    }

    /// The finger has moved `t` points since the resize began: only the box changes.
    func resize(by t: CGPoint) {
        guard case let .resize(h, start) = mode, frame.width > 0, frame.height > 0 else { return }
        let inset = Self.dragInset
        let canvasInFrame = CGRect(x: (inset - frame.minX) / frame.width, y: (inset - frame.minY) / frame.height,
                                   width: (canvasSize.width - 2 * inset) / frame.width,
                                   height: (canvasSize.height - 2 * inset) / frame.height)
        let bounds = CropGeometry.full.intersection(canvasInFrame)
        let r = CropGeometry.resize(start, handle: h, dx: t.x / frame.width, dy: t.y / frame.height,
                                    aspect: lockedAspect, bounds: bounds.isNull ? CropGeometry.full : bounds,
                                    minSize: CGSize(width: Self.minBox / frame.width, height: Self.minBox / frame.height))
        // A tap on the photo's edge when the box reaches it.
        let hits = photoEdges(r)
        if hits & ~edgeHits != 0 { Haptics.impact(.light) }
        edgeHits = hits
        guard r != crop else { return }
        markChanged()
        crop = r
        render()
    }

    /// Bits for the photo edges `r` touches (left, top, right, bottom).
    private func photoEdges(_ r: CGRect) -> Int {
        let e: CGFloat = 1e-4
        return (r.minX <= e ? 1 : 0) | (r.minY <= e ? 2 : 0) | (r.maxX >= 1 - e ? 4 : 0) | (r.maxY >= 1 - e ? 8 : 0)
    }

    /// One finger inside the box, or a pinch: the photo moves under the fixed box.
    func beginContent() {
        guard ready, !straightening else { return }
        stopAnimation()
        cancelSettle()
        if mode == .content { return }
        mode = .content
        gestureBox = box
        rawFrame = frame
        contentPastEdge = false
    }

    func pan(by d: CGPoint) {
        guard mode == .content else { return }
        rawFrame = rawFrame.offsetBy(dx: d.x, dy: d.y)
        applyContent()
    }

    /// Pinch by `k` about `p` (view points): zooming in tightens the crop, out loosens it.
    func pinch(by k: CGFloat, at p: CGPoint) {
        guard mode == .content, k > 0, k.isFinite else { return }
        rawFrame = CropGeometry.zoomed(frame: rawFrame, by: k, about: p)
        applyContent()
    }

    private func applyContent() {
        let raw = CropGeometry.crop(box: gestureBox, frame: rawFrame)
        let shown = CropGeometry.rubberBanded(raw)
        let past = CropGeometry.settled(raw) != raw
        if past && !contentPastEdge { Haptics.impact(.light) }
        contentPastEdge = past
        markChanged()
        crop = shown
        frame = CropGeometry.frame(box: gestureBox, crop: shown)
        render()
    }

    // MARK: Settling

    private func markChanged() {
        guard !editOpen else { return }
        editOpen = true
        onBeginChange()
    }

    private func commit(_ c: CGRect) {
        var s = state
        s.crop = c
        s.straighten = liveStraighten
        editOpen = false
        // Recorded before the grade changes, so the editor's sync recognises its own write.
        state = s
        if straighten != s.straighten { straighten = s.straighten }
        updatePanel()
        onCommit(s)
    }

    private func updatePanel() {
        let modified = !state.isOriginal
        if isModified != modified { isModified = modified }
        let c = state.crop
        let p = String(format: "%.3f,%.3f,%.3f,%.3f", c.minX, c.minY, c.width, c.height)
        if probe != p { probe = p }
    }

    private func settle(after delay: Double) {
        cancelSettle()
        settleTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            self?.settleNow()
        }
    }

    private func cancelSettle() {
        settleTask?.cancel()
        settleTask = nil
    }

    /// Photos' signature move: the box re-centres and grows to fill the canvas, and the photo
    /// zooms and pans with it, so the same piece of photo stays under the box throughout.
    private func settleNow() {
        guard isActive, !fingersDown, !straightening, !animatingGeometry, !awaitingSwap else { return }
        let target = CropGeometry.settled(crop)
        if target != state.crop { commit(target) }
        let f = fitted(target)
        guard !(close(f, frame, 0.25) && close(target, crop, 1e-5) && reveal > 0.999) else { return }
        run(.standard(frame: (frame, f), crop: (crop, target), angle: (liveStraighten, liveStraighten),
                      reveal: (reveal, 1)))
    }

    /// Within `tolerance` on every side (points for frames, normalized units for crops).
    private func close(_ a: CGRect, _ b: CGRect, _ tolerance: CGFloat) -> Bool {
        abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance
            && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
    }

    // MARK: Animation

    private func run(_ track: Track, spring: Bool = true, duration: Double = 0.3,
                     completion: (() -> Void)? = nil) {
        stopAnimation()
        if reduceMotion {
            apply(track, 1)
            render()
            completion?()
            return
        }
        let d = spring ? CropGeometry.springDuration(response: Self.springResponse, damping: Self.springDamping) : duration
        animation = Animation(track: track, start: CACurrentMediaTime(), duration: d, spring: spring, completion: completion)
        let target = DisplayLinkTarget { [weak self] in
            MainActor.assumeIsolated { self?.step() }
        }
        let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.tick))
        link.add(to: .main, forMode: .common)
        linkTarget = target
        self.link = link
    }

    private func stopAnimation() {
        link?.invalidate()
        link = nil
        linkTarget = nil
        animation = nil
    }

    private func step() {
        guard let a = animation else { stopAnimation(); return }
        let t = CACurrentMediaTime() - a.start
        let done = t >= a.duration
        let p: Double
        if done {
            p = 1
        } else if a.spring {
            p = CropGeometry.spring(t, response: Self.springResponse, damping: Self.springDamping)
        } else {
            let x = t / a.duration
            p = 1 - pow(1 - x, 3)   // ease-out cubic
        }
        apply(a.track, CGFloat(p))
        render()
        if done {
            let completion = a.completion
            stopAnimation()
            completion?()
        }
    }

    private func apply(_ track: Track, _ p: CGFloat) {
        switch track {
        case let .standard(f, c, angle, r):
            frame = CropGeometry.lerp(f.0, f.1, p)
            crop = CropGeometry.lerp(c.0, c.1, p)
            liveStraighten = angle.0 + (angle.1 - angle.0) * Double(p)
            reveal = CropGeometry.lerp(r.0, r.1, min(max(p, 0), 1))
            pose = nil
        case let .pose(from, to, follow):
            let placement = CropPlacement.lerp(from.placement, to.placement, p)
            let quad = follow.map {
                CropGeometry.quad(crop: $0.crop, straighten: $0.straighten, aspect: $0.aspect, through: placement)
            } ?? CropQuad.lerp(from.quad, to.quad, p)
            pose = Pose(placement: placement, quad: quad)
        }
    }

    // MARK: Drawing

    /// Pushes the current geometry to the canvas and the overlay (no SwiftUI involved).
    private func render() {
        guard isActive else { return }
        canvas.set(pose?.placement ?? CropGeometry.placement(frame: frame, straighten: liveStraighten, aspect: baseAspect))
        overlay?.refresh()
    }
}

/// CADisplayLink retains its target; this keeps the controller out of that cycle.
final class DisplayLinkTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func tick() { action() }
}
