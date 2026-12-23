import SwiftUI

/// Lightweight value bridge so `ToneCurveView` edits either the global `EditRecipe` or a
/// single `MaskAdjustments` layer with identical controls and zero duplicated code.
struct ToneCurveState: Equatable {
    var curveHighlights: Double?
    var curveLights: Double?
    var curveDarks: Double?
    var curveShadows: Double?
    var pointCurveRGB: [CurvePoint]?
    var pointCurveR: [CurvePoint]?
    var pointCurveG: [CurvePoint]?
    var pointCurveB: [CurvePoint]?

    var curveHighlightsValue: Double {
        get { curveHighlights ?? 0 }
        set { curveHighlights = newValue == 0 ? nil : newValue }
    }
    var curveLightsValue: Double {
        get { curveLights ?? 0 }
        set { curveLights = newValue == 0 ? nil : newValue }
    }
    var curveDarksValue: Double {
        get { curveDarks ?? 0 }
        set { curveDarks = newValue == 0 ? nil : newValue }
    }
    var curveShadowsValue: Double {
        get { curveShadows ?? 0 }
        set { curveShadows = newValue == 0 ? nil : newValue }
    }

    func pointCurve(for channel: ToneCurveChannel) -> [CurvePoint] {
        let raw: [CurvePoint]?
        switch channel {
        case .rgb: raw = pointCurveRGB
        case .red: raw = pointCurveR
        case .green: raw = pointCurveG
        case .blue: raw = pointCurveB
        }
        guard let raw, raw.count >= 2 else { return ToneCurveMath.defaultPoints }
        return ToneCurveMath.normalized(raw)
    }

    mutating func setPointCurve(_ points: [CurvePoint]?, for channel: ToneCurveChannel) {
        let cleaned = points.flatMap { ToneCurveMath.isIdentity($0) ? nil : ToneCurveMath.normalized($0) }
        switch channel {
        case .rgb: pointCurveRGB = cleaned
        case .red: pointCurveR = cleaned
        case .green: pointCurveG = cleaned
        case .blue: pointCurveB = cleaned
        }
    }

    func hasPointCurve(for channel: ToneCurveChannel) -> Bool {
        switch channel {
        case .rgb: !ToneCurveMath.isIdentity(pointCurveRGB)
        case .red: !ToneCurveMath.isIdentity(pointCurveR)
        case .green: !ToneCurveMath.isIdentity(pointCurveG)
        case .blue: !ToneCurveMath.isIdentity(pointCurveB)
        }
    }

    var hasAnyPointCurve: Bool {
        ToneCurveChannel.allCases.contains { hasPointCurve(for: $0) }
    }

    var hasParametricCurve: Bool {
        curveHighlightsValue != 0 || curveLightsValue != 0 || curveDarksValue != 0 || curveShadowsValue != 0
    }

    init(recipe r: EditRecipe) {
        curveHighlights = r.curveHighlights; curveLights = r.curveLights
        curveDarks = r.curveDarks; curveShadows = r.curveShadows
        pointCurveRGB = r.pointCurveRGB; pointCurveR = r.pointCurveR
        pointCurveG = r.pointCurveG; pointCurveB = r.pointCurveB
    }

    init(mask m: MaskAdjustments) {
        curveHighlights = m.curveHighlights; curveLights = m.curveLights
        curveDarks = m.curveDarks; curveShadows = m.curveShadows
        pointCurveRGB = m.pointCurveRGB; pointCurveR = m.pointCurveR
        pointCurveG = m.pointCurveG; pointCurveB = m.pointCurveB
    }

    func apply(to r: inout EditRecipe) {
        r.curveHighlights = curveHighlights; r.curveLights = curveLights
        r.curveDarks = curveDarks; r.curveShadows = curveShadows
        r.pointCurveRGB = pointCurveRGB; r.pointCurveR = pointCurveR
        r.pointCurveG = pointCurveG; r.pointCurveB = pointCurveB
    }

    func apply(to m: inout MaskAdjustments) {
        m.curveHighlights = curveHighlights; m.curveLights = curveLights
        m.curveDarks = curveDarks; m.curveShadows = curveShadows
        m.pointCurveRGB = pointCurveRGB; m.pointCurveR = pointCurveR
        m.pointCurveG = pointCurveG; m.pointCurveB = pointCurveB
    }
}

/// Lightroom-style interactive Tone Curve panel:
/// - RGB master + Red / Green / Blue point curves (Fritsch–Carlson monotone cubic spline)
/// - Live photo histogram with shadow/highlight clipping triangles right behind the curve
/// - Tap or drag anywhere to add and move points; tap an existing point to delete/reset it
/// - Parametric 4-region sliders mode in a compact 2×2 grid (all four visible, no scroll conflict)
struct ToneCurveView: View {
    @Binding var recipe: ToneCurveState
    let histogram: Histogram
    var onBegin: () -> Void = {}

