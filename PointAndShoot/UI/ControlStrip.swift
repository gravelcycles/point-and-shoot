import SwiftUI

enum DialKind: String, CaseIterable, Identifiable {
    case focus, wb, iso, shutter, ev, look
    var id: String { rawValue }
}

/// The row of exposure readouts. Tan = you're in control; white = the camera is.
/// Fast-changing live readings (ISO, shutter, Kelvin, meter) live inside `LiveControlValue`
/// so 15 Hz meter updates never re-evaluate the whole strip or its gestures.
struct ControlStrip: View {
    let camera: CameraController
    @Binding var active: DialKind?
    /// EV was held to flash the exposure warnings: the tap that ends the press is ignored.
    @State private var heldEV = false
    @State private var evTouchDown = false
    @GestureState private var evTouching = false

    var body: some View {
        // Everything in one row: six cells of ~60 pt even on a 375 pt-wide phone.
        HStack(spacing: 0) {
            item(.focus, title: "FOCUS",
                 manual: camera.focusMode != .auto, enabled: camera.supportsManualFocus)
            item(.wb, title: "WB",
                 manual: camera.whiteBalance != .auto, enabled: camera.supportsCustomWB)
            item(.iso, title: "ISO",
                 manual: camera.exposureMode == .manual, enabled: camera.supportsCustomExposure)
            item(.shutter, title: "SHUTTER",
                 manual: camera.exposureMode != .auto, enabled: camera.supportsCustomExposure)
            item(.ev, title: camera.exposureMode == .manual ? "METER" : "EV",
                 manual: camera.exposureBias != 0, enabled: camera.exposureMode != .manual)
            item(.look, title: "LOOK",
                 manual: camera.settings.activeLook != nil, enabled: true)
        }
        .padding(.horizontal, 6)
    }

    private func item(_ kind: DialKind, title: String, manual: Bool, enabled: Bool) -> some View {
        // In Manual mode EV becomes METER: keep hold-to-blinkies active (only suppress opening
        // the EV dial and double-tap reset) so photographers can inspect clipping while in M.
        let blinkOnly = kind == .ev && !enabled && camera.settings.exposureWarnings
        return Button {
            if kind == .ev && heldEV { heldEV = false; return }
            guard enabled else {
                if blinkOnly { camera.toast = "Hold METER for exposure warnings" }
                return
            }
            withAnimation(.snappy(duration: 0.25)) { active = active == kind ? nil : kind }
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(0.6)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(.white.opacity(0.5))
                LiveControlValue(camera: camera, kind: kind, manual: manual)
            }
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, minHeight: 44)
            .overlay(alignment: .topTrailing) {
                if kind == .ev { ExposureBadge(camera: camera).offset(x: -1, y: 3) }
            }
            .background(active == kind ? Color.white.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(PressScaleStyle(scale: 0.94))
        // Hold the EV/METER readout: the viewfinder flashes what's blown (red) and crushed (blue)
        // until you let go. A long press never also opens the dial.
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.3, maximumDistance: 40).onEnded { _ in
            guard kind == .ev, camera.settings.exposureWarnings else { return }
            heldEV = true
            camera.blinkHeld = true
            camera.haptic(.light)
        }, including: kind == .ev ? .all : .subviews)
        .simultaneousGesture(DragGesture(minimumDistance: 0)
            .updating($evTouching) { _, state, _ in if kind == .ev { state = true } }
            .onChanged { _ in
                guard kind == .ev, !evTouchDown else { return }
                evTouchDown = true
                heldEV = false
            }.onEnded { _ in
                guard kind == .ev else { return }
                evTouchDown = false
                camera.blinkHeld = false
            }, including: kind == .ev ? .all : .subviews)
        .onChange(of: evTouching) { _, touching in
            if kind == .ev && !touching && (evTouchDown || camera.blinkHeld) {
                evTouchDown = false
                camera.blinkHeld = false
            }
        }
        // Double-tap any control to put it back on automatic.
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            guard enabled else { return }
            camera.resetToAuto(kind)
            withAnimation(.snappy(duration: 0.2)) { active = nil }
            camera.haptic(.medium)
            camera.toast = kind == .look ? "Look off" : "\(title.capitalized) → Auto"
        })
        .disabled(!enabled && !blinkOnly)
        .opacity(enabled ? 1 : (blinkOnly ? 0.65 : 0.35))
        .accessibilityIdentifier("strip.\(kind.rawValue)")
        .accessibilityHint(blinkOnly ? "Hold to preview exposure warnings" : "Double-tap to reset to automatic")
    }
}

/// Leaf view for each readout value so 15 Hz auto-exposure/WB ticks redraw only this text.
private struct LiveControlValue: View {
    let camera: CameraController
    let kind: DialKind
    let manual: Bool

    var body: some View {
        Text(value)
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .foregroundStyle(manual ? Color.tan : Color.white)
            .contentTransition(.numericText())
    }

