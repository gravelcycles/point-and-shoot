import SwiftUI

/// The top bar: a few big, obviously-tappable buttons and one format pill.
///
/// Every control has a visible background, a 44 pt tap target and a haptic click, and the
/// cryptic format badges are gone. Instead the pill states what you'll capture
/// ("ProRAW · Phromagraph") and opens a panel with labelled choices, so nothing changes blindly.
struct TopBar: View {
    let camera: CameraController
    let rotation: Angle
    @Binding var showSettings: Bool
    @Binding var showFormat: Bool
    /// When set (Lock Screen extension), tapping Settings unlocks and opens the full app.
    var onOpenFullApp: (() -> Void)? = nil
    /// The dropdown open under the bar (Chromagraph's: labelled rows of choices).
    @State private var panel: TopPanel?

    enum TopPanel { case flash, timer }

    var body: some View {
        let s = camera.settings
        let haptics = s.haptics
        HStack(spacing: 6) {
            // Each opens a dropdown of its choices: nothing cycles blindly.
            TopBarButton(symbol: s.flash.symbol, active: s.flash != .off || panel == .flash,
                         enabled: camera.supportsFlash, rotation: rotation, haptics: haptics,
                         label: "Flash \(s.flash.rawValue)") { toggle(.flash) }
            .accessibilityIdentifier("topbar.flash")

            Spacer(minLength: 0)

            FormatPill(title: CameraFormat.summary(s),
                       highlighted: CameraFormat.isPro(s),
                       haptics: haptics) {
                showFormat = true
            }
            .accessibilityIdentifier("topbar.format")

            Spacer(minLength: 0)

            TopBarButton(symbol: "timer", caption: s.selfTimer == .off ? nil : s.selfTimer.label,
                         active: s.selfTimer != .off || panel == .timer, rotation: rotation,
                         haptics: haptics, label: "Self-timer") { toggle(.timer) }
            .accessibilityIdentifier("topbar.timer")
            GPSIndicator(tagger: camera.location, rotation: rotation) {
                camera.toggleLocation()
            }
            TopBarButton(symbol: "gearshape.fill", rotation: rotation,
                         haptics: haptics, label: onOpenFullApp == nil ? "Settings" : "Open Settings in app") {
                if let onOpenFullApp {
                    onOpenFullApp()
                } else {
                    showSettings = true
                }
            }
            .accessibilityIdentifier("topbar.settings")
            #if !APP_EXTENSION
            // Each presentation hangs off its own view: stacking a sheet and the photo
            // viewer's full-screen cover on one view kept Settings from ever appearing.
            .sheet(isPresented: $showSettings) {
                SettingsView(camera: camera)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
            }
            #endif
        }
        .foregroundStyle(.white)
        .overlay(alignment: .top) {
            if let panel {
                ZStack(alignment: .top) {
                    // A tap anywhere else closes it (and doesn't focus the viewfinder).
                    Color.white.opacity(0.001)
                        .frame(height: 1600)
                        .padding(.horizontal, -12)
                        .onTapGesture { close() }
                        .accessibilityHidden(true)
                    dropdown(panel, s)
                        .padding(.top, 50)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }
            }
        }
    }

    private func toggle(_ p: TopPanel) {
        withAnimation(.snappy(duration: 0.2)) { panel = panel == p ? nil : p }
    }

    private func close() {
        withAnimation(.snappy(duration: 0.2)) { panel = nil }
    }

    @ViewBuilder
    private func dropdown(_ p: TopPanel, _ s: CameraSettings) -> some View {
        switch p {
        case .flash:
            DropdownPanel {
                DropdownRow(title: "Flash", id: "flash", options: FlashSetting.allCases.map { ($0, $0.menuLabel) },
                            selection: s.flash, haptics: s.haptics) { v in
                    camera.update { $0.flash = v }
                    closeSoon()
                }
            }
        case .timer:
            DropdownPanel {
                DropdownRow(title: "Timer", id: "timer", options: SelfTimer.allCases.map { ($0, $0.label) },
                            selection: s.selfTimer, haptics: s.haptics) { v in
                    camera.update { $0.selfTimer = v }
                    closeSoon()
                }
            }
        }
    }

    /// After a pick, long enough to see it land.
    private func closeSoon() {
        let open = panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            if panel == open { close() }
        }
    }
}

/// The dark rounded card a top-bar dropdown sits in.
struct DropdownPanel<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(.horizontal, 18).padding(.vertical, 14)
            .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .environment(\.colorScheme, .dark)
    }
}

