import SwiftUI

/// Which Color Mixer mode is shown: the 8 classic colour bands or freeform Point / Wheel picks.
enum ColorMixerMode: String, CaseIterable, Identifiable {
    case bands, wheel
    var id: String { rawValue }
    var label: String {
        switch self {
        case .bands: "Bands"
        case .wheel: "Wheel"
        }
    }
}

/// Upgraded Color Mixer panel:
/// - **Bands**: 8 colour families with all 3 live colour-gradient sliders (Hue, Saturation,
///   Luminance) visible together; double-tap a swatch to reset just that band.
/// - **Wheel**: interactive Hue-Saturation colour wheel + up to 6 custom colour points
///   (picked on the wheel or straight from the photo with the Eyedropper) with Hue, Sat,
///   Lum and Range sliders.
/// - **Pick (Eyedropper)**: tap or drag anywhere on the photo to sample the pre-mixer colour
///   under a live magnifier loupe (selects the matching band in Bands mode, or pins a custom
///   point at that exact hue & saturation in Wheel mode).
/// - **Isolate (Eye)**: previews the exact pixels affected by the active band or point by
///   desaturating everything else on the photo.
struct ColorMixerView: View {
    @Binding var recipe: EditRecipe
    @Binding var mode: ColorMixerMode
    @Binding var selectedBand: ColorBand
    @Binding var selectedPointID: UUID?
    @Binding var isPicking: Bool
    @Binding var isolateActive: Bool
    var onBegin: () -> Void = {}
    var onTogglePick: () -> Void = {}

    static let maxPoints = 6

    private var hasBandEdits: Bool {
        recipe.mixer?.contains { $0 != 0 } == true
    }

    private var hasPointEdits: Bool {
        recipe.colorPoints?.contains(where: \.isActive) == true
    }

    private var activePointIndex: Int? {
        let list = recipe.colorPointList
        guard !list.isEmpty else { return nil }
        if let id = selectedPointID, let idx = list.firstIndex(where: { $0.id == id }) {
            return idx
        }
        return 0
    }

    private var activePoint: ColorMixerPoint? {
        guard let idx = activePointIndex else { return nil }
        return recipe.colorPointList[idx]
    }

    var body: some View {
        VStack(spacing: 8) {
            toolbar
            switch mode {
            case .bands:
                bandsContent
            case .wheel:
                wheelContent
            }
        }
    }

