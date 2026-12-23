import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The crop tool's touch surface and chrome over the canvas (`CropController` drives both):
/// the dimmed photo around the box (darker at rest, lighter while a finger is down), a thin
/// white border, thick L-shaped corners, a rule-of-thirds grid while touching and a finer
/// grid while straightening. Drag any corner or edge to resize the box, drag inside it to
/// move the photo under it, pinch to zoom the photo under it.
struct CropInteraction: UIViewRepresentable {
    let controller: CropController

    func makeUIView(context: Context) -> CropInteractionView {
        let view = CropInteractionView()
        view.controller = controller
        controller.overlay = view
        return view
    }

    func updateUIView(_ view: CropInteractionView, context: Context) {
        view.controller = controller
        controller.overlay = view
        view.refresh()
    }
}

final class CropInteractionView: UIView, UIGestureRecognizerDelegate {
    weak var controller: CropController?

    private let dim = CAShapeLayer()
    private let border = CAShapeLayer()
    private let corners = CAShapeLayer()
    private let thirds = CAShapeLayer()
    private let fine = CAShapeLayer()

    private let pan = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()
    private lazy var touches = FingerWatcher { [weak self] down in self?.controller?.fingers(down: down) }
    private var panHandle: CropHandle?
    private var pinching = false

    private let boxElement: UIAccessibilityElement
    private var handleElements: [CropHandle: UIAccessibilityElement] = [:]

