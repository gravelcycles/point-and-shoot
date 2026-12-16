import SwiftUI
import UniformTypeIdentifiers

/// Preferences, Chromagraph-style: General · Camera · Processing, each option explained in
/// a line or two (including what it doesn't affect). Opens from the gear or a double-tap on
/// the viewfinder.
struct SettingsView: View {
    let camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .general
    @State private var showLockScreenHelp = false
    @State private var showRAWPicker = false
    @State private var showArchivePicker = false
    @State private var importing = false
    /// "Importing 3 of 12" while an import runs.
    @State private var importProgress: BatchProgress?
    @State private var importMessage: String?
    @State private var confirmReset: ResetKind?
    /// Turning Store Forever off would move this many photos to the Trash right away.
    @State private var confirmStopStoring = 0
    @State private var showDiagnostics = false

    enum Tab: String, CaseIterable, Identifiable {
        case general, camera, processing
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }

    enum ResetKind: Identifiable {
        case general, camera, export, grade
        var id: Self { self }
    }

    var body: some View {
        let s = camera.settings
        NavigationStack {
            Form {
                Section {
                    Picker("Section", selection: $tab) {
                        ForEach(Tab.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.tabs")
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))

                switch tab {
                case .general: general(s)
                case .camera: cameraTab(s)
                case .processing: processing(s)
                }

                Section {} footer: {
                    Text("Point & Shoot \(Diag.buildDescription)")
                        .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Preferences")
            .navigationDestination(isPresented: $showDiagnostics) { DiagnosticsView() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
            .background {
                Color.clear.sheet(isPresented: $showLockScreenHelp) { LockScreenHelp() }
                Color.clear.sheet(isPresented: $showRAWPicker) {
                    RAWPicker { results in
                        showRAWPicker = false
                        guard !results.isEmpty else { return }
                        importing = true
                        Task {
                            let grade = camera.settings.startingGrade ?? EditRecipe()
                            let r = await ShotArchive.importPicked(results, store: ShotStore.shared, grade: grade) { done, total in
                                importProgress = BatchProgress(verb: "Importing", done: done, total: total)
                            }
                            importing = false
                            importProgress = nil
                            importMessage = r.summary
                        }
                    }
                    .ignoresSafeArea()
                }
                Color.clear.fileImporter(isPresented: $showArchivePicker, allowedContentTypes: [.zip]) { result in
                    guard case .success(let url) = result else { return }
                    importing = true
                    Task {
                        do {
                            let r = try await ShotArchive.importZip(at: url, store: ShotStore.shared) { done, total in
                                importProgress = BatchProgress(verb: "Restoring", done: done, total: total)
                            }
                            importMessage = r.summary
                        } catch {
                            importMessage = error.localizedDescription
                        }
                        importing = false
                        importProgress = nil
                    }
                }
                Color.clear.alert("Import", isPresented: Binding(get: { importMessage != nil },
                                                                 set: { if !$0 { importMessage = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(importMessage ?? "")
                }
            }
            .confirmationDialog(resetTitle, isPresented: Binding(get: { confirmReset != nil },
                                                                  set: { if !$0 { confirmReset = nil } }),
                                titleVisibility: .visible) {
                Button("Reset", role: .destructive) { if let kind = confirmReset { reset(kind) } }
            }
        }
        .tint(.tan)
        .preferredColorScheme(.dark)
    }

    // MARK: General

    @ViewBuilder
    private func general(_ s: CameraSettings) -> some View {
        Section {
            Toggle("Store New Photos Forever", isOn: Binding(
                get: { camera.settings.storeForever },
                set: { on in
                    let due = on ? 0 : ShotRetention.dueForTrash(ShotStore.shared.shots, now: Date(), storeForever: false).count
                    if due > 0 { confirmStopStoring = due } else { camera.update { $0.storeForever = on } }
                }))
                .accessibilityIdentifier("settings.storeForever")
                // Its own anchor (one presentation per view).
                .confirmationDialog(
                    confirmStopStoring == 1 ? "1 photo is older than 30 days" : "\(confirmStopStoring) photos are older than 30 days",
                    isPresented: Binding(get: { confirmStopStoring > 0 }, set: { if !$0 { confirmStopStoring = 0 } }),
                    titleVisibility: .visible) {
                    Button("Move to Trash", role: .destructive) {
                        camera.update { $0.storeForever = false }
                        ShotStore.shared.applyRetention(storeForever: false)
                    }
                } message: {
                    Text("Without Store Forever, photos not tagged Keep move to the Trash after 30 days. These are already past that. Tag the ones you want with Keep first, or cancel.")
                }
        } header: {
            Text("RAW File Storage")
        } footer: {
            Text("When off, photos move to the Trash 30 days after they're taken unless tagged Keep (the bookmark in the viewer). The Trash empties itself after another 30 days. Exported photos stay in Photos.")
        }
        Section {
            Toggle("Auto Export", isOn: camera.binding(\.autoExport))
                .accessibilityIdentifier("settings.autoExport")
        } header: {
            Text("Auto Export to Photo Library")
        } footer: {
            Text("Saves every new photo to your Photo Library with its look, right after it's developed. When off, nothing reaches Photos until you tap Export.")
        }
        Section {
            Toggle("Geotag Photos", isOn: camera.binding(\.saveLocation))
        } header: {
            Text("Location")
        } footer: {
            Text("Saves where each photo was taken, in the RAW and in anything you export or share. Uses GPS, so it works in airplane mode; the first fix can take a minute without signal.")
        }
        Section {
            Button {
                showRAWPicker = true
            } label: {
                HStack {
                    Text("Import RAW Photos…")
                    Spacer()
                    if importing { ProgressView() } else { Image(systemName: "square.and.arrow.down") }
                }
            }
            .disabled(importing)
            .settingsRow()
            .accessibilityIdentifier("settings.importRAW")
            if let p = importProgress, p.verb == "Importing" { importProgressRow(p) }
        } header: {
            Text("Import from Photos")
        } footer: {
            Text("Copies RAW files from your Photo Library into Point & Shoot, with your default grade. The originals stay in Photos.")
        }
        Section {
            Button {
                showArchivePicker = true
            } label: {
                HStack {
                    Text("Import Archive…")
                    Spacer()
                    Image(systemName: "archivebox")
                }
            }
            .disabled(importing)
            .settingsRow()
            .accessibilityIdentifier("settings.importArchive")
            if let p = importProgress, p.verb == "Restoring" { importProgressRow(p) }
        } header: {
            Text("Import Archive")
        } footer: {
            Text("Brings back a zip made with Archive RAW… in the grid, with each photo's grade. Photos already in your library are skipped.")
        }
        Section {
            Button("Lock Screen Camera Setup…") { showLockScreenHelp = true }
                .settingsRow()
        } header: {
            Text("Lock Screen")
        } footer: {
            Text("Open Point & Shoot from the Lock Screen, the Action button or Control Center. Lock Screen shots move into the library the next time you open the app.")
        }
        Section {
            Button("Show Introduction") {
                dismiss()
                IntroView.requestShow()
            }
            .settingsRow()
            .accessibilityIdentifier("settings.showIntro")
            LabeledContent("Version", value: Diag.buildDescription)
            // A button rather than a NavigationLink, for the same clear pressed state.
            Button { showDiagnostics = true } label: {
                HStack {
                    Text("Diagnostics")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .settingsRow(plain: true)
            .accessibilityIdentifier("settings.diagnostics")
        } header: {
            Text("Help")
        } footer: {
            Text("Diagnostics is a log of what the app did and what went wrong. Share it with a bug report.")
        }
        Section {
            Button("Reset General Settings", role: .destructive) { confirmReset = .general }
                .settingsRow()
        } footer: {
            Text("Factory settings for auto export and geotagging. Store New Photos Forever is left as it is.")
        }
    }

    // MARK: Camera

    @ViewBuilder
    private func cameraTab(_ s: CameraSettings) -> some View {
        Section {
            if s.proRAWAvailable {
                Picker("RAW", selection: Binding(get: { s.prefersProRAW ? RawMode.proRAW : .bayer },
                                                 set: { v in camera.update { $0.rawMode = v } })) {
                    Text(RawMode.proRAW.choice).tag(RawMode.proRAW)
                    Text(RawMode.bayer.choice).tag(RawMode.bayer)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.rawMode")
            } else {
                LabeledContent("RAW", value: "Bayer RAW")
                    .accessibilityIdentifier("settings.rawMode")
            }
            if s.shootsProRAW && camera.supportsMaxResolution {
                Picker("Resolution", selection: camera.binding(\.resolution)) {
                    ForEach(PhotoResolution.allCases) { Text($0.label).tag($0) }
                }
            }
        } header: {
            Text("RAW Format")
        } footer: {
            if let reason = s.proRAWUnavailableReason {
                Text(reason + " " + RawMode.bayer.tradeoff)
            } else {
                Text((s.prefersProRAW ? RawMode.proRAW : .bayer).tradeoff)
            }
        }
        Section {
            Picker("Flash", selection: camera.binding(\.flash)) {
                ForEach(FlashSetting.allCases) { Text($0.menuLabel).tag($0) }
            }
            Picker("Self-timer", selection: camera.binding(\.selfTimer)) {
                ForEach(SelfTimer.allCases) { Text($0.label).tag($0) }
            }
        } header: {
            Text("Shooting")
        }
        Section {
            Toggle("Grid", isOn: camera.binding(\.showGrid))
            Toggle("Level", isOn: camera.binding(\.showLevel))
            Toggle("Histogram", isOn: camera.binding(\.showHistogram))
            Toggle("Focus peaking", isOn: camera.binding(\.focusPeaking))
            if s.focusPeaking {
                Picker("Peaking color", selection: camera.binding(\.peakingColor)) {
                    ForEach(PeakingColor.allCases) { Text($0.rawValue.capitalized).tag($0) }
                }
            }
            Toggle("Zebras", isOn: camera.binding(\.zebras))
            if s.zebras {
                HStack {
                    Text("Threshold")
                    Slider(value: camera.binding(\.zebraThreshold), in: 0.7...1.0, step: 0.01)
                    Text("\(Int(s.zebraThreshold * 100))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
            }
            Picker("Frame lines", selection: camera.binding(\.frameLines)) {
                ForEach(FrameLines.allCases) { Text($0.label).tag($0) }
            }
        } header: {
            Text("Viewfinder")
        } footer: {
            Text("Focus peaking shows while focusing by hand. Frame lines mark a crop; the whole frame is always saved.")
        }
        Section {
            Toggle("Volume buttons take photo", isOn: camera.binding(\.volumeShutter))
            Toggle("Haptics", isOn: camera.binding(\.haptics))
            // Where iOS can't mute it, the click always plays: show that honestly.
            let canMute = camera.canSilenceShutter || TestHooks.isUITest
            Toggle("Shutter sound", isOn: canMute ? camera.binding(\.shutterSound) : .constant(true))
                .disabled(!canMute)
        } header: {
            Text("Controls & Sound")
        } footer: {
            Text(camera.canSilenceShutter || TestHooks.isUITest
                 ? "The shutter is silent unless Shutter sound is on."
                 : "This iPhone or region doesn't let apps mute the shutter. The Ring/Silent switch still does.")
        }
        experimental(s)
        Section {
            Button("Reset Camera Settings", role: .destructive) { confirmReset = .camera }
                .settingsRow()
        } footer: {
            Text("Factory settings for RAW format, shooting, viewfinder and controls. Your library, export options and default grade stay as they are.")
        }
    }

    // MARK: Experimental

    /// New features, each with its own switch, until they've proven themselves on the phone.
    @ViewBuilder
    private func experimental(_ s: CameraSettings) -> some View {
        Section {
            Toggle("Exposure warnings", isOn: camera.binding(\.exposureWarnings))
                .accessibilityIdentifier("settings.exposureWarnings")
            Toggle("White balance eyedropper", isOn: camera.binding(\.wbEyedropper))
                .accessibilityIdentifier("settings.wbEyedropper")
            Toggle("Plain live view", isOn: camera.binding(\.plainLiveView))
                .accessibilityIdentifier("settings.plainLiveView")
            Toggle("All lenses at once", isOn: camera.binding(\.allLenses))
                .accessibilityIdentifier("settings.allLenses")
        } header: {
            Text("Experimental")
        } footer: {
            Text("Exposure warnings: ▲ by EV when highlights blow out, ▼ when the picture is mostly dark; hold EV to flash those areas. The viewer says when a photo's RAW clipped. The eyedropper on the WB dial sets white balance from a grey or white you tap. Plain live view shows the clean viewfinder without the capture look (the look still applies to every photo you take). All lenses at once saves a photo from every back lens (0.5, 1×, 2…) with each press; they may come as HEIF rather than RAW.")
        }
    }

    // MARK: Processing

    @ViewBuilder
    private func processing(_ s: CameraSettings) -> some View {
        Section {
            Picker("Format", selection: camera.binding(\.exportFormat)) {
                ForEach(ShotRenderer.ExportFormat.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Export Size", selection: camera.binding(\.exportMaxSide)) {
                Text("1,920 px").tag(1920)
                Text("2,880 px").tag(2880)
                Text("3,840 px").tag(3840)
                Text("Actual Size").tag(0)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Export Quality")
                    Spacer()
                    Text("\(Int((s.exportQuality * 100).rounded()))%").monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: camera.binding(\.exportQuality), in: 0.5...1, step: 0.05)
            }
            Button("Reset to Defaults") { reset(.export) }
                .settingsRow()
                .disabled(s.exportFormat == .heif && s.exportMaxSide == 2880 && s.exportQuality == 1)
        } header: {
            Text("Export Options")
        } footer: {
            Text("For every export and share. Export Size is the longest side; Actual Size keeps each photo's own (cropped) resolution.")
        }
        DefaultGradeSection(camera: camera)
        EditorControlsSection()
    }

    /// "Importing 3 of 12" and a bar, under the import buttons while an import runs.
    private func importProgressRow(_ p: BatchProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(p.text).font(.footnote).monospacedDigit().foregroundStyle(.secondary)
            if p.total > 1 { ProgressView(value: Double(p.done), total: Double(p.total)).tint(.tan) }
        }
        .accessibilityIdentifier("settings.importProgress")
    }

    // MARK: Resets

    private var resetTitle: String {
        switch confirmReset {
        case .general: "Reset General Settings?"
        case .camera: "Reset Camera Settings?"
        default: "Reset?"
        }
    }

    private func reset(_ kind: ResetKind) {
        let fresh = CameraSettings()
        camera.update { s in
            switch kind {
            case .general:
                // Store Forever stays as it is: turning it off can trash photos, and that
                // has its own confirmation on the toggle.
                s.autoExport = fresh.autoExport
                s.saveLocation = fresh.saveLocation
            case .camera:
                var next = fresh
                // Keep the library, export and grade settings, and the look/lens you're on.
                next.storeForever = s.storeForever
                next.autoExport = s.autoExport
                next.saveLocation = s.saveLocation
                next.exportFormat = s.exportFormat
                next.exportMaxSide = s.exportMaxSide
                next.exportQuality = s.exportQuality
                next.defaultGrade = s.defaultGrade
                next.captureLook = s.captureLook
                next.lastLensID = s.lastLensID
                next.proRAWAvailable = s.proRAWAvailable   // what the phone can do, not a choice
                s = next
            case .export:
                s.exportFormat = fresh.exportFormat
                s.exportMaxSide = fresh.exportMaxSide
                s.exportQuality = fresh.exportQuality
            case .grade:
                s.defaultGrade = nil
            }
        }
        Haptics.success()
    }
}

/// The grade every new photo starts with: a look plus Tone, Color and Texture sliders, the
/// same ones as the editor. It's also what the editor's "Reset This Image" restores.
struct DefaultGradeSection: View {
    let camera: CameraController
    @State private var open: Set<String> = []

    /// The saved default grade (independent of the camera's LOOK strip). Turning a look on or
    /// off while shooting never clears or hides it.
    private var base: EditRecipe {
        camera.settings.savedDefaultGrade ?? EditRecipe()
    }

    private func defaultLookName(_ g: EditRecipe) -> String {
        Look.named(g.look)?.name ?? "Original"
    }

    private func mismatchTitle(_ s: CameraSettings) -> String {
        if let active = Look.named(s.captureLook) {
            return "Camera is on \(active.name)"
        }
        return "Camera look is off"
    }

    private func mismatchDetail(_ s: CameraSettings, grade g: EditRecipe) -> String {
        let activeName = Look.named(s.captureLook)?.name ?? "Original"
        let targetName = defaultLookName(g)
        return "New photos start from \(activeName) until you pick \(targetName)."
    }

    private func slider(_ id: String) -> some View {
        let a = Adjustment.catalog[id]!
        return SettingsGradeRow(adjustment: a, value: base[keyPath: a.keyPath]) { v in
            var g = base
            g[keyPath: a.keyPath] = v
            camera.update { $0.defaultGrade = g }
        }
    }

    private func group<Content: View>(_ id: String, _ title: String, summary: String,
                                      @ViewBuilder content: @escaping () -> Content) -> some View {
        DisclosureGroup(isExpanded: Binding(get: { open.contains(id) },
                                            set: { if $0 { open.insert(id) } else { open.remove(id) } })) {
            content()
        } label: {
            HStack {
                Text(title)
                Spacer()
                Text(summary).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    var body: some View {
        let s = camera.settings
        let g = base
        Section {
            Picker("Look", selection: Binding(get: { g.look ?? "none" },
                                              set: { id in
                                                  let look = Look.all.first { $0.id == id } ?? Look.all[0]
                                                  camera.update {
                                                      $0.defaultGrade = look.id == "none" ? nil : look.recipe
                                                      $0.captureLook = look.id == "none" ? nil : look.id
                                                  }
                                              })) {
                ForEach(Look.all) { Text($0.name).tag($0.id) }
            }
            .accessibilityIdentifier("settings.defaultLook")
            if s.defaultGrade != nil && !s.defaultGradeMatchesActiveLook {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mismatchTitle(s))
                            .font(.footnote.weight(.medium))
                        Text(mismatchDetail(s, grade: g))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("Use") {
                        camera.setCaptureLook(g.look)
                    }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
                    .tint(.yellow)
                    .fixedSize()
                    .accessibilityIdentifier("settings.useDefaultGrade")
                }
            }
            group("tone", "Tone", summary: String(format: "%+.1f Stops · Contrast %d", g.exposure / 50, Int(g.contrast))) {
                slider("exposure")
                slider("contrast")
                if g.film != nil { slider("pivot") }
                slider("highlights")
                slider("shadows")
            }
            group("color", "Color", summary: "Warmth \(Int(g.warmth)) · Sat \(Int(g.saturation))") {
                slider("warmth")
                slider("tint")
                slider("saturation")
                Toggle("B&W", isOn: Binding(get: { g.mono }, set: { v in
                    var next = g
                    next.mono = v
                    camera.update { $0.defaultGrade = next }
                }))
                if g.film != nil { slider("crossover") }
            }
            // Grain is the film's: a photo without a look starts clean, and grain is added
            // in the editor (Details → Grain).
            group("texture", "Texture", summary: g.film != nil
                  ? "Grain \(Int(g.grain)) · Halation \(Int(g.filmHalation))" : "Vignette \(Int(g.vignette))") {
                if g.film != nil {
                    slider("grain")
                    slider("grainSize")
                    slider("halation")
                }
                slider("vignette")
            }
            Button("Reset to Defaults") { camera.update { $0.defaultGrade = nil } }
                .settingsRow()
                .disabled(s.defaultGrade == nil)
        } header: {
            Text("Default Grade")
        } footer: {
            Text("Saved independently of the camera's LOOK strip: turning a look on or off while shooting won't change this grade. Applies to new photos whenever the camera is on this look, and to Reset This Image in the editor. Without a look, photos start without grain; add it in the editor.")
        }
    }
}

/// Which of the editor's optional controls show (all by default). Stored in the same
/// place the editor reads (`EditorExtra.storageKey`).
private struct EditorControlsSection: View {
    @AppStorage(EditorExtra.storageKey) private var hidden = ""

    var body: some View {
        Section {
            ForEach(EditorExtra.allCases) { extra in
                Toggle(isOn: Binding(get: { !EditorExtra.hidden(hidden).contains(extra) },
                                     set: { on in
                                         var set = EditorExtra.hidden(hidden)
                                         if on { set.remove(extra) } else { set.insert(extra) }
                                         hidden = EditorExtra.store(set)
                                     })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(extra.name)
                        Text(extra.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settings.extra.\(extra.rawValue)")
            }
        } header: {
            Text("Editor Controls")
        } footer: {
            Text("Extra controls in the editor. Turning one off hides it; photos already edited with it keep the edit.")
        }
    }
}

/// A default-grade slider for the Form: the system slider (it scrolls with the list and
/// only moves on a horizontal drag), saved once when the drag ends, not on every tick.
private struct SettingsGradeRow: View {
    let adjustment: Adjustment
    let value: Double
    let commit: (Double) -> Void
    @State private var draft: Double?

    var body: some View {
        let v = draft ?? value
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(adjustment.name)
                Spacer()
                Text(adjustment.label(v))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { draft ?? value }, set: { draft = $0.rounded() }),
                   in: adjustment.range) { editing in
                if !editing, let d = draft {
                    commit(d)
                    draft = nil
                }
            }
            // On the slider itself: VoiceOver adjusts without a drag, so commit each step.
            .accessibilityAdjustableAction { direction in
                let step = (adjustment.range.upperBound - adjustment.range.lowerBound) / 50
                let next = min(max(value + (direction == .increment ? step : -step), adjustment.range.lowerBound),
                               adjustment.range.upperBound)
                commit(next.rounded())
            }
        }
        .accessibilityIdentifier("settings.grade.\(adjustment.id)")
    }
}

/// How to reach the camera without unlocking.
private struct LockScreenHelp: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Lock Screen") {
                    Text("Touch and hold the Lock Screen, tap Customize, then Lock Screen. Tap a bottom control, remove the default, and pick Point & Shoot → Camera.")
                }
                Section("Control Center") {
                    Text("Open Control Center, tap +, then Add a Control, and pick Point & Shoot → Camera.")
                }
                Section("Action Button") {
                    Text("Settings → Action Button → Controls → Point & Shoot → Camera.")
                }
                Section {
                    Text("Lock Screen shots are RAW and wait until you open the app, then move into the library with your default look.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Lock Screen Camera")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// A Preferences button row that lights up the moment it's touched. List rows only
/// highlight after a short delay (so scrolls don't flash them), and a quick tap often showed
/// nothing at all. Fills the row (`settingsRow()` zeroes its insets) and pads it back.
struct SettingsRowStyle: ButtonStyle {
    /// Primary-coloured text (a row that opens a page), rather than the tint.
    var plain = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(configuration.role == .destructive ? AnyShapeStyle(Color.red)
                             : plain ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint))
            .opacity(isEnabled ? 1 : 0.4)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 20)
            .contentShape(Rectangle())
            .background(configuration.isPressed ? Color.white.opacity(0.16) : Color.clear)
            .animation(configuration.isPressed ? nil : .easeOut(duration: 0.25), value: configuration.isPressed)
    }
}

extension View {
    func settingsRow(plain: Bool = false) -> some View {
        buttonStyle(SettingsRowStyle(plain: plain))
            .listRowInsets(EdgeInsets())
    }
}