    // MARK: Toolbar (Bands | Wheel · Pick · Isolate)

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(ColorMixerMode.allCases) { m in
                    let selected = mode == m
                    let dot = (m == .bands ? hasBandEdits : hasPointEdits) && !selected
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { mode = m }
                        Haptics.selectionChanged()
                    } label: {
                        HStack(spacing: 4) {
                            Text(m.label)
                                .font(.system(size: 11.5, weight: .semibold))
                            if dot {
                                Circle().fill(Color.tan).frame(width: 4, height: 4)
                            }
                        }
                        .foregroundStyle(selected ? .black : .white.opacity(0.75))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(selected ? Color.white : Color.clear, in: Capsule())
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("editor.mixer.mode.\(m.rawValue)")
                }
            }
            .padding(2)
            .background(Color.white.opacity(0.1), in: Capsule())

            Spacer(minLength: 4)

            // Photo Eyedropper toggle
            Button {
                onTogglePick()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isPicking ? "eyedropper.full" : "eyedropper")
                        .font(.system(size: 12, weight: .semibold))
                    Text(isPicking ? "Picking" : "Pick")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(isPicking ? .black : .white.opacity(0.9))
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(isPicking ? Color.tan : Color.white.opacity(0.12), in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.94))
            .accessibilityIdentifier("editor.mixer.eyedropper")
            .accessibilityLabel(isPicking ? "Stop picking colour from photo" : "Pick colour from photo")
            .accessibilityAddTraits(isPicking ? .isSelected : [])

            // Show Affected Colours (Isolate) toggle
            let canIsolate = mode == .bands || activePoint != nil
            Button {
                guard canIsolate else { return }
                Haptics.selectionChanged()
                withAnimation(.snappy(duration: 0.18)) { isolateActive.toggle() }
            } label: {
                Image(systemName: isolateActive ? "eye.fill" : "eye")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isolateActive ? .black : .white.opacity(canIsolate ? 0.85 : 0.3))
                    .frame(width: 30, height: 30)
                    .background(isolateActive ? Color.tan : Color.white.opacity(0.12), in: Circle())
                    .frame(width: 38, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.92))
            .disabled(!canIsolate)
            .accessibilityIdentifier("editor.mixer.isolate")
            .accessibilityLabel(isolateActive ? "Hide affected colours preview" : "Show affected colours")
            .accessibilityAddTraits(isolateActive ? .isSelected : [])
        }
    }

    // MARK: Bands Mode (8 Swatches + All 3 H/S/L Gradient Sliders)

    private var bandsContent: some View {
        let base = selectedBand.rawValue * 3
        let bandHue = selectedBand.hue
        return VStack(spacing: 8) {
            HStack(spacing: 0) {
                ForEach(ColorBand.allCases) { band in
                    let selected = band == selectedBand
                    let values = recipe.mixerValues
                    let edited = (0..<3).contains { values[band.rawValue * 3 + $0] != 0 }
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { selectedBand = band }
                        Haptics.selectionChanged()
                    } label: {
                        VStack(spacing: 4) {
                            Circle()
                                .fill(Color(hue: band.hue / 360, saturation: 0.85, brightness: 0.95))
                                .frame(width: selected ? 26 : 21, height: selected ? 26 : 21)
                                .overlay(Circle().stroke(Color.white, lineWidth: selected ? 2.2 : 0))
                                .frame(height: 28)
                            Circle()
                                .fill(edited ? Color.tan : Color.clear)
                                .frame(width: 4, height: 4)
                        }
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(TapGesture(count: 2).onEnded { resetBand(band) })
                    .accessibilityLabel(band.name)
                    .accessibilityIdentifier("editor.mixer.band.\(band.name.lowercased())")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }

            VStack(spacing: 6) {
                ColorGradientSlider(
                    id: "mix\(base)",
                    name: "\(selectedBand.name) Hue",
                    range: -100...100,
                    value: bandBinding(base),
                    defaultValue: 0,
                    gradient: Self.hueGradient(center: bandHue, span: 40),
                    compact: true,
                    onBegin: onBegin
                )
                ColorGradientSlider(
                    id: "mix\(base + 1)",
                    name: "Saturation",
                    range: -100...100,
                    value: bandBinding(base + 1),
                    defaultValue: 0,
                    gradient: Self.satGradient(hue: bandHue),
                    compact: true,
                    onBegin: onBegin
                )
                ColorGradientSlider(
                    id: "mix\(base + 2)",
                    name: "Luminance",
                    range: -100...100,
                    value: bandBinding(base + 2),
                    defaultValue: 0,
                    gradient: Self.lumGradient(hue: bandHue),
                    compact: true,
                    onBegin: onBegin
                )
            }
        }
    }

    private func bandBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: { recipe.mixerValues[index] },
            set: { v in recipe.mixerValues[index] = v }
        )
    }

    private func resetBand(_ band: ColorBand) {
        let base = band.rawValue * 3
        let values = recipe.mixerValues
        guard (0..<3).contains(where: { values[base + $0] != 0 }) else { return }
        onBegin()
        Haptics.impact(.medium)
        var next = values
        next[base] = 0; next[base + 1] = 0; next[base + 2] = 0
        withAnimation(.snappy) { recipe.mixerValues = next }
    }

    // MARK: Wheel / Point Color Mode

    private var wheelContent: some View {
        let points = recipe.colorPointList
        let active = activePoint
        let wheelHue = active?.targetHue ?? 210

        return HStack(alignment: .top, spacing: 14) {
            // Left: Interactive Color Wheel + custom color swatch strip
            VStack(spacing: 8) {
                ColorWheelControl(
                    points: points,
                    selectedID: active?.id,
                    onSelect: { id in
                        selectedPointID = id
                        Haptics.selectionChanged()
                    },
                    onBegin: onBegin,
                    onMoveTarget: { hue, sat in
                        moveOrCreateActivePoint(hue: hue, saturation: sat)
                    }
                )
                .frame(width: 122, height: 122)
                .accessibilityIdentifier("editor.mixer.wheel")

                pointSwatchStrip(points: points, active: active)
            }
            .frame(width: 134)

            // Right: 4 compact gradient sliders (Hue, Sat, Lum, Range)
            VStack(spacing: 5) {
                ColorGradientSlider(
                    id: "pointHue",
                    name: active.map { "Hue · \(Int($0.targetHue.rounded()))°" } ?? "Hue",
                    range: -100...100,
                    value: pointBinding(\.hue, default: 0),
                    defaultValue: 0,
                    gradient: Self.hueGradient(center: wheelHue, span: 45),
                    compact: true,
                    onBegin: onBegin
                )
                ColorGradientSlider(
                    id: "pointSat",
                    name: "Saturation",
                    range: -100...100,
                    value: pointBinding(\.saturation, default: 0),
                    defaultValue: 0,
                    gradient: Self.satGradient(hue: wheelHue),
                    compact: true,
                    onBegin: onBegin
                )
                ColorGradientSlider(
                    id: "pointLum",
                    name: "Luminance",
                    range: -100...100,
                    value: pointBinding(\.luminance, default: 0),
                    defaultValue: 0,
                    gradient: Self.lumGradient(hue: wheelHue),
                    compact: true,
                    onBegin: onBegin
                )
                ColorGradientSlider(
                    id: "pointRange",
                    name: "Range",
                    range: 10...100,
                    value: pointBinding(\.range, default: 50),
                    defaultValue: 50,
                    gradient: LinearGradient(
                        colors: [Color.white.opacity(0.22), Color.tan.opacity(0.85)],
                        startPoint: .leading, endPoint: .trailing
                    ),
                    compact: true,
                    onBegin: onBegin
                )
            }
            .disabled(active == nil)
            .opacity(active == nil ? 0.38 : 1)
        }
    }

    private func pointSwatchStrip(points: [ColorMixerPoint], active: ColorMixerPoint?) -> some View {
        HStack(spacing: 5) {
            if points.isEmpty {
                Button {
                    addNewPoint()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                        Text("Tap wheel or +")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.white.opacity(0.1), in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("editor.mixer.point.add")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(points.enumerated()), id: \.element.id) { idx, pt in
                            let isSelected = pt.id == active?.id
                            Button {
                                withAnimation(.snappy(duration: 0.18)) { selectedPointID = pt.id }
                                Haptics.selectionChanged()
                            } label: {
                                SplitColorSwatch(point: pt, selected: isSelected)
                                    .frame(width: isSelected ? 22 : 18, height: isSelected ? 22 : 18)
                                    .frame(minWidth: 22, minHeight: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .simultaneousGesture(TapGesture(count: 2).onEnded { resetPoint(pt.id) })
                            .accessibilityIdentifier("editor.mixer.point.\(idx)")
                            .accessibilityLabel("Custom colour \(idx + 1), \(Int(pt.targetHue.rounded())) degrees")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 1)
                }
                .frame(maxWidth: 86)

                if points.count < Self.maxPoints {
                    Button {
                        addNewPoint()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 20, height: 20)
                            .background(Color.white.opacity(0.14), in: Circle())
                            .frame(minWidth: 24, minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("editor.mixer.point.add")
                    .accessibilityLabel("Add custom colour")
                }

                if let id = active?.id {
                    Button {
                        deletePoint(id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(width: 18, height: 18)
                            .background(Color.white.opacity(0.1), in: Circle())
                            .frame(minWidth: 22, minHeight: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("editor.mixer.point.delete")
                    .accessibilityLabel("Remove colour")
                }
            }
        }
        .frame(height: 28)
    }

    private func pointBinding(_ kp: WritableKeyPath<ColorMixerPoint, Double>, default fallback: Double) -> Binding<Double> {
        Binding(
            get: { activePoint?[keyPath: kp] ?? fallback },
            set: { v in
                guard let idx = activePointIndex else { return }
                var list = recipe.colorPointList
                list[idx][keyPath: kp] = v
                recipe.colorPointList = list
            }
        )
    }

    private func moveOrCreateActivePoint(hue: Double, saturation: Double) {
        var list = recipe.colorPointList
        let clampedSat = max(0.08, min(1.0, saturation))
        if let idx = activePointIndex {
            list[idx].targetHue = hue
            list[idx].targetSaturation = clampedSat
            recipe.colorPointList = list
            selectedPointID = list[idx].id
        } else {
            let pt = ColorMixerPoint(targetHue: hue, targetSaturation: clampedSat, targetLuminance: 0.5)
            list.append(pt)
            recipe.colorPointList = list
            selectedPointID = pt.id
        }
    }

    private func addNewPoint() {
        var list = recipe.colorPointList
        guard list.count < Self.maxPoints else { return }
        // Pick a well-spaced starter hue not already near an existing point.
        let candidates: [Double] = [210, 30, 120, 0, 60, 300]
        let hue = candidates.first { h in
            list.allSatisfy { ColorMixer.hueDistance($0.targetHue, h) > 25 }
        } ?? Double((list.count * 60) % 360)
        onBegin()
        Haptics.selectionChanged()
        let pt = ColorMixerPoint(targetHue: hue, targetSaturation: 0.75, targetLuminance: 0.5)
        list.append(pt)
        recipe.colorPointList = list
        selectedPointID = pt.id
    }

    private func resetPoint(_ id: UUID) {
        var list = recipe.colorPointList
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        guard list[idx].isActive || list[idx].range != 50 else { return }
        onBegin()
        Haptics.impact(.medium)
        list[idx].hue = 0
        list[idx].saturation = 0
        list[idx].luminance = 0
        list[idx].range = 50
        withAnimation(.snappy) { recipe.colorPointList = list }
    }

    private func deletePoint(_ id: UUID) {
        var list = recipe.colorPointList
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        onBegin()
        Haptics.impact(.light)
        list.remove(at: idx)
        recipe.colorPointList = list
        if list.isEmpty {
            selectedPointID = nil
            isolateActive = false
        } else {
            selectedPointID = list[min(idx, list.count - 1)].id
        }
    }

    // MARK: Live Gradient Tracks

    static func hueGradient(center: Double, span: Double) -> LinearGradient {
        let stops: [Color] = stride(from: -1.0, through: 1.0, by: 0.25).map { t in
            var h = (center + t * span).truncatingRemainder(dividingBy: 360)
            if h < 0 { h += 360 }
            return Color(hue: h / 360, saturation: 0.82, brightness: 0.92)
        }
        return LinearGradient(colors: stops, startPoint: .leading, endPoint: .trailing)
    }

    static func satGradient(hue: Double) -> LinearGradient {
        LinearGradient(
            colors: [
                Color(white: 0.45),
                Color(hue: hue / 360, saturation: 0.45, brightness: 0.82),
                Color(hue: hue / 360, saturation: 0.95, brightness: 0.95),
            ],
            startPoint: .leading, endPoint: .trailing
        )
    }

    static func lumGradient(hue: Double) -> LinearGradient {
        LinearGradient(
            colors: [
                Color(hue: hue / 360, saturation: 0.75, brightness: 0.2),
                Color(hue: hue / 360, saturation: 0.80, brightness: 0.75),
                Color(hue: hue / 360, saturation: 0.25, brightness: 1.0),
            ],
            startPoint: .leading, endPoint: .trailing
        )
    }
}

/// Split-circle swatch: left half shows the original target colour, right half shows the shifted result.
private struct SplitColorSwatch: View {
    let point: ColorMixerPoint
    let selected: Bool

    private func swiftColor(h: Double, s: Double, l: Double) -> Color {
        let (r, g, b) = ColorMixer.hslToRGB(h, s, max(0.28, min(0.75, l)))
        return Color(red: r, green: g, blue: b)
    }

    var body: some View {
        let before = swiftColor(h: point.targetHue, s: max(0.25, point.targetSaturation), l: point.targetLuminance)
        let afterHSL = point.shiftedHSL
        let after = swiftColor(h: afterHSL.h, s: max(0.05, afterHSL.s), l: afterHSL.l)
        ZStack {
            if point.isActive {
                HStack(spacing: 0) {
                    before
                    after
                }
                .clipShape(Circle())
            } else {
                Circle().fill(before)
            }
            Circle()
                .stroke(selected ? Color.white : Color.white.opacity(0.35), lineWidth: selected ? 2 : 1)
        }
    }
}

/// Interactive Hue-Saturation colour wheel with live Range halo and before→after shift vector.
private struct ColorWheelControl: View {
    let points: [ColorMixerPoint]
    let selectedID: UUID?
    let onSelect: (UUID) -> Void
    let onBegin: () -> Void
    let onMoveTarget: (Double, Double) -> Void

    @State private var dragging = false
    @State private var dragPushedUndo = false
    @State private var hitOtherID: UUID? = nil

    private static let spectrum: [Color] = stride(from: 0.0, through: 1.0, by: 1.0 / 12.0).map {
        Color(hue: $0, saturation: 0.92, brightness: 0.96)
    }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let radius = side / 2
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let active = points.first { $0.id == selectedID } ?? points.first

            ZStack {
                // Smooth HSV disc: 0° Red at 12 o'clock clockwise, neutral centre fading to vivid rim.
                Circle()
                    .fill(
                        AngularGradient(colors: Self.spectrum, center: .center,
                                        startAngle: .degrees(-90), endAngle: .degrees(270))
                    )
                    .overlay(
                        Circle().fill(
                            RadialGradient(colors: [Color(white: 0.55), Color(white: 0.55).opacity(0)],
                                           center: .center, startRadius: 0, endRadius: radius * 0.92)
                        )
                    )
                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1))
                    .frame(width: side, height: side)

                // Range halo around the active point (scales live with Range slider).
                if let active {
                    let pos = ColorWheelMath.point(hue: active.targetHue, saturation: active.targetSaturation,
                                                   center: center, radius: radius - 7)
                    let haloSize = CGFloat(16 + (active.range / 100) * 34)
                    Circle()
                        .stroke(Color.white.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 2.5]))
                        .fill(Color.white.opacity(0.1))
                        .frame(width: haloSize, height: haloSize)
                        .position(pos)
                        .allowsHitTesting(false)
                }

                // Inactive saved points (tappable to switch).
                ForEach(points.filter { $0.id != active?.id }) { pt in
                    let pos = ColorWheelMath.point(hue: pt.targetHue, saturation: pt.targetSaturation,
                                                   center: center, radius: radius - 7)
                    let (r, g, b) = ColorMixer.hslToRGB(pt.targetHue, max(0.3, pt.targetSaturation), 0.55)
                    Circle()
                        .fill(Color(red: r, green: g, blue: b))
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color.white.opacity(0.7), lineWidth: 1.25))
                        .shadow(color: .black.opacity(0.45), radius: 2)
                        .position(pos)
                        .allowsHitTesting(false)
                }

                // Active target handle + shifted output vector arrow when Hue or Sat is edited.
                if let active {
                    let src = ColorWheelMath.point(hue: active.targetHue, saturation: active.targetSaturation,
                                                   center: center, radius: radius - 7)
                    let shifted = active.shiftedHSL
                    let dst = ColorWheelMath.point(hue: shifted.h, saturation: shifted.s,
                                                   center: center, radius: radius - 7)

                    if active.hue != 0 || active.saturation != 0 {
                        Path { p in
                            p.move(to: src)
                            p.addLine(to: dst)
                        }
                        .stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2.5, 2]))
                        .allowsHitTesting(false)

                        let (sr, sg, sb) = ColorMixer.hslToRGB(shifted.h, shifted.s, max(0.3, min(0.75, shifted.l)))
                        Circle()
                            .fill(Color(red: sr, green: sg, blue: sb))
                            .frame(width: 10, height: 10)
                            .overlay(Circle().stroke(Color.tan, lineWidth: 1.5))
                            .shadow(color: .black.opacity(0.5), radius: 2)
                            .position(dst)
                            .allowsHitTesting(false)
                    }

                    let (r, g, b) = ColorMixer.hslToRGB(active.targetHue, max(0.2, active.targetSaturation), 0.55)
                    Circle()
                        .fill(Color(red: r, green: g, blue: b))
                        .frame(width: 18, height: 18)
                        .overlay(Circle().stroke(Color.white, lineWidth: 2.2))
                        .shadow(color: .black.opacity(0.55), radius: 3)
                        .position(src)
                        .allowsHitTesting(false)
                } else {
                    // Subtle centre reticle inviting a tap when no custom points exist yet.
                    Circle()
                        .stroke(Color.white.opacity(0.55), lineWidth: 1.2)
                        .frame(width: 12, height: 12)
                        .position(center)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let loc = g.location
                        if !dragging {
                            dragging = true
                            dragPushedUndo = false
                            // Tapping on another saved point selects it without pushing an undo step.
                            if let hit = points.first(where: { pt in
                                pt.id != active?.id &&
                                hypot(loc.x - ColorWheelMath.point(hue: pt.targetHue, saturation: pt.targetSaturation,
                                                                   center: center, radius: radius - 7).x,
                                      loc.y - ColorWheelMath.point(hue: pt.targetHue, saturation: pt.targetSaturation,
                                                                   center: center, radius: radius - 7).y) < 16
                            }) {
                                hitOtherID = hit.id
                                onSelect(hit.id)
                                return
                            }
                            hitOtherID = nil
                        }
                        if hitOtherID != nil {
                            // Only start moving the newly selected point if the user actually drags (> 6 pt).
                            guard hypot(g.translation.width, g.translation.height) > 6 else { return }
                            hitOtherID = nil
                        }
                        if !dragPushedUndo {
                            dragPushedUndo = true
                            onBegin()
                        }
                        let (h, s) = ColorWheelMath.hueSaturation(from: loc, center: center, radius: max(1, radius - 7))
                        onMoveTarget(h, s)
                    }
                    .onEnded { _ in
                        dragging = false
                        dragPushedUndo = false
                        hitOtherID = nil
                    }
            )
        }
    }
}