    override init(frame: CGRect) {
        boxElement = UIAccessibilityElement(accessibilityContainer: NSObject())
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true

        dim.fillRule = .evenOdd
        dim.fillColor = UIColor.black.cgColor
        dim.opacity = 0
        border.fillColor = nil
        border.strokeColor = UIColor.white.withAlphaComponent(0.9).cgColor
        border.lineWidth = 1
        corners.fillColor = nil
        corners.strokeColor = UIColor.white.cgColor
        corners.lineWidth = 3
        corners.lineCap = .square
        thirds.fillColor = nil
        thirds.strokeColor = UIColor.white.withAlphaComponent(0.6).cgColor
        thirds.lineWidth = 0.5
        thirds.opacity = 0
        fine.fillColor = nil
        fine.strokeColor = UIColor.white.withAlphaComponent(0.35).cgColor
        fine.lineWidth = 0.5
        fine.opacity = 0
        for l in [dim, thirds, fine, border, corners] {
            l.actions = ["path": NSNull(), "position": NSNull(), "bounds": NSNull()]
            layer.addSublayer(l)
        }
        // A faint shadow keeps the white lines visible over bright photos.
        for l in [border, corners] {
            l.shadowColor = UIColor.black.cgColor
            l.shadowOpacity = 0.35
            l.shadowRadius = 1.5
            l.shadowOffset = .zero
        }

        pan.addTarget(self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pinch.addTarget(self, action: #selector(handlePinch(_:)))
        for g in [pan, pinch, touches] as [UIGestureRecognizer] {
            g.delegate = self
            addGestureRecognizer(g)
        }

        // Accessibility (and UI tests): the box and each handle.
        isAccessibilityElement = false
        boxElement.accessibilityContainer = self
        boxElement.accessibilityIdentifier = "crop.box"
        boxElement.accessibilityLabel = "Crop box"
        var elements: [UIAccessibilityElement] = []
        for h in CropHandle.allCases {
            let e = UIAccessibilityElement(accessibilityContainer: self)
            e.accessibilityIdentifier = "crop.handle.\(h.rawValue)"
            e.accessibilityLabel = h.name
            handleElements[h] = e
            elements.append(e)
        }
        accessibilityElements = elements + [boxElement]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in [dim, border, corners, thirds, fine] { l.frame = bounds }
        CATransaction.commit()
        controller?.setCanvas(bounds.size)
        refresh()
    }

    // MARK: Drawing

    /// Redraws the chrome for the controller's current geometry (every animation frame).
    func refresh() {
        guard let c = controller else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let active = c.isActive
        let quad = c.displayQuad
        let poly = UIBezierPath()
        if let first = quad.points.first {
            poly.move(to: first)
            for p in quad.points.dropFirst() { poly.addLine(to: p) }
            poly.close()
        }
        let dimPath = UIBezierPath(rect: bounds.insetBy(dx: -2, dy: -2))
        dimPath.append(poly)
        dim.path = dimPath.cgPath
        border.path = poly.cgPath

        let r = quad.boundingRect
        let handles = c.showsHandles && quad.isAxisAligned
        corners.path = handles ? cornerPath(r).cgPath : nil
        thirds.path = handles ? gridPath(r, lines: 2).cgPath : nil
        fine.path = handles ? gridPath(r, lines: 7).cgPath : nil

        let reveal = Float(active ? c.reveal : 0)
        border.opacity = reveal
        corners.opacity = reveal
        // Dim and grids: per-frame changes follow `reveal` at once; a finger coming down or
        // lifting fades them (`fingersChanged`), and these values then already match.
        set(dim, to: dimLevel(c, reveal: reveal), animated: false)
        set(thirds, to: thirdsLevel(c, reveal: reveal), animated: false)
        set(fine, to: fineLevel(c, reveal: reveal), animated: false)
        CATransaction.commit()
        updateAccessibility(r, handles: handles)
    }

    /// A finger came down or lifted, or straightening began or ended: fade the dim and grids.
    func fingersChanged() {
        guard let c = controller else { return }
        let reveal = Float(c.isActive ? c.reveal : 0)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.22)
        set(dim, to: dimLevel(c, reveal: reveal), animated: true)
        set(thirds, to: thirdsLevel(c, reveal: reveal), animated: true)
        set(fine, to: fineLevel(c, reveal: reveal), animated: true)
        CATransaction.commit()
    }

    private func dimLevel(_ c: CropController, reveal: Float) -> Float {
        // Photos: dark at rest, lighter while touching so you see what you could include.
        reveal * ((c.fingersDown || c.straightening) ? 0.25 : 0.55)
    }
    private func thirdsLevel(_ c: CropController, reveal: Float) -> Float {
        (c.fingersDown && !c.straightening) ? reveal : 0
    }
    private func fineLevel(_ c: CropController, reveal: Float) -> Float {
        c.straightening ? reveal : 0
    }

    private func set(_ l: CALayer, to value: Float, animated: Bool) {
        guard abs(l.opacity - value) > 0.001 else { return }
        if animated {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = l.presentation()?.opacity ?? l.opacity
            a.toValue = value
            a.duration = 0.22
            l.add(a, forKey: "fade")
        }
        l.opacity = value
    }

    private func cornerPath(_ r: CGRect) -> UIBezierPath {
        let p = UIBezierPath()
        let len = min(20, r.width / 2, r.height / 2)
        let o: CGFloat = 1.5   // just outside the thin border
        let x0 = r.minX - o, x1 = r.maxX + o, y0 = r.minY - o, y1 = r.maxY + o
        p.move(to: CGPoint(x: x0, y: y0 + len)); p.addLine(to: CGPoint(x: x0, y: y0)); p.addLine(to: CGPoint(x: x0 + len, y: y0))
        p.move(to: CGPoint(x: x1 - len, y: y0)); p.addLine(to: CGPoint(x: x1, y: y0)); p.addLine(to: CGPoint(x: x1, y: y0 + len))
        p.move(to: CGPoint(x: x1, y: y1 - len)); p.addLine(to: CGPoint(x: x1, y: y1)); p.addLine(to: CGPoint(x: x1 - len, y: y1))
        p.move(to: CGPoint(x: x0 + len, y: y1)); p.addLine(to: CGPoint(x: x0, y: y1)); p.addLine(to: CGPoint(x: x0, y: y1 - len))
        return p
    }

    private func gridPath(_ r: CGRect, lines n: Int) -> UIBezierPath {
        let p = UIBezierPath()
        for i in 1...n {
            let x = r.minX + r.width * CGFloat(i) / CGFloat(n + 1)
            let y = r.minY + r.height * CGFloat(i) / CGFloat(n + 1)
            p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
            p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
        }
        return p
    }

    private func updateAccessibility(_ r: CGRect, handles: Bool) {
        boxElement.accessibilityFrameInContainerSpace = r
        let z: CGFloat = 44
        for (h, e) in handleElements {
            guard handles else { e.accessibilityFrameInContainerSpace = .zero; continue }
            let x: CGFloat = h.movesLeft ? r.minX : h.movesRight ? r.maxX : r.midX
            let y: CGFloat = h.movesTop ? r.minY : h.movesBottom ? r.maxY : r.midY
            // Edges: the stretch between the corners (centred on the edge's middle).
            let w = h.isCorner || h.movesLeft || h.movesRight ? z : max(r.width - 2 * z, z)
            let hh = h.isCorner || h.movesTop || h.movesBottom ? z : max(r.height - 2 * z, z)
            e.accessibilityFrameInContainerSpace = CGRect(x: x - w / 2, y: y - hh / 2, width: w, height: hh)
        }
    }

    // MARK: Gestures

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        guard let c = controller else { return }
        switch g.state {
        case .began:
            guard !pinching else { return }
            // Where the finger first touched (the pan begins after it has moved a little).
            let t = g.translation(in: self)
            let p = g.location(in: self)
            let start = CGPoint(x: p.x - t.x, y: p.y - t.y)
            panHandle = c.handle(at: start)
            if let h = panHandle {
                c.beginResize(h)
                c.resize(by: t)
            } else {
                c.beginContent()
                c.pan(by: t)
                g.setTranslation(.zero, in: self)
            }
        case .changed:
            guard !pinching else { return }
            if panHandle != nil {
                c.resize(by: g.translation(in: self))
            } else {
                c.pan(by: g.translation(in: self))
                g.setTranslation(.zero, in: self)
            }
        default:
            panHandle = nil
        }
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        guard let c = controller else { return }
        switch g.state {
        case .began:
            pinching = true
            // The pinch takes over from a one-finger drag (it pans too, about its centroid).
            if pan.state == .began || pan.state == .changed {
                pan.isEnabled = false
                pan.isEnabled = true
            }
            panHandle = nil
            c.beginContent()
            c.pinch(by: g.scale, at: g.location(in: self))
            g.scale = 1
        case .changed:
            c.pinch(by: g.scale, at: g.location(in: self))
            g.scale = 1
        default:
            pinching = false
        }
    }
}