    private var value: String {
        switch kind {
        case .focus:
            switch camera.focusMode {
            case .manual: String(format: "%.2f", camera.lensPosition)
            case .locked: "LOCK"
            case .auto: "AF"
            }
        case .wb:
            switch camera.whiteBalance {
            case .auto: "\(Int((camera.measuredKelvin / 100).rounded()) * 100)K"
            case .kelvin(let k): "\(Int(k))K"
            case .picked(let k, _): "\(Int(k))K"
            }
        case .iso:
            "\(Int(camera.iso.rounded()))"
        case .shutter:
            Stops.shutterLabel(camera.shutter)
        case .ev:
            camera.exposureMode == .manual ? Stops.evLabel(camera.meterOffset) : Stops.evLabel(camera.exposureBias)
        case .look:
            Look.named(camera.settings.activeLook)?.name ?? "Off"
        }
    }
}

/// ▲ red: highlights are blowing out in the live picture; ▼ blue: most of it is near black.
/// Its own view so the strip doesn't re-render with every reading (it changes only when a
/// warning starts or stops).
struct ExposureBadge: View {
    let camera: CameraController

    var body: some View {
        let w = camera.exposureWarning
        if camera.settings.exposureWarnings && !w.isEmpty {
            VStack(spacing: 0) {
                if w.over {
                    Image(systemName: "arrowtriangle.up.fill").foregroundStyle(Color(red: 1, green: 0.25, blue: 0.2))
                }
                if w.under {
                    Image(systemName: "arrowtriangle.down.fill").foregroundStyle(Color(red: 0.35, green: 0.6, blue: 1))
                }
            }
            .font(.system(size: 7, weight: .bold))
            .transition(.opacity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([w.over ? "Highlights blowing out" : nil, w.under ? "Mostly dark" : nil]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier("strip.ev.warning")
        }
    }
}

struct DialPanel: View {
    let kind: DialKind
    let camera: CameraController
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var showGuide = false

    private static let fullISO: Set<Float> = [25, 50, 100, 200, 400, 800, 1600, 3200, 6400, 12800]
    private static let fullShutter: [Double] = [1.0 / 8000, 1.0 / 4000, 1.0 / 2000, 1.0 / 1000, 1.0 / 500, 1.0 / 250,
                                                1.0 / 125, 1.0 / 60, 1.0 / 30, 1.0 / 15, 1.0 / 8, 1.0 / 4, 0.5, 1]

    var body: some View {
        HStack(spacing: 10) {
            Button(action: resetToAuto) {
                Text("A")
                    .font(.system(size: 14, weight: .heavy, design: .rounded))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(isAuto ? Color.tan : Color.white.opacity(0.15)))
                    .foregroundStyle(isAuto ? Color.black : Color.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.leading, -5)
            .accessibilityIdentifier("dial.auto")
            dial
        }
        .padding(.horizontal, 12)
    }

    /// Arms the white balance eyedropper: the next tap on the viewfinder picks a neutral.
    private var eyedropper: some View {
        let armed = camera.pickingWhiteBalance
        return Button {
            camera.haptic(.light)
            camera.pickingWhiteBalance.toggle()
            if camera.pickingWhiteBalance { camera.toast = "Tap something white or grey" }
        } label: {
            Image(systemName: "eyedropper")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(Circle().fill(armed ? Color.tan : Color.white.opacity(0.15)))
                .foregroundStyle(armed ? Color.black : Color.white)
                .contentShape(Circle().inset(by: -5))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("dial.eyedropper")
        .accessibilityValue(armed ? "armed" : "off")
        .accessibilityLabel("Pick white balance from the picture")
    }

    private var isAuto: Bool {
        switch kind {
        case .focus: camera.focusMode != .manual
        case .wb: camera.whiteBalance == .auto
        case .iso: camera.exposureMode != .manual
        case .shutter: camera.exposureMode == .auto
        case .ev: camera.exposureBias == 0
        case .look: camera.settings.captureLook == nil
        }
    }

    private func resetToAuto() {
        camera.haptic(.light)
        camera.resetToAuto(kind)
    }

    /// Square live previews of each look, like a social camera's filter strip, plus a
    /// guide that explains every look.
    private var filterStrip: some View {
        HStack(spacing: 6) {
            setMenu
            filterCards
            // Always visible (not scrolled away at the end of the strip).
            Button { showGuide = true } label: {
                VStack(spacing: 4) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 44, height: 50)
                        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text("About").font(.system(size: 10, weight: .semibold))
                }
                .frame(width: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.94))
            .accessibilityIdentifier("filter.info")
            .accessibilityLabel("About looks")
        }
        // Refresh the previews from the live camera every couple of seconds while open,
        // for the looks on show (and at once when the set changes).
        .task {
            refreshThumbnails()
            #if !APP_EXTENSION
            let interval = TestHooks.isUITest ? 3600 : 2
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                // While the roll or the editor covers the camera the session is stopped:
                // re-rendering ~20 looks from a stale frame would only compete with them.
                if camera.isSessionRunning { refreshThumbnails() }
            }
            #endif
        }
        .onChange(of: camera.settings.lookSet) { refreshThumbnails() }
        .sheet(isPresented: $showGuide) {
            FilterGuide(thumbnails: thumbnails, selectedID: camera.settings.activeLook,
                        looks: [Look.all[0]] + camera.settings.stripLooks) { id in
                camera.setCaptureLook(id)
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func refreshThumbnails() {
        camera.renderer.filterThumbnails(side: 120, looks: [Look.all[0]] + camera.settings.stripLooks) {
            thumbnails.merge($0) { _, new in new }
        }
    }

    /// Which named set of looks the strip shows (`LookSet`), or all of them.
    private var setMenu: some View {
        let current = LookSet.named(camera.settings.lookSet)
        return Menu {
            Picker("Look set", selection: Binding(
                get: { LookSet.named(camera.settings.lookSet)?.rawValue ?? "all" },   // unknown id = all
                set: { id in
                    camera.haptic(.light)
                    camera.update { $0.lookSet = id == "all" ? nil : id }
                })) {
                Text("All looks").tag("all")
                ForEach(LookSet.allCases) { set in
                    Text("\(set.name) (\(camera.settings.stripCount(of: set)))").tag(set.rawValue)
                }
            }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(current == nil ? Color.white : Color.tan)
                    .frame(width: 44, height: 50)
                    .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(current?.name ?? "All")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(current == nil ? Color.white : Color.tan)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(width: 52)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("filter.set")
        .accessibilityLabel("Look set: \(current?.name ?? "All looks")")
    }

    private var filterCards: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(camera.settings.stripLooks) { look in
                        let selected = camera.settings.activeLook == look.id
                        Button {
                            camera.haptic(.light)
                            camera.setCaptureLook(selected ? nil : look.id)
                        } label: {
                            VStack(spacing: 4) {
                                FilterSwatch(image: thumbnails[look.id], selected: selected, side: 50)
                                Text(look.name)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(selected ? Color.tan : Color.white)
                                    .lineLimit(1)
                            }
                            .frame(width: 58)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScaleStyle(scale: 0.94))
                        .id(look.id)
                        .accessibilityIdentifier("filter.\(look.id)")
                        .accessibilityLabel(look.name)
                    }
                }
                .padding(.horizontal, 4)
            }
            .onAppear {
                if let id = camera.settings.captureLook { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    @ViewBuilder
    private var dial: some View {
        let haptics = camera.settings.haptics
        switch kind {
        case .iso:
            let values = Stops.iso.filter { camera.isoRange.contains($0) }
            if values.isEmpty {
                Spacer()
            } else {
                ScrubDial(count: values.count,
                          index: Stops.nearestIndex(camera.iso, in: values, logScale: true),
                          label: { Self.fullISO.contains(values[$0]) ? "\(Int(values[$0]))" : nil },
                          onChange: { camera.setISO(values[$0]) },
                          haptics: haptics)
            }
        case .shutter:
            let values = Stops.shutter.filter { camera.shutterRange.contains($0) }
            if values.isEmpty {
                Spacer()
            } else {
                ScrubDial(count: values.count,
                          index: Stops.nearestIndex(camera.shutter, in: values, logScale: true),
                          label: { i in
                              let v = values[i]
                              return Self.fullShutter.contains { abs($0 - v) / v < 0.02 } ? Stops.shutterLabel(v) : nil
                          },
                          onChange: { camera.setShutter(values[$0]) },
                          haptics: haptics)
            }
        case .ev:
            let values = Stops.ev
            ScrubDial(count: values.count,
                      index: Stops.nearestIndex(camera.exposureBias, in: values),
                      label: { i in
                          let v = values[i]
                          return abs(v - v.rounded()) < 0.01 ? (v == 0 ? "0" : String(format: "%+.0f", v)) : nil
                      },
                      onChange: { camera.setExposureBias(values[$0]) },
                      haptics: haptics)
        case .wb:
            let values = Stops.kelvin
            let current = camera.whiteBalance.kelvin ?? camera.measuredKelvin
            ScrubDial(count: values.count,
                      index: Stops.nearestIndex(current, in: values),
                      label: { i in Int(values[i]) % 1000 == 0 ? "\(Int(values[i]) / 1000)K" : nil },
                      onChange: { camera.setWhiteBalance(.kelvin(values[$0])) },
                      accent: .orange,
                      haptics: haptics)
            if camera.settings.wbEyedropper { eyedropper }
        case .look:
            filterStrip
        case .focus:
            ScrubDial(count: 101,
                      index: Int((camera.lensPosition * 100).rounded()),
                      label: { i in
                          if i == 0 { return "NEAR" }
                          if i == 100 { return "∞" }
                          return i % 20 == 0 ? String(format: "%.1f", Double(i) / 100) : nil
                      },
                      onChange: { camera.setManualFocus(Float($0) / 100) },
                      accent: .green,
                      haptics: haptics)
        }
    }
}