/// Colour-gradient slider matching `GradeSlider`'s exact ergonomics (vertical precision scrubbing,
/// default detent with haptic tick, double-tap reset, one undo step per drag) with a live colour
/// gradient track so hue, saturation and luminance shifts read immediately.
struct ColorGradientSlider: View {
    let id: String
    let name: String
    let range: ClosedRange<Double>
    @Binding var value: Double
    let defaultValue: Double
    let gradient: LinearGradient
    var compact: Bool = false
    var onBegin: () -> Void = {}

    @State private var lastDragX: CGFloat?
    @State private var rawValue: Double?
    @GestureState private var dragging = false
    @State private var dragMoved = false
    @State private var crossTick = 0

    private var label: String {
        let i = Int(value.rounded())
        return (range.lowerBound < 0 && i > 0) ? "+\(i)" : "\(i)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 5) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.system(size: compact ? 11 : 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                Spacer(minLength: 4)
                Text(label)
                    .font(.system(size: compact ? 11 : 12, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(value == defaultValue ? Color.white.opacity(0.45) : Color.tan)
                    .contentTransition(.numericText())
            }
            GeometryReader { geo in
                let w = geo.size.width
                let span = range.upperBound - range.lowerBound
                let x = CGFloat((value - range.lowerBound) / span) * w
                let d = CGFloat((defaultValue - range.lowerBound) / span) * w
                let thumb: CGFloat = compact ? 18 : 22
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(gradient)
                        .frame(height: compact ? 5 : 6)
                        .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                    // Default mark
                    Capsule()
                        .fill(Color.white.opacity(0.85))
                        .frame(width: 2, height: compact ? 9 : 10)
                        .offset(x: d - 1)
                    // Thumb
                    Circle()
                        .fill(Color.white)
                        .frame(width: thumb, height: thumb)
                        .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
                        .offset(x: min(max(0, x - thumb / 2), max(0, w - thumb)))
                }
                .frame(height: compact ? 22 : 26)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($dragging) { _, state, _ in state = true }
                        .onChanged { g in
                            if lastDragX == nil {
                                lastDragX = g.translation.width
                                rawValue = value
                            }
                            let dx = g.translation.width - (lastDragX ?? g.translation.width)
                            lastDragX = g.translation.width
                            let vy = abs(g.translation.height)
                            let precision: Double = vy < 30 ? 1.0 : vy < 90 ? 0.4 : 0.15
                            let delta = Double(dx / max(w, 1)) * span * precision
                            let nextRaw = min(max((rawValue ?? value) + delta, range.lowerBound), range.upperBound)
                            rawValue = nextRaw
                            var v = nextRaw
                            if abs(v - defaultValue) < span * 0.015 { v = defaultValue }
                            v = v.rounded()
                            if v != value {
                                if !dragMoved { dragMoved = true; onBegin() }
                                if (value - defaultValue).sign != (v - defaultValue).sign || v == defaultValue {
                                    crossTick += 1
                                }
                                value = v
                            }
                        }
                        .onEnded { _ in
                            lastDragX = nil
                            rawValue = nil
                            dragMoved = false
                        }
                )
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    guard value != defaultValue else { return }
                    onBegin()
                    withAnimation(.snappy) { value = defaultValue }
                })
            }
            .frame(height: compact ? 22 : 26)
        }
        .onChange(of: dragging) { _, active in
            if !active {
                lastDragX = nil
                rawValue = nil
                dragMoved = false
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: crossTick)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(label)
        .accessibilityIdentifier("editor.slider.\(id)")
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) / 50
            onBegin()
            value = min(max(value + (direction == .increment ? step : -step), range.lowerBound), range.upperBound)
        }
    }
}

