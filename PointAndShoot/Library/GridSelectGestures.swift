import SwiftUI
import UIKit

/// Long-press and sweep selection for the library grid, like Photos:
/// - **Hold a photo** (Select mode or not) to select it; keep the finger down and drag to
///   select every photo between it and the finger.
/// - **In Select mode, sweep sideways** across photos to select (or deselect) a run of them.
///   A vertical drag still scrolls.
///
/// These are UIKit recognizers on the grid's own `UIScrollView` (found from a view placed
/// inside its content), not SwiftUI gestures on the cells: SwiftUI drag and long-press
/// gestures inside a `ScrollView` either block scrolling or are cancelled by it, depending
/// on the iOS version. The scroll view's pan waits for the sweep to fail, and the sweep
/// fails at once unless it's a sideways drag in Select mode, so scrolling is unchanged.
/// Points are in window coordinates (the grid's cells report `.global` frames).
///
/// While either is selecting, a finger near the top or bottom edge scrolls the grid, faster
/// the closer it gets (`GridAutoScroll`), and the run keeps following the finger over the
/// photos scrolling under it, like Photos (the owner: "it doesn't scroll select like iphone
/// does"). A finger over the pinned day header counts as the row just below it.
struct GridSelectGestures: UIViewRepresentable {
    enum Phase { case began, changed, ended }

