#if !APP_EXTENSION
import SwiftUI

enum MaskBrushPhase {
    case began, changed, ended, cancelled
}

/// Interactive canvas overlay for the Mask tool:
/// - Radial & Linear gradient guides and 44 pt draggable handles (pixel-locked to zoom/crop).
/// - Live brush cursor ring while painting in Refine mode.
/// - Compact top-left eye pill to toggle the red mask overlay (and a quiet spinner while
///   semantic Vision/ProRAW mattes load).
struct MaskCanvasOverlay: View {
    let mask: EditMask?
    let recipe: EditRecipe
    let baseAspect: Double
    let framedAspect: Double
    let zoom: ZoomState
    let isRefining: Bool
    let refineTool: MaskRefineTool
    let isLoadingAssets: Bool
    let showOverlay: Bool
    let brushSize: Double
    let brushSubtract: Bool
    let brushCursor: CGPoint?
    let liveShape: MaskShapeSnap?

    var onToggleOverlay: () -> Void
    var onBeginGeometryDrag: () -> Void
    var onUpdateLinear: (LinearMask) -> Void
    var onUpdateRadial: (RadialMask) -> Void
    var onEndGeometryDrag: () -> Void

    @State private var dragPushedUndo = false
    @State private var dragStartLinear: LinearMask?
    @State private var dragStartRadial: RadialMask?
    @GestureState private var handleDragging = false

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let photoRect = MaskCoordinates.displayedRect(viewSize: size, framedAspect: framedAspect, zoom: zoom)