/// Canvas overlay for the Color Mixer eyedropper loupe and Isolate mode chip.
struct ColorEyedropperOverlay: View {
    let isPicking: Bool
    let cursor: CGPoint?
    let sample: ColorMixer.Sample?
    let isolateActive: Bool
    let showHistogram: Bool
    let onDismissIsolate: () -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Top floating status pill (eyedropper guidance or Isolate reminder).
                VStack {
                    if isPicking {
                        HStack(spacing: 7) {
                            if let sample {
                                Circle()
                                    .fill(Color(red: sample.r, green: sample.g, blue: sample.b))
                                    .frame(width: 12, height: 12)
                                    .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 1))
                                Text(sample.isNearNeutral
                                     ? "Near neutral — pick a coloured area"
                                     : "\(sample.nearestBand.name) · \(Int(sample.hue.rounded()))°")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white)
                            } else {
                                Image(systemName: "eyedropper")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Color.tan)
                                Text("Tap or drag photo to pick a colour")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.black.opacity(0.78), in: Capsule())
                        .overlay(Capsule().stroke(Color.tan.opacity(0.55), lineWidth: 0.9))
                        .padding(.top, 10)
                        .padding(.trailing, showHistogram ? 140 : 0)
                        .allowsHitTesting(false)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("editor.mixer.pickHint")
                    } else if isolateActive {
                        Button {
                            onDismissIsolate()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "eye.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Color.tan)
                                Text("Showing affected colours")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.65))
                            }
                            .padding(.horizontal, 11).padding(.vertical, 6)
                            .background(.black.opacity(0.76), in: Capsule())
                            .overlay(Capsule().stroke(Color.tan.opacity(0.45), lineWidth: 0.8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 10)
                        .padding(.trailing, showHistogram ? 140 : 0)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Showing affected colours, tap to hide")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("editor.mixer.isolateChip")
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)

                // Floating magnifier loupe above the finger while dragging the eyedropper.
                if isPicking, let cursor, let sample {
                    let loupeSize: CGFloat = 58
                    let lx = min(max(loupeSize / 2 + 12, cursor.x), max(loupeSize / 2 + 12, geo.size.width - loupeSize / 2 - 12))
                    let preferredY = cursor.y - 72
                    let ly = preferredY < loupeSize / 2 + 44 ? min(geo.size.height - loupeSize / 2 - 12, cursor.y + 72) : preferredY
                    let sampledColor = Color(red: sample.r, green: sample.g, blue: sample.b)

                    ZStack {
                        // Subtle target crosshair right under the finger.
                        Circle()
                            .stroke(Color.white, lineWidth: 1.5)
                            .frame(width: 14, height: 14)
                            .shadow(color: .black.opacity(0.7), radius: 2)
                            .position(cursor)

                        // Floating colour loupe ring offset above finger.
                        ZStack {
                            Circle()
                                .fill(sampledColor)
                                .frame(width: loupeSize, height: loupeSize)
                            Circle()
                                .stroke(Color.black.opacity(0.45), lineWidth: 6)
                                .frame(width: loupeSize - 3, height: loupeSize - 3)
                            Circle()
                                .stroke(Color.white, lineWidth: 3)
                                .frame(width: loupeSize, height: loupeSize)
                            Circle()
                                .fill(Color.white)
                                .frame(width: 4, height: 4)
                                .shadow(color: .black.opacity(0.7), radius: 1)
                        }
                        .shadow(color: .black.opacity(0.6), radius: 8, y: 3)
                        .position(x: lx, y: ly)
                    }
                    .allowsHitTesting(false)
                }
            }
        }
    }
}