    init(recipe: Binding<EditRecipe>, histogram: Histogram, onBegin: @escaping () -> Void = {}) {
        self._recipe = Binding(
            get: { ToneCurveState(recipe: recipe.wrappedValue) },
            set: { state in
                var r = recipe.wrappedValue
                state.apply(to: &r)
                recipe.wrappedValue = r
            })
        self.histogram = histogram
        self.onBegin = onBegin
    }

    init(maskAdjustments: Binding<MaskAdjustments>, histogram: Histogram, onBegin: @escaping () -> Void = {}) {
        self._recipe = Binding(
            get: { ToneCurveState(mask: maskAdjustments.wrappedValue) },
            set: { state in
                var m = maskAdjustments.wrappedValue
                state.apply(to: &m)
                maskAdjustments.wrappedValue = m
            })
        self.histogram = histogram
        self.onBegin = onBegin
    }

    enum Mode: Hashable {
        case channel(ToneCurveChannel)
        case parametric
    }

    @State private var mode: Mode = .channel(.rgb)
    @State private var selectedIndex: Int? = nil
    @State private var activeIndex: Int? = nil
    @State private var startedOnExistingPoint = false
    @State private var dragPushedUndo = false
    @State private var dragStartPoint: CGPoint? = nil
    @GestureState private var curveDragging = false
    @State private var snapTick = 0

    private var activeChannel: ToneCurveChannel? {
        if case .channel(let ch) = mode { return ch }
        return nil
    }