            ZStack(alignment: .topLeading) {
                // Radial or Linear guides & handles (only outside Brush Refine mode).
                if let mask, !isRefining {
                    if mask.kind == .linear, let linear = mask.linear {
                        linearOverlay(linear, viewSize: size)
                    } else if mask.kind == .radial, let radial = mask.radial {
                        radialOverlay(radial, viewSize: size, photoRect: photoRect)
                    }
                }

                // Live Box rectangle or freehand Lasso path while dragging.
                if isRefining, let liveShape {
                    liveShapeOverlay(liveShape, viewSize: size)
                }

                // Live cursor ring while painting (Brush) or swiping (Tap/Smart).
                if isRefining, (refineTool == .brush || refineTool == .smart), let pt = brushCursor {
                    let diameter: CGFloat = refineTool == .brush
                        ? max(14, CGFloat(brushSize) * max(photoRect.width, photoRect.height))
                        : 26
                    ZStack {
                        Circle()
                            .stroke(Color.black.opacity(0.55), lineWidth: 3)
                            .frame(width: diameter, height: diameter)
                        Circle()
                            .stroke(brushSubtract ? Color.white : Color.tan, lineWidth: 1.75)
                            .frame(width: diameter, height: diameter)
                        Image(systemName: brushSubtract ? "minus" : (refineTool == .smart ? "wand.and.stars" : "plus"))
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.8), radius: 2)
                    }
                    .position(pt)
                    .allowsHitTesting(false)
                }

                // Quiet 1-line prompt for a brand-new empty Select mask (disappears on first gesture).
                if isRefining, liveShape == nil, let mask, mask.kind == .select, !mask.hasRefinements {
                    let prompt: String = switch refineTool {
                    case .smart: "Tap or swipe a surface to select"
                    case .box: "Drag a box around an object or area"
                    case .lasso: "Draw a rough shape to snap to edges"
                    case .brush: "Paint to add or subtract"
                    }
                    VStack {
                        Text(prompt)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.top, 52)
                    Spacer()
                }
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

                // Top-left floating mask overlay toggle (+ semantic loading indicator).
                if mask != nil {
                    HStack(spacing: 6) {
                        Button(action: onToggleOverlay) {
                            Image(systemName: showOverlay ? "eye.fill" : "eye.slash")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(showOverlay ? Color.tan : Color.white.opacity(0.85))
                                .frame(width: 36, height: 32)
                                .background(.ultraThinMaterial, in: Capsule())
                                .overlay(Capsule().stroke(showOverlay ? Color.tan.opacity(0.75) : Color.white.opacity(0.18), lineWidth: 1))
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScaleStyle(scale: 0.94))
                        .accessibilityIdentifier("editor.mask.overlayToggle")
                        .accessibilityLabel(showOverlay ? "Hide mask overlay" : "Show mask overlay")

                        if isLoadingAssets && (mask?.kind.usesSemanticAssets == true) {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(.white)
                                Text("Detecting")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .transition(.opacity)
                        }
                    }
                    .padding(.top, 4)
                    .padding(.leading, 8)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
        .onChange(of: handleDragging) { _, active in
            if !active, dragPushedUndo {
                dragPushedUndo = false
                dragStartLinear = nil
                dragStartRadial = nil
                onEndGeometryDrag()
            }
        }
    }

    // MARK: - Coordinate conversion

    private func toView(_ p: MaskPoint, viewSize: CGSize) -> CGPoint {
        let framed = MaskCoordinates.baseToFramed(p, recipe: recipe, baseAspect: baseAspect)
        return MaskCoordinates.framedToView(framed, viewSize: viewSize, framedAspect: framedAspect, zoom: zoom)
    }

    private func toBase(_ pt: CGPoint, viewSize: CGSize) -> MaskPoint? {
        guard let framed = MaskCoordinates.viewToFramed(pt, viewSize: viewSize, framedAspect: framedAspect, zoom: zoom) else {
            return nil
        }
        return MaskCoordinates.framedToBase(framed, recipe: recipe, baseAspect: baseAspect)
    }

    // MARK: - Linear Gradient Handles

    @ViewBuilder
    private func linearOverlay(_ linear: LinearMask, viewSize: CGSize) -> some View {
        let p0 = toView(linear.start, viewSize: viewSize)
        let p1 = toView(linear.end, viewSize: viewSize)
        let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
        let dx = p1.x - p0.x, dy = p1.y - p0.y
        let len = max(hypot(dx, dy), 1)
        // Perpendicular unit vector for the start (100%) and end (0%) horizon lines.
        let nx = -dy / len, ny = dx / len
        let span = max(viewSize.width, viewSize.height)

        ZStack {
            Path { path in
                // Start line (100% mask boundary)
                path.move(to: CGPoint(x: p0.x - nx * span, y: p0.y - ny * span))
                path.addLine(to: CGPoint(x: p0.x + nx * span, y: p0.y + ny * span))
                // Center connector
                path.move(to: p0)
                path.addLine(to: p1)
            }
            .stroke(Color.white.opacity(0.82), lineWidth: 1.25)
            .shadow(color: .black.opacity(0.55), radius: 2)
            .allowsHitTesting(false)

            Path { path in
                // End line (0% feather boundary, dashed)
                path.move(to: CGPoint(x: p1.x - nx * span, y: p1.y - ny * span))
                path.addLine(to: CGPoint(x: p1.x + nx * span, y: p1.y + ny * span))
            }
            .stroke(Color.white.opacity(0.65), style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
            .shadow(color: .black.opacity(0.55), radius: 2)
            .allowsHitTesting(false)

            // Start handle
            handleDot(filled: true)
                .position(p0)
                .gesture(linearDrag(linear, viewSize: viewSize) { start, cur in
                    var next = start
                    if let b = toBase(cur, viewSize: viewSize) { next.start = clamped(b) }
                    return next
                })
                .accessibilityIdentifier("editor.mask.linear.start")

            // End handle
            handleDot(filled: false)
                .position(p1)
                .gesture(linearDrag(linear, viewSize: viewSize) { start, cur in
                    var next = start
                    if let b = toBase(cur, viewSize: viewSize) { next.end = clamped(b) }
                    return next
                })
                .accessibilityIdentifier("editor.mask.linear.end")

            // Center move handle
            centerDot
                .position(mid)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($handleDragging) { _, state, _ in state = true }
                        .onChanged { g in
                            if !dragPushedUndo {
                                dragPushedUndo = true
                                dragStartLinear = linear
                                onBeginGeometryDrag()
                            }
                            guard let orig = dragStartLinear,
                                  let a = toBase(g.startLocation, viewSize: viewSize),
                                  let b = toBase(g.location, viewSize: viewSize) else { return }
                            let bx = b.x - a.x, by = b.y - a.y
                            var next = orig
                            next.start = clamped(MaskPoint(x: orig.start.x + bx, y: orig.start.y + by))
                            next.end = clamped(MaskPoint(x: orig.end.x + bx, y: orig.end.y + by))
                            onUpdateLinear(next)
                        }
                        .onEnded { _ in
                            dragPushedUndo = false
                            dragStartLinear = nil
                            onEndGeometryDrag()
                        }
                )
                .accessibilityIdentifier("editor.mask.linear.center")
        }
        .clipped()
    }

    private func linearDrag(_ linear: LinearMask, viewSize: CGSize,
                            transform: @escaping (LinearMask, CGPoint) -> LinearMask) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($handleDragging) { _, state, _ in state = true }
            .onChanged { g in
                if !dragPushedUndo {
                    dragPushedUndo = true
                    dragStartLinear = linear
                    onBeginGeometryDrag()
                }
                guard let orig = dragStartLinear else { return }
                onUpdateLinear(transform(orig, g.location))
            }
            .onEnded { _ in
                dragPushedUndo = false
                dragStartLinear = nil
                onEndGeometryDrag()
            }
    }

    // MARK: - Radial Gradient Handles

    @ViewBuilder
    private func radialOverlay(_ radial: RadialMask, viewSize: CGSize, photoRect: CGRect) -> some View {
        let centerView = toView(radial.center, viewSize: viewSize)
        let cosA = cos(radial.rotation), sinA = sin(radial.rotation)
        let rightBase = MaskPoint(x: radial.center.x + radial.radiusX * cosA,
                                  y: radial.center.y + radial.radiusX * sinA)
        let bottomBase = MaskPoint(x: radial.center.x - radial.radiusY * sinA,
                                   y: radial.center.y + radial.radiusY * cosA)
        let rightView = toView(rightBase, viewSize: viewSize)
        let bottomView = toView(bottomBase, viewSize: viewSize)
        let innerFactor = max(0, 1 - min(max(radial.feather / 100, 0.02), 1))

        ZStack {
            // Outer rim (0% boundary)
            ellipsePath(radial: radial, scale: 1.0, viewSize: viewSize)
                .stroke(Color.white.opacity(0.85), lineWidth: 1.25)
                .shadow(color: .black.opacity(0.55), radius: 2)
                .allowsHitTesting(false)

            // Inner core (100% boundary)
            if innerFactor > 0.04 {
                ellipsePath(radial: radial, scale: innerFactor, viewSize: viewSize)
                    .stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .shadow(color: .black.opacity(0.45), radius: 1.5)
                    .allowsHitTesting(false)
            }

            // Center move handle
            centerDot
                .position(centerView)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($handleDragging) { _, state, _ in state = true }
                        .onChanged { g in
                            if !dragPushedUndo {
                                dragPushedUndo = true
                                dragStartRadial = radial
                                onBeginGeometryDrag()
                            }
                            guard let orig = dragStartRadial,
                                  let a = toBase(g.startLocation, viewSize: viewSize),
                                  let b = toBase(g.location, viewSize: viewSize) else { return }
                            var next = orig
                            next.center = clamped(MaskPoint(x: orig.center.x + (b.x - a.x),
                                                            y: orig.center.y + (b.y - a.y)))
                            onUpdateRadial(next)
                        }
                        .onEnded { _ in
                            dragPushedUndo = false
                            dragStartRadial = nil
                            onEndGeometryDrag()
                        }
                )
                .accessibilityIdentifier("editor.mask.radial.center")

            // Horizontal radius + rotation handle
            handleDot(filled: true)
                .position(rightView)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($handleDragging) { _, state, _ in state = true }
                        .onChanged { g in
                            if !dragPushedUndo {
                                dragPushedUndo = true
                                dragStartRadial = radial
                                onBeginGeometryDrag()
                            }
                            guard let orig = dragStartRadial,
                                  let p = toBase(g.location, viewSize: viewSize) else { return }
                            let dx = p.x - orig.center.x, dy = p.y - orig.center.y
                            var next = orig
                            next.radiusX = min(max(hypot(dx, dy), 0.04), 1.2)
                            next.rotation = atan2(dy, dx)
                            onUpdateRadial(next)
                        }
                        .onEnded { _ in
                            dragPushedUndo = false
                            dragStartRadial = nil
                            onEndGeometryDrag()
                        }
                )
                .accessibilityIdentifier("editor.mask.radial.radiusX")

            // Vertical radius handle
            handleDot(filled: false)
                .position(bottomView)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($handleDragging) { _, state, _ in state = true }
                        .onChanged { g in
                            if !dragPushedUndo {
                                dragPushedUndo = true
                                dragStartRadial = radial
                                onBeginGeometryDrag()
                            }
                            guard let orig = dragStartRadial,
                                  let p = toBase(g.location, viewSize: viewSize) else { return }
                            let dx = p.x - orig.center.x, dy = p.y - orig.center.y
                            var next = orig
                            next.radiusY = min(max(hypot(dx, dy), 0.04), 1.2)
                            onUpdateRadial(next)
                        }
                        .onEnded { _ in
                            dragPushedUndo = false
                            dragStartRadial = nil
                            onEndGeometryDrag()
                        }
                )
                .accessibilityIdentifier("editor.mask.radial.radiusY")
        }
        .clipped()
    }

    private func ellipsePath(radial: RadialMask, scale: Double, viewSize: CGSize) -> Path {
        Path { path in
            let steps = 48
            let cosA = cos(radial.rotation), sinA = sin(radial.rotation)
            let rx = radial.radiusX * scale
            let ry = radial.radiusY * scale
            for i in 0...steps {
                let theta = Double(i) / Double(steps) * 2 * .pi
                let lx = rx * cos(theta)
                let ly = ry * sin(theta)
                let bx = radial.center.x + lx * cosA - ly * sinA
                let by = radial.center.y + lx * sinA + ly * cosA
                let pt = toView(MaskPoint(x: bx, y: by), viewSize: viewSize)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
            path.closeSubpath()
        }
    }

    // MARK: - Live Box & Lasso Drawing Chrome

    @ViewBuilder
    private func liveShapeOverlay(_ shape: MaskShapeSnap, viewSize: CGSize) -> some View {
        let tint: Color = shape.subtract ? Color.white : Color.tan
        switch shape.form {
        case .box:
            if shape.points.count >= 2 {
                let p0 = toView(shape.points[0], viewSize: viewSize)
                let p1 = toView(shape.points[1], viewSize: viewSize)
                let rect = CGRect(x: min(p0.x, p1.x), y: min(p0.y, p1.y),
                                  width: abs(p1.x - p0.x), height: abs(p1.y - p0.y))
                ZStack {
                    Path(rect)
                        .fill(tint.opacity(0.14))
                    Path(rect)
                        .stroke(Color.black.opacity(0.55), lineWidth: 3)
                    Path(rect)
                        .stroke(tint, style: StrokeStyle(lineWidth: 1.75, dash: [6, 4]))
                }
                .allowsHitTesting(false)
            }
        case .lasso:
            if shape.points.count >= 2 {
                let path = Path { p in
                    let first = toView(shape.points[0], viewSize: viewSize)
                    p.move(to: first)
                    for pt in shape.points.dropFirst() {
                        p.addLine(to: toView(pt, viewSize: viewSize))
                    }
                    if shape.points.count >= 3 { p.closeSubpath() }
                }
                ZStack {
                    if shape.points.count >= 3 {
                        path.fill(tint.opacity(0.14))
                    }
                    path.stroke(Color.black.opacity(0.55), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    path.stroke(tint, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round, dash: [6, 4]))
                }
                .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Handle Styling

    private var centerDot: some View {
        Circle()
            .fill(Color.tan)
            .frame(width: 14, height: 14)
            .overlay(Circle().stroke(Color.white, lineWidth: 2))
            .shadow(color: .black.opacity(0.6), radius: 3)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private func handleDot(filled: Bool) -> some View {
        Circle()
            .fill(filled ? Color.white : Color.black.opacity(0.55))
            .frame(width: 12, height: 12)
            .overlay(Circle().stroke(Color.white, lineWidth: 2))
            .shadow(color: .black.opacity(0.6), radius: 3)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private func clamped(_ p: MaskPoint) -> MaskPoint {
        MaskPoint(x: min(max(p.x, -0.2), 1.2), y: min(max(p.y, -0.2), 1.2))
    }
}
#endif