/// "TIMER   [Off] [3s] [10s]": a label and pill choices, the current one tan.
struct DropdownRow<Value: Hashable>: View {
    let title: String
    /// For accessibility identifiers: `<id>.<index>`.
    let id: String
    let options: [(Value, String)]
    let selection: Value
    var haptics = true
    let onPick: (Value) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 13, weight: .semibold))
                .kerning(0.6)
                .foregroundStyle(.white.opacity(0.6))
                .frame(width: 64, alignment: .leading)
            ForEach(options.indices, id: \.self) { i in
                let value = options[i].0
                let label = options[i].1
                let on = value == selection
                Button {
                    if haptics { Haptics.selectionChanged() }
                    onPick(value)
                } label: {
                    Text(label)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(on ? Color.black : Color.white)
                        .frame(width: 62, height: 36)
                        .background(Capsule().fill(on ? Color.tan : Color.white.opacity(0.14)))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.92))
                .accessibilityIdentifier("\(id).\(i)")
                .accessibilityLabel(label)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

/// Round button with a visible fill, so it reads as tappable; the whole 44 pt square responds.
struct TopBarButton: View {
    let symbol: String
    var caption: String? = nil
    var active = false
    var enabled = true
    let rotation: Angle
    var haptics = true
    let label: String
    let action: () -> Void

    @State private var taps = 0

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                if let caption {
                    Text(caption).font(.system(size: 12, weight: .bold, design: .rounded))
                }
            }
            .foregroundStyle(active ? Color.black : Color.white)
            .padding(.horizontal, caption == nil ? 0 : 10)
            .frame(minWidth: 38, minHeight: 38)
            .background(Capsule().fill(active ? Color.tan : Color.white.opacity(0.16)))
            .rotationEffect(rotation)
            .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(PressScaleStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.3)
        .sensoryFeedback(.impact(weight: .light), trigger: taps) { _, _ in haptics }
        .accessibilityLabel(label)
    }
}

/// "ProRAW · Phromagraph ▾": says what you'll capture; tap to change it.
struct FormatPill: View {
    let title: String
    var subtitle: String?
    let highlighted: Bool
    var haptics = true
    let action: () -> Void

    @State private var taps = 0

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            VStack(spacing: 1) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 9.5, weight: .semibold))
                        .opacity(0.65)
                }
            }
            .foregroundStyle(highlighted ? Color.black : Color.white)
            .padding(.horizontal, 14)
            .frame(minHeight: 38)
            .background(Capsule().fill(highlighted ? Color.tan : Color.white.opacity(0.16)))
            .frame(minHeight: 44)
        }
        .buttonStyle(PressScaleStyle(scale: 0.95))
        .sensoryFeedback(.impact(weight: .light), trigger: taps) { _, _ in haptics }
        .accessibilityLabel(title)
        .accessibilityHint("Change format")
    }
}

enum CameraFormat {
    static func summary(_ s: CameraSettings) -> String {
        let format = s.rawStack ? "RAW ×\(RawStackFrames.clamp(s.rawStackFrames))"
            : (s.shootsProRAW ? "ProRAW" : "RAW")
        let look = Look.named(s.activeLook)?.name
        return [format, look].compactMap { $0 }.joined(separator: " · ")
    }

    /// Highlight the pill while shooting ProRAW or Stacked RAW.
    static func isPro(_ s: CameraSettings) -> Bool {
        s.shootsProRAW || s.rawStack
    }
}

// MARK: - Format panels

/// Labelled choices for what a photo is saved as. Replaces tap-to-cycle badges.
struct CaptureFormatPanel: View {
    let camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @State private var headerHeight: CGFloat = 0
    @State private var bodyHeight: CGFloat = 0

    /// Initial sheet height before layout measures the exact content height.
    static func height(_ camera: CameraController) -> CGFloat {
        let s = camera.settings
        var h: CGFloat = 310
        if showsResolution(camera) { h += 96 }
        if s.rawStack { h += s.proRAWAvailable ? 275 : 205 }
        return h
    }

    /// Max resolution only means something on a 48 MP sensor, shooting ProRAW.
    static func showsResolution(_ camera: CameraController) -> Bool {
        #if !APP_EXTENSION
        let uiTest = TestHooks.isUITest
        #else
        let uiTest = false
        #endif
        return camera.settings.shootsProRAW && (camera.supportsMaxResolution || uiTest)
    }

    static func framesHint(_ frames: Int) -> String {
        switch RawStackFrames.clamp(frames) {
        case ...4: "Faster · ~1 stop cleaner"
        case ...8: "~1½ stops cleaner"
        default: "Cleanest · ~2 stops"
        }
    }

    static func protectChoiceLabel(_ setting: Int) -> String {
        switch setting {
        case HighlightProtect.auto: "Auto"
        case ...0: "Off"
        default: "−\(min(setting, HighlightProtect.maxStops))"
        }
    }