/// Reports the first finger coming down and the last lifting, without ever recognizing
/// anything (it never blocks, delays or cancels the pan and pinch).
final class FingerWatcher: UIGestureRecognizer {
    private let report: (Bool) -> Void
    private var down = 0

    init(report: @escaping (Bool) -> Void) {
        self.report = report
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canBePrevented(by preventing: UIGestureRecognizer) -> Bool { false }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if down == 0 { report(true) }
        down += touches.count
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }

    private func lift(_ touches: Set<UITouch>) {
        down = max(0, down - touches.count)
        if down == 0 {
            report(false)
            state = .failed
        }
    }

    override func reset() {
        if down > 0 { report(false) }
        down = 0
    }
}

/// The crop tool's panel under the canvas: rotate, flip, Auto and Reset; the aspect presets
/// with their way round; the straighten dial. Reads only the controller's panel values, so
/// the editor's body never re-renders for them.
struct CropPanel: View {
    let controller: CropController

    private static let angles = Array(stride(from: -45.0, through: 45.0, by: 0.5))

    var body: some View {
        VStack(spacing: 10) {
            actions
            aspects
            dial
        }
        .padding(.top, 10)
        .overlay(alignment: .bottomTrailing) {
            // UI tests: the stored crop.
            if TestHooks.isUITest {
                Text(controller.probe)
                    .font(.system(size: 6))
                    .foregroundStyle(.white.opacity(0.02))
                    .frame(width: 20, height: 8)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("crop.state")
                    .accessibilityLabel(controller.probe)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            chip("rotate.left", id: "crop.rotate", label: "Rotate 90° counter-clockwise") { controller.rotate() }
            chip("arrow.left.and.right.righttriangle.left.righttriangle.right", id: "crop.flip",
                 label: "Flip horizontally") { controller.flip() }
            if controller.offersAuto {
                Button { controller.autoStraighten() } label: {
                    Label("Auto", systemImage: "level")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(Color.tan, in: Capsule())
                        .frame(minHeight: 44)
                }
                .buttonStyle(PressScaleStyle(scale: 0.94))
                .accessibilityIdentifier("crop.auto")
                .accessibilityLabel("Straighten automatically")
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
            Spacer(minLength: 0)
            if controller.isModified {
                // Photos: Reset appears once something differs from the original.
                Button { controller.reset() } label: {
                    Text("Reset")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.tan)
                        .padding(.horizontal, 12)
                        .frame(minWidth: 64, minHeight: 44)
                }
                .buttonStyle(PressScaleStyle(scale: 0.94))
                .accessibilityIdentifier("crop.reset")
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .animation(.snappy(duration: 0.2), value: controller.isModified)
        .animation(.snappy(duration: 0.2), value: controller.offersAuto)
    }

    private var aspects: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                let canTurn = controller.aspect.hasOrientation
                Button { controller.toggleOrientation() } label: {
                    Image(systemName: controller.portrait ? "rectangle.portrait" : "rectangle")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 40, height: 30)
                        .background(Color.white.opacity(0.1), in: Capsule())
                }
                .buttonStyle(PressScaleStyle())
                .disabled(!canTurn)
                .opacity(canTurn ? 1 : 0.35)
                .accessibilityIdentifier("crop.orientation")
                .accessibilityLabel(controller.portrait ? "Portrait" : "Landscape")
                ForEach(CropAspect.allCases) { a in
                    let selected = controller.aspect == a
                    Button { controller.setAspect(a) } label: {
                        Text(a.label)
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 11)
                            .frame(height: 30)
                            .foregroundStyle(selected ? Color.black : Color.white)
                            .background(selected ? Color.white : Color.white.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(PressScaleStyle())
                    .accessibilityIdentifier("crop.aspect.\(a.rawValue)")
                }
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 34)
    }

    private var dial: some View {
        let angles = Self.angles
        return HStack(spacing: 8) {
            Text(String(format: "%+.1f°", controller.straighten))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(abs(controller.straighten) < 0.05 ? Color.white : Color.tan)
                .frame(width: 54)
            ScrubDial(count: angles.count,
                      index: Stops.nearestIndex(controller.straighten, in: angles),
                      label: { i in Int(angles[i] * 2) % 20 == 0 ? "\(Int(angles[i]))" : nil },
                      onChange: { controller.setStraighten(angles[$0]) },
                      onReset: {
                          guard abs(controller.straighten) >= 0.05 else { return }
                          controller.beginStraighten()
                          controller.setStraighten(0)
                          controller.endStraighten()
                      },
                      onEditingChanged: { editing in
                          if editing { controller.beginStraighten() } else { controller.endStraighten() }
                      })
                .accessibilityIdentifier("crop.straighten")
        }
        .padding(.horizontal, 12)
    }

    private func chip(_ symbol: String, id: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 40, height: 32)
                .background(Color.white.opacity(0.1), in: Capsule())
                .frame(width: 44, height: 44)
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityIdentifier(id)
        .accessibilityLabel(label)
    }
}