    private func color(for ch: ToneCurveChannel) -> Color {
        switch ch {
        case .rgb: .white
        case .red: Color(red: 1, green: 0.32, blue: 0.32)
        case .green: Color(red: 0.32, green: 0.92, blue: 0.42)
        case .blue: Color(red: 0.35, green: 0.62, blue: 1)
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            channelBar
            switch mode {
            case .channel(let ch):
                pointCanvas(for: ch)
            case .parametric:
                parametricSliders
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: snapTick)
    }

    // MARK: Channel & Action Bar

    private var channelBar: some View {
        HStack(spacing: 5) {
            ForEach(ToneCurveChannel.allCases) { ch in
                let isSelected = mode == .channel(ch)
                let edited = recipe.hasPointCurve(for: ch)
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        mode = .channel(ch)
                        selectedIndex = nil
                    }
                    Haptics.selectionChanged()
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(color(for: ch))
                            .frame(width: 7, height: 7)
                        Text(ch.label)
                            .font(.system(size: 11, weight: .bold))
                        if edited {
                            Circle()
                                .fill(Color.tan)
                                .frame(width: 4, height: 4)
                        }
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.85))
                    .background(isSelected ? Color.white : Color.white.opacity(0.1), in: Capsule())
                }
                .buttonStyle(PressScaleStyle(scale: 0.93))
                .accessibilityIdentifier("editor.curve.channel.\(ch.rawValue)")
            }

            Button {
                withAnimation(.snappy(duration: 0.18)) {
                    mode = .parametric
                    selectedIndex = nil
                }
                Haptics.selectionChanged()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 10, weight: .bold))
                    if recipe.hasParametricCurve {
                        Circle().fill(Color.tan).frame(width: 4, height: 4)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .foregroundStyle(mode == .parametric ? Color.black : Color.white.opacity(0.8))
                .background(mode == .parametric ? Color.white : Color.white.opacity(0.1), in: Capsule())
            }
            .buttonStyle(PressScaleStyle(scale: 0.93))
            .accessibilityLabel("Parametric sliders")
            .accessibilityIdentifier("editor.curve.parametric")

            Spacer(minLength: 4)

            if let ch = activeChannel {
                let pts = recipe.pointCurve(for: ch)
                if let idx = selectedIndex, idx > 0, idx < pts.count - 1 {
                    Button {
                        onBegin()
                        let updated = ToneCurveMath.removeOrReset(at: idx, in: pts)
                        recipe.setPointCurve(updated, for: ch)
                        selectedIndex = nil
                        snapTick += 1
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 28, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete point")
                    .accessibilityIdentifier("editor.curve.deletePoint")
                }
                let channelEdited = recipe.hasPointCurve(for: ch)
                let anyEdited = recipe.hasAnyPointCurve
                if channelEdited || anyEdited {
                    Button(channelEdited ? "Reset" : "Reset All") {
                        onBegin()
                        if channelEdited {
                            recipe.setPointCurve(nil, for: ch)
                        } else {
                            for c in ToneCurveChannel.allCases { recipe.setPointCurve(nil, for: c) }
                        }
                        selectedIndex = nil
                        snapTick += 1
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.tan)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .buttonStyle(PressScaleStyle(scale: 0.92))
                    .accessibilityIdentifier("editor.curve.reset")
                }
            } else if recipe.hasParametricCurve {
                Button("Reset") {
                    onBegin()
                    recipe.curveHighlights = nil
                    recipe.curveLights = nil
                    recipe.curveDarks = nil
                    recipe.curveShadows = nil
                    snapTick += 1
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.tan)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .buttonStyle(PressScaleStyle(scale: 0.92))
            }
        }
    }

    // MARK: Interactive Point Curve Canvas

    private func pointCanvas(for channel: ToneCurveChannel) -> some View {
        let pts = recipe.pointCurve(for: channel)
        let activeColor = color(for: channel)

        return GeometryReader { geo in
            let pad: CGFloat = 10
            let box = CGRect(x: pad, y: pad, width: max(1, geo.size.width - pad * 2),
                             height: max(1, geo.size.height - pad * 2))

            ZStack {
                // Background box
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.75))

                // Live histogram + clipping triangles behind the curve (just like Lightroom).
                HistogramCanvas(histogram: histogram, showClippingIndicators: true, fillOpacity: 0.34)
                    .frame(width: box.width, height: box.height)
                    .position(x: box.midX, y: box.midY)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .allowsHitTesting(false)

                // Grid, reference diagonal, ghost curves, active spline, and control handles.
                Canvas { ctx, _ in
                    // 4×4 Lightroom tone grid
                    var grid = Path()
                    for i in 1...3 {
                        let fx = box.minX + box.width * CGFloat(i) / 4
                        let fy = box.minY + box.height * CGFloat(i) / 4
                        grid.move(to: CGPoint(x: fx, y: box.minY))
                        grid.addLine(to: CGPoint(x: fx, y: box.maxY))
                        grid.move(to: CGPoint(x: box.minX, y: fy))
                        grid.addLine(to: CGPoint(x: box.maxX, y: fy))
                    }
                    ctx.stroke(grid, with: .color(.white.opacity(0.1)), lineWidth: 0.5)

                    // Identity diagonal (0,0) → (1,1)
                    var diag = Path()
                    diag.move(to: CGPoint(x: box.minX, y: box.maxY))
                    diag.addLine(to: CGPoint(x: box.maxX, y: box.minY))
                    ctx.stroke(diag, with: .color(.white.opacity(0.22)),
                               style: StrokeStyle(lineWidth: 0.8, dash: [4, 4]))

                    func curvePath(_ curvePoints: [CurvePoint]) -> Path {
                        let spline = ToneCurveMath.Spline(points: curvePoints)
                        var p = Path()
                        let steps = 72
                        for i in 0...steps {
                            let x = Double(i) / Double(steps)
                            let y = spline.evaluate(x)
                            let pt = CGPoint(x: box.minX + CGFloat(x) * box.width,
                                             y: box.maxY - CGFloat(y) * box.height)
                            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                        }
                        return p
                    }

                    // Faint preview of any other edited channels.
                    for other in ToneCurveChannel.allCases where other != channel && recipe.hasPointCurve(for: other) {
                        ctx.stroke(curvePath(recipe.pointCurve(for: other)),
                                   with: .color(color(for: other).opacity(0.32)), lineWidth: 1.2)
                    }

                    // Active channel curve.
                    ctx.stroke(curvePath(pts), with: .color(activeColor),
                               style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))

                    // Control points.
                    for (i, pt) in pts.enumerated() {
                        let center = CGPoint(x: box.minX + CGFloat(pt.x) * box.width,
                                             y: box.maxY - CGFloat(pt.y) * box.height)
                        let isSel = i == selectedIndex || i == activeIndex
                        if isSel {
                            let halo = CGRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20)
                            ctx.stroke(Path(ellipseIn: halo), with: .color(activeColor.opacity(0.55)), lineWidth: 1.5)
                        }
                        let r: CGFloat = isSel ? 5.5 : 4.5
                        let dot = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                        ctx.fill(Path(ellipseIn: dot), with: .color(isSel ? activeColor : Color.black.opacity(0.85)))
                        ctx.stroke(Path(ellipseIn: dot), with: .color(activeColor), lineWidth: 1.8)
                    }
                }
                .allowsHitTesting(false)

                // Floating Lightroom-style In → Out readout pill at top-center while a point is selected.
                if let idx = selectedIndex, pts.indices.contains(idx) {
                    let pt = pts[idx]
                    VStack {
                        Text("In \(Int((pt.x * 255).rounded())) · Out \(Int((pt.y * 255).rounded()))")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(.top, 12)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($curveDragging) { _, state, _ in state = true }
                    .onChanged { g in
                        let loc = g.location
                        let normX = min(max(Double((loc.x - box.minX) / box.width), 0), 1)
                        let normY = min(max(Double((box.maxY - loc.y) / box.height), 0), 1)

                        if activeIndex == nil {
                            dragStartPoint = loc
                            dragPushedUndo = false
                            // Grab an existing control point within a generous 28pt touch radius.
                            var bestIdx: Int?
                            var bestDist: CGFloat = 28
                            for (i, pt) in pts.enumerated() {
                                let c = CGPoint(x: box.minX + CGFloat(pt.x) * box.width,
                                                y: box.maxY - CGFloat(pt.y) * box.height)
                                let d = hypot(loc.x - c.x, loc.y - c.y)
                                if d < bestDist { bestDist = d; bestIdx = i }
                            }
                            if let hit = bestIdx {
                                startedOnExistingPoint = true
                                activeIndex = hit
                                selectedIndex = hit
                            } else {
                                startedOnExistingPoint = false
                                // Tap near the curve pins cleanly onto the spline without jumping;
                                // tapping further away pulls the curve straight to the finger.
                                let curveY = ToneCurveMath.Spline(points: pts).evaluate(normX)
                                let curveScreenY = box.maxY - CGFloat(curveY) * box.height
                                let initialY = abs(loc.y - curveScreenY) < 22 ? curveY : normY
                                onBegin()
                                dragPushedUndo = true
                                let (updated, insertedIdx) = ToneCurveMath.insert(CurvePoint(x: normX, y: initialY), into: pts)
                                recipe.setPointCurve(updated, for: channel)
                                activeIndex = insertedIdx
                                selectedIndex = insertedIdx
                                snapTick += 1
                            }
                            return
                        }

                        guard let idx = activeIndex else { return }
                        // Push undo once the finger moves past a tap deadband (so a tap on an
                        // existing point removes it cleanly instead of nudging it).
                        if !dragPushedUndo, let start = dragStartPoint, hypot(loc.x - start.x, loc.y - start.y) > 5 {
                            onBegin()
                            dragPushedUndo = true
                        }
                        guard dragPushedUndo else { return }

                        var targetY = normY
                        let currentPts = recipe.pointCurve(for: channel)
                        if idx > 0 && idx < currentPts.count - 1, abs(targetY - normX) < 0.015 {
                            if abs(currentPts[idx].y - currentPts[idx].x) >= 0.015 { snapTick += 1 }
                            targetY = normX
                        }
                        let moved = ToneCurveMath.move(at: idx, to: CurvePoint(x: normX, y: targetY), in: currentPts)
                        recipe.setPointCurve(moved, for: channel)
                    }
                    .onEnded { _ in
                        defer {
                            activeIndex = nil
                            startedOnExistingPoint = false
                            dragPushedUndo = false
                            dragStartPoint = nil
                        }
                        // Single tap on an existing point (without dragging) removes an interior
                        // point, or resets a moved endpoint back to its default corner.
                        if startedOnExistingPoint, !dragPushedUndo, let idx = activeIndex {
                            let currentPts = recipe.pointCurve(for: channel)
                            guard currentPts.indices.contains(idx) else { return }
                            let updated = ToneCurveMath.removeOrReset(at: idx, in: currentPts)
                            if updated != currentPts {
                                onBegin()
                                recipe.setPointCurve(updated, for: channel)
                                if idx > 0 && idx < currentPts.count - 1 { selectedIndex = nil }
                                snapTick += 1
                            }
                        }
                    }
            )
            .onChange(of: curveDragging) { _, active in
                if !active, activeIndex != nil {
                    activeIndex = nil
                    startedOnExistingPoint = false
                    dragPushedUndo = false
                    dragStartPoint = nil
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(channel.label) Tone Curve")
            .accessibilityIdentifier("editor.curve.canvas")
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: Parametric Sliders Mode (2×2 grid: all four visible, zero scroll conflict)

    private func parametricSlider(_ id: String, title: String,
                                  keyPath: WritableKeyPath<ToneCurveState, Double>) -> some View {
        GradeSlider(
            id: id,
            name: title,
            range: -100...100,
            value: Binding(get: { recipe[keyPath: keyPath] },
                           set: { recipe[keyPath: keyPath] = $0 }),
            defaultValue: 0,
            onBegin: onBegin)
    }

    private var parametricSliders: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                parametricSlider("curveHighlights", title: "Highlights", keyPath: \.curveHighlightsValue)
                parametricSlider("curveLights", title: "Lights", keyPath: \.curveLightsValue)
            }
            HStack(spacing: 14) {
                parametricSlider("curveDarks", title: "Darks", keyPath: \.curveDarksValue)
                parametricSlider("curveShadows", title: "Shadows", keyPath: \.curveShadowsValue)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .frame(maxHeight: .infinity)
    }
}