    static func protectHint(_ setting: Int) -> String {
        switch setting {
        case HighlightProtect.auto: "Auto · 0–3 EV"
        case ...0: "Off · metered"
        default: "−\(min(setting, HighlightProtect.maxStops)) EV"
        }
    }

    private var sheetHeight: CGFloat {
        if headerHeight > 0 && bodyHeight > 0 {
            return ceil(headerHeight + bodyHeight)
        }
        return Self.height(camera)
    }

    var body: some View {
        let s = camera.settings
        VStack(spacing: 0) {
            PanelHeader(title: "Photo format") { dismiss() }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 6)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    PanelRow(title: "RAW", note: rawNote(s)) {
                        if s.proRAWAvailable {
                            Picker("RAW", selection: Binding(get: { s.shootsProRAW ? RawMode.proRAW : .bayer },
                                                             set: { v in camera.update { $0.rawMode = v } })) {
                                ForEach([RawMode.proRAW, .bayer]) { mode in
                                    Text(mode.choice).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("format.rawMode")
                        } else {
                            // No ProRAW on this phone: nothing to choose, and the note says why.
                            Text("Bayer RAW")
                                .font(.system(size: 15, weight: .semibold))
                                .accessibilityIdentifier("format.rawFixed")
                        }
                    }

                    if Self.showsResolution(camera) {
                        PanelRow(title: "Resolution", note: resolutionNote(s)) {
                            Picker("Resolution", selection: camera.binding(\.resolution)) {
                                ForEach(PhotoResolution.allCases) { Text($0.label).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("format.resolution")
                        }
                    }

                    stackedRAWCard(s)
                }
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 20)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .sensoryFeedback(.selection, trigger: s) { _, _ in s.haptics }
        .preferredColorScheme(.dark)
        .presentationDetents([.height(sheetHeight)])
        .presentationDragIndicator(.visible)
    }

    private func stackedRAWCard(_ s: CameraSettings) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: Binding(
                get: { s.rawStack },
                set: { on in
                    withAnimation(.snappy(duration: 0.25)) {
                        camera.update { $0.rawStack = on }
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Stacked RAW")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(s.rawStack
                         ? "Merges Bayer RAW frames · hold still, 1×, no flash"
                         : "Merge a burst of Bayer RAW frames for less noise")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(.tan)
            .accessibilityIdentifier("format.rawStack")

            if s.rawStack {
                Divider().overlay(Color.white.opacity(0.1))

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("FRAMES")
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(.white.opacity(0.55))
                        Spacer(minLength: 4)
                        Text(Self.framesHint(s.rawStackFrames))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    Picker("Frames", selection: camera.binding(\.rawStackFrames)) {
                        ForEach(RawStackFrames.choices, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("format.rawStackFrames")
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("PROTECT HIGHLIGHTS")
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Self.protectHint(s.rawStackProtect))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    Picker("Protect highlights", selection: camera.binding(\.rawStackProtect)) {
                        ForEach(HighlightProtect.choices, id: \.self) { choice in
                            Text(Self.protectChoiceLabel(choice)).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("format.rawStackProtect")
                    Text("Shoots frames darker to save skies and windows, then lifts the merge back.")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if s.proRAWAvailable {
                    Divider().overlay(Color.white.opacity(0.1))

                    Toggle(isOn: camera.binding(\.rawStackCompare)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Also shoot normal ProRAW")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white)
                            Text("Saves a standard ProRAW alongside the stack to compare")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.6))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .tint(.tan)
                    .accessibilityIdentifier("format.rawStackCompare")
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(s.rawStack ? Color.tan.opacity(0.45) : Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private func rawNote(_ s: CameraSettings) -> String {
        if let reason = s.proRAWUnavailableReason {
            return s.rawStack ? reason : (reason + " " + RawMode.bayer.tradeoff)
        }
        if s.rawStack {
            return "Used when a shot can't stack (zoomed in or flash on)."
        }
        return (s.shootsProRAW ? RawMode.proRAW : .bayer).tradeoff
    }

    private func resolutionNote(_ s: CameraSettings) -> String {
        if s.rawStack {
            return s.stackComparesProRAW
                ? "For the normal ProRAW shot alongside the stack (12 MP is faster)."
                : "For ProRAW when a shot can't stack (12 MP is faster)."
        }
        return "ProRAW at the sensor's full 48 MP, or 12 MP (smaller files, faster)."
    }
}

struct PanelHeader: View {
    let title: String
    let done: () -> Void

    var body: some View {
        HStack {
            Text(title).font(.system(size: 17, weight: .bold))
            Spacer()
            Button("Done", action: done)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.tan)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityIdentifier("format.done")
        }
    }
}

struct PanelRow<Content: View>: View {
    let title: String
    let note: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.55))
            content()
            if let note {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