    /// Off while the grid is hidden behind the viewer's photo.
    var enabled: Bool
    var selecting: Bool
    /// A long press began, moved or ended.
    var onPress: (Phase, CGPoint) -> Void
    /// A sideways sweep in Select mode began, moved or ended.
    var onSweep: (Phase, CGPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> FinderView {
        let view = FinderView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        view.onWindow = { [weak coordinator, weak view] in
            coordinator?.attach(to: view?.enclosingScrollView)
        }
        return view
    }

    func updateUIView(_ view: FinderView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.scrollView == nil {
            context.coordinator.attach(to: view.enclosingScrollView)
        }
    }

    static func dismantleUIView(_ view: FinderView, coordinator: Coordinator) {
        coordinator.detach()
    }

    /// An invisible view inside the scroll view's content, to find the scroll view.
    final class FinderView: UIView {
        var onWindow: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            // The hierarchy settles after this pass.
            DispatchQueue.main.async { [weak self] in self?.onWindow?() }
        }

        var enclosingScrollView: UIScrollView? {
            var view = superview
            while let current = view {
                if let scroll = current as? UIScrollView { return scroll }
                view = current.superview
            }
            return nil
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: GridSelectGestures
        private(set) weak var scrollView: UIScrollView?
        private var press: UILongPressGestureRecognizer!
        private var sweep: UIPanGestureRecognizer!
        /// The gesture selecting right now and the finger's last point (window coordinates).
        private var active: UIGestureRecognizer?
        private var finger: CGPoint?
        private var link: CADisplayLink?
        private var lastTick: CFTimeInterval = 0

        init(_ parent: GridSelectGestures) {
            self.parent = parent
            super.init()
            press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
            press.minimumPressDuration = 0.35
            press.delegate = self
            sweep = UIPanGestureRecognizer(target: self, action: #selector(swept(_:)))
            sweep.maximumNumberOfTouches = 1
            sweep.delegate = self
        }

        func attach(to scroll: UIScrollView?) {
            guard let scroll, scroll !== scrollView else { return }
            detach()
            scroll.addGestureRecognizer(press)
            scroll.addGestureRecognizer(sweep)
            scrollView = scroll
        }

        func detach() {
            stopAutoScroll()
            press.view?.removeGestureRecognizer(press)
            sweep.view?.removeGestureRecognizer(sweep)
            scrollView = nil
        }

        private static func phase(_ state: UIGestureRecognizer.State) -> Phase? {
            switch state {
            case .began: .began
            case .changed: .changed
            case .ended, .cancelled, .failed: .ended
            default: nil
            }
        }

        @objc private func pressed(_ g: UILongPressGestureRecognizer) {
            guard let phase = Self.phase(g.state) else { return }
            let p = g.location(in: nil)
            switch phase {
            case .began:
                parent.onPress(.began, p)
                follow(g, at: p)
            case .changed:
                parent.onPress(.changed, clamped(p))
                follow(g, at: p)
            case .ended:
                stopAutoScroll()
                parent.onPress(.ended, p)
            }
        }

        @objc private func swept(_ g: UIPanGestureRecognizer) {
            guard let phase = Self.phase(g.state) else { return }
            // Where the finger went down, not where the pan was recognized (~10 pt later),
            // so the first photo under the finger is part of the run.
            let p = g.location(in: nil)
            if phase == .began {
                let t = g.translation(in: nil)
                parent.onSweep(.began, CGPoint(x: p.x - t.x, y: p.y - t.y))
            }
            if phase == .ended {
                stopAutoScroll()
                parent.onSweep(.ended, p)
            } else {
                parent.onSweep(.changed, clamped(p))
                follow(g, at: p)
            }
        }

        // MARK: Scrolling at the edges

        /// The grid's visible content in window coordinates: inside the nav bar and the
        /// bottom bars, below the pinned day header.
        private var visibleBand: (top: CGFloat, bottom: CGFloat)? {
            guard let scroll = scrollView, scroll.window != nil else { return nil }
            let frame = scroll.convert(scroll.bounds, to: nil)
            let inset = scroll.adjustedContentInset
            let top = frame.minY + inset.top + GridAutoScroll.headerHeight
            let bottom = frame.maxY - inset.bottom
            return bottom > top ? (top, bottom) : nil
        }

        /// The finger's point for picking a photo: over the pinned header (or above it), the
        /// row just below; under the grid, its last row.
        private func clamped(_ p: CGPoint) -> CGPoint {
            guard let band = visibleBand else { return p }
            return CGPoint(x: p.x, y: min(max(p.y, band.top + 1), band.bottom - 1))
        }

        private func follow(_ g: UIGestureRecognizer, at p: CGPoint) {
            active = g
            finger = p
            guard link == nil else { return }
            lastTick = 0
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        private func stopAutoScroll() {
            link?.invalidate()
            link = nil
            active = nil
            finger = nil
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard let scroll = scrollView, let p = finger, let g = active, let band = visibleBand else {
                stopAutoScroll()
                return
            }
            let dt = lastTick == 0 ? 1.0 / 60 : min(link.timestamp - lastTick, 0.05)
            lastTick = link.timestamp
            let speed = GridAutoScroll.speed(y: p.y, top: band.top, bottom: band.bottom)
            guard speed != 0 else { return }
            let inset = scroll.adjustedContentInset
            let minY = -inset.top
            let maxY = max(minY, scroll.contentSize.height - scroll.bounds.height + inset.bottom)
            let y = min(max(scroll.contentOffset.y + speed * CGFloat(dt), minY), maxY)
            guard y != scroll.contentOffset.y else { return }
            scroll.contentOffset.y = y
            // The photos moved under a still finger: the run follows.
            if g === press { parent.onPress(.changed, clamped(p)) } else { parent.onSweep(.changed, clamped(p)) }
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard parent.enabled else { return false }
            if g === sweep {
                guard parent.selecting else { return false }
                let v = sweep.velocity(in: sweep.view)
                return abs(v.x) > abs(v.y)
            }
            return true
        }

        /// The grid scrolls only once a sweep has been ruled out (it is, as soon as the
        /// finger has moved: anything but a sideways drag in Select mode).
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            g === sweep && other === scrollView?.panGestureRecognizer
        }
    }
}

/// How fast the grid scrolls while selecting with a finger near its top or bottom edge
/// (pure, unit-tested): nothing in the middle, then faster the deeper into the edge zone,
/// full speed at or past the edge.
enum GridAutoScroll {
    /// The pinned day header's height: a finger on it is already at the top edge.
    static let headerHeight: CGFloat = 36
    /// How far from each edge scrolling starts.
    static let zone: CGFloat = 70
    /// Points per second at (or past) the edge.
    static let maxSpeed: CGFloat = 1500

    /// Negative scrolls up (toward older photos), positive down.
    static func speed(y: CGFloat, top: CGFloat, bottom: CGFloat) -> CGFloat {
        let z = min(zone, (bottom - top) / 3)
        guard z > 0 else { return 0 }
        if y < top + z {
            let d = min(1, (top + z - y) / z)
            return -maxSpeed * d * d
        }
        if y > bottom - z {
            let d = min(1, (y - (bottom - z)) / z)
            return maxSpeed * d * d
        }
        return 0
    }
}

/// Where each visible grid cell is on screen (global coordinates), for the selection
/// gestures. A plain reference, so updating it while scrolling never re-renders the grid.
final class GridCellFrames {
    private var frames: [UUID: CGRect] = [:]

    func set(_ frame: CGRect, for id: UUID) { frames[id] = frame }
    func remove(_ id: UUID) { frames[id] = nil }
    func frame(for id: UUID) -> CGRect? { frames[id] }
    func shot(at point: CGPoint) -> UUID? { frames.first { $0.value.contains(point) }?.key }
}

/// The run a long press or sweep selects: every photo between where it started and where
/// the finger is now, in grid order, added to (or removed from) what was selected before.
/// Pure, so it's unit-tested.
struct GridSweep: Equatable {
    /// Grid index where the finger went down.
    let anchor: Int
    /// Selecting (true) or deselecting the run, decided by the first photo touched.
    let adds: Bool
    /// The selection before the gesture.
    let base: Set<UUID>
    /// Grid index under the finger now.
    var current: Int

    init(anchor: Int, adds: Bool, base: Set<UUID>) {
        self.anchor = anchor
        self.adds = adds
        self.base = base
        current = anchor
    }

    func selection(in order: [UUID]) -> Set<UUID> {
        guard !order.isEmpty else { return base }
        let a = min(max(anchor, 0), order.count - 1)
        let c = min(max(current, 0), order.count - 1)
        let run = Set(order[min(a, c)...max(a, c)])
        return adds ? base.union(run) : base.subtracting(run)
    }
}
