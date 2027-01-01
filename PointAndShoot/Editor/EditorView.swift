import SwiftUI

/// The editor's tools: Looks · Tone · Color · Mask · Film (on film looks) · Texture · Crop.
/// Export lives in the top header so the bottom bar stays balanced.
enum EditorTool: String, CaseIterable, Identifiable {
    case looks, tone, color, mask, film, texture, crop
    var id: String { rawValue }
    var label: String {
        switch self {
        case .looks: "Looks"
        case .tone: "Tone"
        case .color: "Color"
        case .mask: "Mask"
        case .film: "Film"
        case .texture: "Texture"
        case .crop: "Crop"
        }
    }
    var symbol: String {
        switch self {
        case .looks: "camera.filters"
        case .tone: "chart.line.uptrend.xyaxis"
        case .color: "paintpalette"
        case .mask: "circle.dashed.inset.filled"
        case .film: "film"
        case .texture: "circle.dotted"
        case .crop: "crop.rotate"
        }
    }
}

/// Optional control groups (kept for backwards-compatible Preferences & tests).
enum EditorExtra: String, CaseIterable, Identifiable {
    case printer, process, silver, halation, grading, curve, dehaze, masks, localTone, blackPoint
    var id: String { rawValue }
    static let storageKey = "editor.hiddenControls"

    var name: String {
        switch self {
        case .printer: "Printer Lights"
        case .process: "Push / Pull & Flashing"
        case .silver: "Silver Retention & Grain Colour"
        case .halation: "Halation Size & Colour"
        case .grading: "Colour Grading"
        case .curve: "Tone Curve"
        case .dehaze: "Dehaze"
        // Stored as "masks" (hidden ids in Preferences): the Subject mask was dropped, and
        // People and Foreground (Tone → Light) joined the sky.
        case .masks: "People, Foreground & Sky"
        // Stored as "localTone" (hidden ids in Preferences): Local Tone's slider was dropped.
        case .localTone: "Apple Tone"
        case .blackPoint: "Black Point"
        }
    }

    var detail: String {
        switch self {
        case .printer: "Film tool: time the print warmer, cooler, greener or more magenta, like a lab's printer points."
        case .process: "Film tool: push or pull the negative's development, and flash it to open up the deepest shadows."
        case .silver: "Film tool: leave silver in the print (bleach bypass), and set how coloured the grain is."
        case .halation: "Film tool: how far the glow around bright lights spreads, and its colour."
        case .grading: "Color: tint the shadows, midtones and highlights each their own colour."
        case .curve: "Tone: interactive Lightroom-style RGB & per-channel point curve with live histogram, plus parametric sliders."
        case .dehaze: "Texture: cut through haze, or add a soft one."
        case .masks: "Tone: lift or darken the people, everything but the sky, or just the sky, and change the sky's colour."
        case .localTone: "Looks tool, under the looks strip (RAW photos): how much of the iPhone's own local tone mapping the photo gets, lifting shade and holding skies as the viewfinder shows them."
        case .blackPoint: "Tone (RAW photos): where black sits in the RAW itself, for deep, rich, warm shadows."
        }
    }

    var isFilm: Bool { [.printer, .process, .silver, .halation].contains(self) }

    static func hidden(_ stored: String) -> Set<EditorExtra> {
        Set(stored.split(separator: ",").compactMap { EditorExtra(rawValue: String($0)) })
    }
    static func store(_ hidden: Set<EditorExtra>) -> String {
        hidden.map(\.rawValue).sorted().joined(separator: ",")
    }
}

/// One control in a sub-tab.
enum EditorControl: Identifiable {
    case slider(Adjustment)
    case toggle(id: String, name: String, keyPath: WritableKeyPath<EditRecipe, Bool>)
    /// Upgraded Colour Mixer: 8 classic bands + interactive Colour Wheel + photo Eyedropper + Isolate.
    case colorMixer
    /// Colour grading's Shadows / Midtones / Highlights zone switch (combines 3 tabs into 1).
    case gradeZone
    /// Lightroom-style interactive RGB / R / G / B point curve + parametric sliders.
    case toneCurve
    /// Focus Blur header: 1-tap Subject auto-focus + amber Focus Map toggle + tap hint.
    case focusHeader
    /// Grain header: Snapseed vs Chromagraph engine toggle + always-visible Pixel Size Grain button.
    case grainHeader

    var id: String {
        switch self {
        case .slider(let a): a.id
        case .toggle(let id, _, _): id
        case .colorMixer: "colorMixer"
        case .gradeZone: "gradeZone"
        case .toneCurve: "toneCurve"
        case .focusHeader: "focusHeader"
        case .grainHeader: "grainHeader"
        }
    }

    /// (help id, name) for the ⓘ card (`EditorHelp.controls`).
    var help: (id: String, name: String) {
        switch self {
        case .slider(let a): (a.id, a.name)
        case .toggle(let id, let name, _): (id, name)
        case .colorMixer: ("colorMixer", "Colour Mixer")
        case .gradeZone: ("gradeZone", "Shadows · Midtones · Highlights")
        case .toneCurve: ("toneCurve", "Tone Curve")
        case .focusHeader: ("focusHeader", "Tap-to-Focus & Auto Focus")
        case .grainHeader: ("grainHeader", "Grain Style & Pixel Size Grain")
        }
    }
}

struct EditorSubTab: Identifiable {
    let id: String
    let name: String
    let controls: [EditorControl]
}

/// Chromagraph-style editor: pick a tool, a sub-tab, then drag its sliders. Pinch and
/// two-finger pan zoom the photo; double-tap a slider to reset it.
struct EditorView: View {
    @State private var session: EditSession
    @Environment(\.dismiss) private var dismiss

    @State private var tool: EditorTool = .looks
    @State private var subTab: [EditorTool: String] = [:]
    @State private var showOriginal = false
    /// The crop tool (Photos-style): its live geometry, gestures and animations.
    @State private var cropper = CropController()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var undoStack: [EditRecipe] = []
    @State private var selectionTick = 0
    @State private var confirmDiscard = false
    @State private var colorBand: ColorBand = .red
    @State private var mixerMode: ColorMixerMode = .bands
    @State private var selectedColorPointID: UUID? = nil
    @State private var isMixerPicking = false
    @State private var mixerIsolateActive = false
    @State private var eyedropperCursor: CGPoint? = nil
    @State private var eyedropperSample: ColorMixer.Sample? = nil
    /// Colour grading zone: 0 shadows, 1 midtones, 2 highlights.
    @State private var gradeZone = 0
    @State private var showFilterGuide = false
    /// The ⓘ card for the current sub-tab.
    @State private var showControlHelp = false
    /// Remembers the last non-zero grain when toggling Grain off/on from the Looks panel.
    /// Remembers the last non-zero grain on the current look so toggling Grain off → on restores it.
    /// Cleared whenever the active look changes so P&S and Snapseed grain amounts never leak across looks.
    @State private var rememberedGrain: Double = 0
    /// Mask tool UI state.
    @State private var selectedMaskID: UUID? = nil
    @State private var showingMaskCreator = false
    @State private var isRefiningMask = false
    @State private var maskRefineTool: MaskRefineTool = .smart
    @State private var maskGroup: MaskAdjustmentGroup = .light
    @State private var maskOverlayPinned = false
    @State private var maskOverlayFlash = false
    @State private var overlayFlashTask: Task<Void, Never>? = nil
    @State private var canvasZoom = ZoomState.identity
    @State private var isCanvasPinching = false
    @State private var pendingZoomOutCacheClear = false
    @State private var brushSubtract = false
    @State private var brushSize: Double = 0.09
    @State private var brushEdgeAware = true
    @State private var smartTolerance: Double = 50
    @State private var smartMatchSimilar = false
    @State private var shapeExpand: Double = 0
    @State private var shapeSmartSnap = true
    @State private var liveMaskShape: MaskShapeSnap? = nil
    @State private var brushCursor: CGPoint? = nil
    @State private var showMaskHelp = false
    @State private var showMaskEngineSheet = false
    @State private var depthShowTools = false
    @State private var maskEngineOptions = MaskEngineOptions.load()
    @State private var focusMapPinned = false
    @State private var focusMapFlash = false
    @State private var focusFlashTask: Task<Void, Never>? = nil
    @State private var focusReticleTick = 0
    @State private var focusTapPushedUndo = false
    @State private var actionNotice: (id: UUID, message: String)? = nil
    /// The named set of looks the Looks tool shows (`LookSet` id, "all" = every look).
    @AppStorage("editor.lookSet") private var lookSet = "all"
    /// Optional live histogram overlay on the editor canvas (with shadow/highlight clipping triangles).
    @AppStorage("editor.showHistogram") private var showHistogram = false
    /// Per-panel `+ More` expansion — automatically resets to collapsed when switching tools.
    @State private var showMoreInTool = false
    /// Legacy per-control hidden list (honored if previously configured).
    @AppStorage(EditorExtra.storageKey) private var hiddenExtras = ""
    @State private var hiddenSet: Set<EditorExtra> = []
    private func shows(_ extra: EditorExtra) -> Bool { !hiddenSet.contains(extra) }
    /// Keep all 6 tools in stable positions so muscle memory never shifts; Film shows a
    /// clean prompt to pick a film look when editing Original.
    private var tools: [EditorTool] { EditorTool.allCases }

    /// Called with a short message ("Saved") after a successful save.
    private let onSaved: (String) -> Void
    /// The grade new shots start with ("Reset This Image" goes back to it).
    private let defaultGrade: EditRecipe?
    private let onSetDefault: (EditRecipe) -> Void
    /// Short badge shown in the info row when editing a version or batch draft.
    private let editBadge: String?
    /// When true, tapping Save commits even if no slider moved (e.g. creating a branched version).
    private let saveUnchanged: Bool

    init(shot: Shot, store: ShotStore, defaultGrade: EditRecipe? = nil,
         initialRecipe: EditRecipe? = nil,
         editBadge: String? = nil,
         saveUnchanged: Bool = false,
         onCommit: ((EditRecipe) -> Bool)? = nil,
         onSetDefault: @escaping (EditRecipe) -> Void = { _ in },
         onSaved: @escaping (String) -> Void = { _ in }) {
        _session = State(initialValue: EditSession(shot: shot, store: store,
                                                   initialRecipe: initialRecipe, onCommit: onCommit))
        self.defaultGrade = defaultGrade
        self.editBadge = editBadge
        self.saveUnchanged = saveUnchanged
        self.onSetDefault = onSetDefault
        self.onSaved = onSaved
    }

    // MARK: Sub-tabs

    private var isFilm: Bool { session.recipe.film != nil }

    private func adj(_ id: String) -> Adjustment {
        Adjustment.catalog[id]!
    }

    /// The Tone tool's sub-tabs in order. Black Point sits right after Contrast.
    /// Light (People/Foreground) and Whites/Blacks were removed — Tone Curve handles endpoints cleanly;
    /// older photos edited with them still render identically.
    /// `legacySky`: the photo has the old global Sky Exposure/Saturation set (before the Mask
    /// tool). It still renders, so its sliders stay here for that photo; new edits use a Sky mask.
    static func toneSubTabs(isFilm: Bool, hasRAW: Bool, hidden: Set<EditorExtra>, advanced: Bool = false,
                            legacySky: Bool = false) -> [EditorSubTab] {
        let adj: (String) -> Adjustment = { Adjustment.catalog[$0]! }
        let shows: (EditorExtra) -> Bool = { !hidden.contains($0) }
        var tabs = [
            EditorSubTab(id: "exposure", name: "Exposure", controls: [.slider(adj("exposure"))]),
            EditorSubTab(id: "brilliance", name: "Brilliance", controls: [.slider(adj("brilliance"))]),
            // Film looks: Contrast turns about a Pivot (like Chromagraph's); Fade lives in Film.
            EditorSubTab(id: "contrast", name: "Contrast",
                         controls: [.slider(adj("contrast")), .slider(adj(isFilm ? "pivot" : "fade"))]),
        ]
        // The RAW develop's black (the look of the first protected stacks, on any RAW).
        if hasRAW && shows(.blackPoint) {
            tabs.append(EditorSubTab(id: "blackPoint", name: "Black Point", controls: [.slider(adj("rawBlack"))]))
        }
        if shows(.curve) {
            tabs.append(EditorSubTab(id: "toneCurve", name: "Curve", controls: [.toneCurve]))
        }
        tabs.append(EditorSubTab(id: "shadowHighlight", name: "Shadow/Highlight",
                                 controls: [.slider(adj("highlights")), .slider(adj("shadows"))]))
        if isFilm {
            tabs.append(EditorSubTab(id: "recovery", name: "Highlight Recovery",
                                     controls: [.slider(adj("highlightRecovery"))]))
        }
        if legacySky {
            tabs.append(EditorSubTab(id: "sky", name: "Sky",
                                     controls: [.slider(adj("skyExposure")), .slider(adj("skySaturation"))]))
        }
        return tabs
    }

    /// Color tool sub-tabs: Balance, Saturation (+ B&W), Vibrance, Mixer, and optional Tinting.
    static func colorSubTabs(hidden: Set<EditorExtra>, advanced: Bool = false, gradeZone: Int = 0) -> [EditorSubTab] {
        let adj: (String) -> Adjustment = { Adjustment.catalog[$0]! }
        var tabs = [
            EditorSubTab(id: "balance", name: "Balance", controls: [.slider(adj("warmth")), .slider(adj("tint"))]),
            EditorSubTab(id: "saturation", name: "Saturation", controls: [
                .slider(adj("saturation")),
                .toggle(id: "mono", name: "B&W", keyPath: \.mono),
            ]),
            EditorSubTab(id: "vibrance", name: "Vibrance", controls: [.slider(adj("vibrance"))]),
            EditorSubTab(id: "mixer", name: "Mixer", controls: [.colorMixer]),
        ]
        if advanced && !hidden.contains(.grading) {
            let pair: (String, String) = switch gradeZone {
            case 1: ("gradeMidHue", "gradeMidAmount")
            case 2: ("gradeHighlightHue", "gradeHighlightAmount")
            default: ("gradeShadowHue", "gradeShadowAmount")
            }
            tabs.append(EditorSubTab(id: "tinting", name: "Tinting",
                                     controls: [.gradeZone, .slider(adj(pair.0)), .slider(adj(pair.1))]))
        }
        return tabs
    }

    /// Whether a tool currently has extra controls hidden behind `+ More`.
    private func hasAdvancedControls(in t: EditorTool) -> Bool {
        switch t {
        case .color:
            return shows(.grading)
        case .film:
            return isFilm && (shows(.silver) || shows(.halation))
        case .texture:
            return shows(.dehaze)
        case .looks, .tone, .mask, .crop:
            return false
        }
    }

    private func subTabs(_ tool: EditorTool, advanced: Bool? = nil) -> [EditorSubTab] {
        let showAdv = advanced ?? showMoreInTool
        switch tool {
        case .looks, .mask, .crop:
            return []
        case .tone:
            return Self.toneSubTabs(isFilm: isFilm, hasRAW: session.hasRAW, hidden: hiddenSet, advanced: showAdv,
                                    legacySky: [session.savedRecipe, session.recipe].contains {
                                        $0.skyExposureValue != 0 || $0.skySaturationValue != 0
                                    })
        case .color:
            return Self.colorSubTabs(hidden: hiddenSet, advanced: showAdv, gradeZone: gradeZone)
        case .film:
            guard isFilm else { return [] }
            var tabs: [EditorSubTab] = []
            if shows(.printer) {
                tabs.append(EditorSubTab(id: "printer", name: "Printer Lights",
                                         controls: [.slider(adj("printerWarm")), .slider(adj("printerMagenta"))]))
            }
            if shows(.process) {
                tabs.append(EditorSubTab(id: "process", name: "Push / Pull",
                                         controls: [.slider(adj("push")), .slider(adj("flash"))]))
            }
            tabs.append(EditorSubTab(id: "crossover", name: "Crossover", controls: [.slider(adj("crossover"))]))
            tabs.append(EditorSubTab(id: "fade", name: "Fade", controls: [.slider(adj("fade"))]))
            if showAdv {
                if shows(.silver) {
                    tabs.append(EditorSubTab(id: "silver", name: "Silver",
                                             controls: [.slider(adj("silver")), .slider(adj("grainColor"))]))
                }
                if shows(.halation) {
                    tabs.append(EditorSubTab(id: "halationShape", name: "Halation",
                                             controls: [.slider(adj("halationSize")), .slider(adj("halationColor"))]))
                }
            }
            return tabs
        case .texture:
            let grainControls: [EditorControl] = [
                .grainHeader,
                .slider(adj("grain")),
                .slider(adj("grainSize")),
                .slider(adj("grainTexture")),
                .slider(adj("grainBlur")),
            ]
            var tabs = [EditorSubTab(id: "grain", name: "Grain", controls: grainControls)]
            if isFilm {
                tabs.append(EditorSubTab(id: "halation", name: "Halation", controls: [.slider(adj("halation"))]))
            }
            tabs.append(EditorSubTab(id: "focus", name: "Focus", controls: [
                .focusHeader,
                .slider(adj("focusBlur")),
                .slider(adj("focusDepth")),
                .slider(adj("focusRange")),
            ]))
            tabs.append(EditorSubTab(id: "glow", name: "Glow", controls: [
                .slider(adj("glow")),
                .slider(adj("glowWarmth")),
                .slider(adj("glowSaturation")),
            ]))
            tabs.append(EditorSubTab(id: "detail", name: "Detail", controls: [.slider(adj("structure")), .slider(adj("sharpen"))]))
            tabs.append(EditorSubTab(id: "vignette", name: "Vignette", controls: [.slider(adj("vignette"))]))
            if session.hasRAW {
                tabs.append(EditorSubTab(id: "noise", name: "Noise", controls: [.slider(adj("rawNR"))]))
            }
            if showAdv && shows(.dehaze) {
                tabs.append(EditorSubTab(id: "dehaze", name: "Dehaze", controls: [.slider(adj("dehaze"))]))
            }
            return tabs
        }
    }

    private var currentSubTab: EditorSubTab? {
        let tabs = subTabs(tool)
        return tabs.first { $0.id == subTab[tool] } ?? tabs.first
    }

    private var isCurveTab: Bool { tool == .tone && currentSubTab?.id == "toneCurve" }
    private var isMixerTab: Bool { tool == .color && currentSubTab?.id == "mixer" }
    private var isFocusTab: Bool { tool == .texture && currentSubTab?.id == "focus" }
    private var isMaskCurveTab: Bool {
        tool == .mask && !isRefiningMask && !showingMaskCreator && !session.recipe.maskList.isEmpty && maskGroup == .curve
    }
    private var needsHistogram: Bool { (showHistogram && tool != .crop) || isCurveTab || isMaskCurveTab }
    /// Dynamic panel height so 3–5 control tabs (Grain, Focus, Glow, Mixer, Curve, Mask) never clip.
    private var panelHeight: CGFloat {
        if isCurveTab { return 266 }
        if isMixerTab { return 274 }
        if tool == .mask {
            if session.recipe.maskList.isEmpty || showingMaskCreator { return 190 }
            if isRefiningMask || maskGroup == .light || maskGroup == .detail || maskGroup == .curve { return 308 }
            return 270
        }
        if tool == .looks {
            let hasLook = session.recipe.film != nil || session.recipe.lut != nil
            return hasLook && !localToneControls.isEmpty ? 238 : 190
        }
        guard tool != .crop else { return 190 }
        let count = currentSubTab?.controls.count ?? 0
        if count >= 5 { return 336 }
        if count == 4 { return 288 }
        if count == 3 { return 240 }
        return 190
    }

    // MARK: Body

    private var maskSyncKey: String {
        "\(tool.rawValue)|\(isRefiningMask)|\(selectedMaskID?.uuidString ?? "")|\(maskOverlayPinned)|\(maskOverlayFlash)|\(showOriginal)|\(session.recipe.maskList.count)"
    }

    private var focusSyncKey: String {
        "\(isFocusTab)|\(focusMapPinned)|\(focusMapFlash)|\(showOriginal)|\(session.isLoading)"
    }

    var body: some View {
        editorContent
            .interactiveDismissDisabled(session.hasChanges)
            .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Save") { Task { await saveAndClose() } }
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            // Own anchor: one presentation per view (iOS 26 suppresses chained alerts/dialogs).
            .background {
                Color.clear
                    .alert("Something went wrong", isPresented: Binding(
                        get: { session.errorMessage != nil },
                        set: { if !$0 { session.errorMessage = nil } })) {
                        Button("OK", role: .cancel) {}
                    } message: {
                        Text(session.errorMessage ?? "")
                    }
            }
            // Own anchor: one presentation per view.
            .background {
                Color.clear
                    .alert("This photo was moved to the Trash", isPresented: Binding(
                        get: { session.assetDeleted },
                        set: { if !$0 { session.assetDeleted = false } })) {
                        Button("Discard Changes", role: .cancel) { dismiss() }
                    } message: {
                        Text("Restore it from the Trash in the grid to keep editing.")
                    }
            }
            .background {
                Color.clear
                    .sheet(isPresented: $showMaskHelp) {
                        ControlHelpSheet(title: "Mask", tabID: "mask",
                                         controls: EditorHelp.maskControls, isFilm: isFilm)
                    }
            }
            .background {
                Color.clear
                    .sheet(isPresented: $showMaskEngineSheet) {
                        MaskEngineSheet(options: $maskEngineOptions) { clearAssets in
                            session.reloadMaskAssets(clearAssets: clearAssets)
                            if selectedMaskID != nil { flashMaskOverlay() }
                        }
                    }
            }
    }

    private var editorLayout: some View {
        VStack(spacing: 0) {
            header
            infoRow
            canvas
            toolPanel
                .frame(height: panelHeight)
                .animation(.snappy(duration: 0.22), value: panelHeight)
                .disabled(session.isLoading)
            toolTabs
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .task {
            session.wantsHistogram = needsHistogram
            await session.load(maxPixels: 2400)
        }
        .onChange(of: needsHistogram) { _, needed in session.wantsHistogram = needed }
        .onChange(of: hiddenExtras, initial: true) { _, stored in hiddenSet = EditorExtra.hidden(stored) }
        .onChange(of: hiddenExtras) { _, _ in PersistedSettingsStore.saveCurrent() }
        .onChange(of: lookSet) { _, _ in PersistedSettingsStore.saveCurrent() }
        .onChange(of: showHistogram) { _, _ in PersistedSettingsStore.saveCurrent() }
        .onAppear(perform: connectCropper)
        .onDisappear { session.releaseMLMemory() }
        // The grade's crop changed from outside the crop tool (undo, a reset, a paste).
        .onChange(of: session.recipe.cropState) { _, state in
            if tool == .crop { cropper.sync(state, baseAspect: session.orientedAspect) }
        }
        .onChange(of: session.recipe.look) { _, _ in
            rememberedGrain = 0
        }
        .onChange(of: session.isLoading) { _, loading in
            if !loading && tool == .crop { enterCrop() }
        }
        .onChange(of: reduceMotion) { _, reduce in cropper.reduceMotion = reduce }
        // Auto straighten: Vision looks for a horizon in the photo as turned and flipped.
        .task(id: horizonKey) {
            guard tool == .crop, !session.isLoading else { return }
            cropper.setHorizon(nil)
            let angle = await session.detectHorizon()
            if !Task.isCancelled { cropper.setHorizon(angle) }
        }
        .sensoryFeedback(.selection, trigger: selectionTick)
    }

    private var editorToolObservers: some View {
        editorLayout
            // Auto-collapse `+ More` whenever switching between panels, and sync mask mode/assets.
            .onChange(of: tool) { _, next in
                if showMoreInTool { showMoreInTool = false }
                if next == .mask {
                    session.ensureMaskAssets()
                    ensureValidMaskSelection()
                    if activeMask?.kind == .select || activeMask?.kind == .foreground { session.prewarmSAMIfNeeded() }
                    if selectedMaskID != nil { flashMaskOverlay() }
                } else {
                    isRefiningMask = false
                    showingMaskCreator = false
                    brushCursor = nil
                    liveMaskShape = nil
                    session.liveMaskStroke = nil
                    session.liveMaskRegion = nil
                }
                syncMaskOverlay()
            }
            .onChange(of: isRefiningMask) { _, refining in
                brushCursor = nil
                liveMaskShape = nil
                session.liveMaskStroke = nil
                session.liveMaskRegion = nil
                maskOverlayPinned = refining
                if refining && maskRefineTool != .brush { session.prewarmSAMIfNeeded() }
                syncMaskOverlay()
            }
            .onChange(of: maskSyncKey) { _, _ in
                ensureValidMaskSelection()
                syncMaskOverlay()
            }
            .onChange(of: isMixerTab) { _, active in
                if !active {
                    isMixerPicking = false
                    mixerIsolateActive = false
                    eyedropperCursor = nil
                    eyedropperSample = nil
                    session.mixerIsolate = nil
                } else {
                    // Pre-warm the tiny 256 px pre-mixer buffer so tapping Pick is instantaneous.
                    session.prepareMixerSampleBuffer()
                }
            }
            .onChange(of: isMixerPicking) { _, picking in
                if picking {
                    session.prepareMixerSampleBuffer()
                } else {
                    eyedropperCursor = nil
                    eyedropperSample = nil
                }
                syncMixerIsolate()
            }
            .onChange(of: mixerIsolateSyncKey) { _, _ in
                syncMixerIsolate()
            }
    }

    private var editorContent: some View {
        editorToolObservers
            .onChange(of: isFocusTab) { _, active in
                if active {
                    session.ensureMaskAssets()
                } else {
                    focusMapPinned = false
                    focusMapFlash = false
                    focusFlashTask?.cancel()
                    focusTapPushedUndo = false
                }
                syncFocusMap()
            }
            .onChange(of: focusSyncKey) { _, _ in
                syncFocusMap()
            }
            .onChange(of: MLModelManager.shared.revision) { _, _ in
                session.reloadMaskAssets(clearAssets: true)
            }
            .task(id: MLModelManager.shared.lastRuntimeNotice?.id) {
                guard MLModelManager.shared.lastRuntimeNotice != nil else { return }
                try? await Task.sleep(for: .seconds(6))
                if !Task.isCancelled { MLModelManager.shared.dismissNotice() }
            }
            .task(id: actionNotice?.id) {
                guard actionNotice != nil else { return }
                try? await Task.sleep(for: .milliseconds(1200))
                if !Task.isCancelled {
                    withAnimation(.easeOut(duration: 0.2)) { actionNotice = nil }
                }
            }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 4) {
            // Visible Cancel / Close button (prompts only when there are unsaved changes).
            Button {
                Haptics.selectionChanged()
                if tool == .crop { cropper.commitNow() }
                if session.hasChanges { confirmDiscard = true } else { dismiss() }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.12), in: Circle())
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(PressScaleStyle(scale: 0.94))
            .disabled(session.isSaving)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("editor.cancel")

            Button(action: undo) {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 16, weight: .semibold))
                    .frame(width: 38, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.90))
            .disabled(undoStack.isEmpty || session.isLoading || session.isSaving)
            .opacity((undoStack.isEmpty || session.isLoading || session.isSaving) ? 0.35 : 1)
            .accessibilityIdentifier("editor.undo")

            Spacer(minLength: 4)

            if !session.isCustomTarget {
                Button {
                    saveAsNewVersion()
                } label: {
                    Image(systemName: "plus.square.on.square")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.9))
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .disabled(session.isLoading || session.isSaving)
                .accessibilityLabel("Save as new version")
                .accessibilityIdentifier("editor.saveAsVersion")
            }

            Button {
                withAnimation(.snappy(duration: 0.2)) { showHistogram.toggle() }
                Haptics.selectionChanged()
            } label: {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(showHistogram ? Color.tan : Color.white.opacity(0.85))
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel(showHistogram ? "Hide histogram" : "Show histogram")
            .accessibilityIdentifier("editor.histogram.toggle")

            Image(systemName: showOriginal ? "square.split.2x1.fill" : "square.split.2x1")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(showOriginal ? Color.tan : Color.white)
                .scaleEffect(showOriginal ? 0.88 : 1)
                .animation(.spring(response: 0.2, dampingFraction: 0.65), value: showOriginal)
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0, maximumDistance: 60, pressing: { pressing in
                    if pressing && !showOriginal { Haptics.selectionChanged() }
                    showOriginal = pressing
                }, perform: {})
                .accessibilityLabel("Hold to compare")

            Menu {
                Button {
                    Haptics.selectionChanged()
                    EditClipboard.recipe = session.recipe
                    showActionNotice("Grade Copied")
                } label: { Label("Copy Grade", systemImage: "doc.on.doc") }
                Button {
                    guard let copied = EditClipboard.recipe else { return }
                    Haptics.selectionChanged()
                    // Yield one runloop tick so UIKit finishes the menu-item highlight & dismiss
                    // animation cleanly before CIRAWFilter reconfigures on the main thread.
                    DispatchQueue.main.async {
                        pushUndo()
                        withAnimation(.snappy) { session.paste(copied) }
                        showActionNotice("Grade Pasted")
                    }
                } label: { Label("Paste Grade", systemImage: "doc.on.clipboard") }
                .disabled(EditClipboard.recipe == nil)
                Button {
                    onSetDefault(session.recipe.asDefaultGrade)
                    Haptics.success()
                    showActionNotice("Saved as Default")
                } label: { Label("Set as Default Grade", systemImage: "star") }
                .disabled(session.recipe.look != nil && Look.named(session.recipe.look) == nil)
                Divider()
                Button(role: .destructive) {
                    Haptics.impact(.medium)
                    DispatchQueue.main.async {
                        pushUndo()
                        withAnimation(.snappy) { session.resetToGrade(defaultGrade) }
                        showActionNotice("Reset Image")
                    }
                } label: { Label("Reset This Image", systemImage: "arrow.counterclockwise") }
                Button(role: .destructive) {
                    Haptics.impact(.medium)
                    DispatchQueue.main.async {
                        pushUndo()
                        withAnimation(.snappy) { session.resetToGrade(nil) }
                        showActionNotice("Reset to Original")
                    }
                } label: { Label("Reset to Original", systemImage: "arrow.uturn.backward.circle") }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.12), in: Circle())
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(session.isLoading || session.isSaving)
            .accessibilityIdentifier("editor.more")

            // Pill-sized breathing room between ⋯ and ✓ so reaching for the menu never saves by accident.
            Spacer().frame(width: 24)

            Button {
                Task { await saveAndClose() }
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 36, height: 36)
                    .background(Color.tan, in: Circle())
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(PressScaleStyle(scale: 0.94))
            .disabled(session.isLoading || session.isSaving)
            .accessibilityIdentifier("editor.save")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .frame(height: 52)
    }

    private var infoRow: some View {
        HStack(spacing: 8) {
            Text(session.shot.kind == .proRAW ? "PRORAW" : session.shot.isRAW ? "RAW" : "HEIF")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
            if let badge = editBadge, !badge.isEmpty {
                Text(badge)
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.tan, in: RoundedRectangle(cornerRadius: 3))
                    .accessibilityIdentifier("editor.badge")
            }
            if let name = Look.displayName(session.recipe.look) {   // retired looks keep their name
                Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.tan)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(session.shot.captured, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                    .font(.system(size: 10, weight: .semibold))
                if !session.shot.exposureLine.isEmpty {
                    Text(session.shot.exposureLine).font(.system(size: 9)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    /// Saves the grade in the app's library (the RAW is untouched; reset any time).
    private func saveAndClose() async {
        if tool == .crop { cropper.commitNow() }
        guard session.hasChanges || saveUnchanged else { dismiss(); return }
        if await session.save() { finish("Saved") }
    }

    /// Branches the current editor grade into a persistent alternate version, leaving Main alone.
    private func saveAsNewVersion() {
        guard !session.isLoading, !session.isSaving else { return }
        if tool == .crop { cropper.commitNow() }
        guard let version = session.store.addVersion(for: session.shot.id, recipe: session.recipe) else {
            session.errorMessage = "Couldn't save the version. Is the phone's storage full?"
            return
        }
        finish("Saved version “\(version.name)”")
    }

    private func finish(_ message: String) {
        Haptics.success()
        onSaved(message)
        dismiss()
    }

    // MARK: Canvas

    private var displayImage: CIImage? {
        // Crop draws the photo before straighten and crop, and places it itself.
        if tool == .crop { return session.cropBasePreview() }
        return showOriginal ? session.untouchedPreview() : session.editedPreview()
    }

    /// The canvas's content key: the edit (and compare/loading/overlay) normally; in Crop only
    /// what its base image shows, so crop gestures and straighten never drop the bitmap.
    private var canvasKey: Int {
        if tool == .crop { return -(session.cropBaseRevision &* 8 + (session.isLoading ? 4 : 0)) - 1 }
        let rev = (session.recipeRevision &* 257 &+ session.overlayRevision) & 0x0FFF_FFFF
        return rev &* 8 + (showOriginal ? 1 : 0) + (session.isLoading ? 4 : 0)
    }

    private var activeMask: EditMask? {
        guard let id = selectedMaskID else { return session.recipe.maskList.first }
        return session.recipe.maskList.first { $0.id == id } ?? session.recipe.maskList.first
    }

    private var isMaskBrushing: Bool {
        guard tool == .mask, isRefiningMask, let active = activeMask, !session.isLoading, !showOriginal else { return false }
        if active.kind == .depth && !depthShowTools { return false }
        if active.kind == .foreground && session.maskAssets?.depthSource != nil && !depthShowTools { return false }
        return true
    }

    private var isCanvasMixerPicking: Bool {
        isMixerTab && isMixerPicking && !session.isLoading && !showOriginal
    }

    private var isFocusTapping: Bool {
        isFocusTab && !session.isLoading && !showOriginal
    }

    private var activeColorPoint: ColorMixerPoint? {
        let list = session.recipe.colorPointList
        guard !list.isEmpty else { return nil }
        if let id = selectedColorPointID, let found = list.first(where: { $0.id == id }) { return found }
        return list.first
    }

    private var mixerIsolateSyncKey: String {
        let pt = activeColorPoint
        let ptKey = pt.map { "\($0.id.uuidString):\($0.targetHue):\($0.targetSaturation):\($0.range)" } ?? "nil"
        let sKey = eyedropperSample.map { "\($0.hue):\($0.saturation)" } ?? "nil"
        return "\(isMixerTab)|\(mixerIsolateActive)|\(mixerMode.rawValue)|\(colorBand.rawValue)|\(ptKey)|\(sKey)|\(showOriginal)|\(session.isLoading)"
    }

    private var canvas: some View {
        GeometryReader { geo in
            let image = displayImage
            ZStack {
                MetalImageView(image: image,
                               contentKey: canvasKey,
                               sourceKey: session.detailSourceKey,
                               zoomable: tool != .crop && !session.isLoading,
                               oneFingerPan: !isMaskBrushing && !isCanvasMixerPicking && !isFocusTapping,
                               pixelSize: session.pixelSize,
                               onZoom: zoomChanged,
                               onZoomState: { z in canvasZoom = z },
                               onPinch: { pinching in
                                   isCanvasPinching = pinching
                                   if !pinching && pendingZoomOutCacheClear && !session.zoomedIn {
                                       pendingZoomOutCacheClear = false
                                       session.releaseDetailResources()
                                   }
                               },
                               onBrush: isMaskBrushing ? handleMaskBrush : (isCanvasMixerPicking ? handleMixerPick : (isFocusTapping ? handleFocusTap : nil)),
                               // Press and hold the photo: the untouched original (not in Crop, Mask Refine, Mixer Pick, or Focus Tap).
                               onHold: (tool == .crop || isMaskBrushing || isCanvasMixerPicking || isFocusTapping) ? nil : { held in
                                   if held { Haptics.selectionChanged() }
                                   showOriginal = held
                               },
                               placement: tool == .crop ? cropper.canvas : nil)

                if tool == .crop, !session.isLoading {
                    CropInteraction(controller: cropper)
                }

                if isFocusTab, !session.isLoading, !showOriginal {
                    let src = LensBlur.activeSourceLabel(recipe: session.recipe, assets: session.maskAssets)
                    FocusReticleOverlay(
                        focusPoint: session.recipe.focusPoint,
                        recipe: session.recipe,
                        baseAspect: session.baseAspect,
                        framedAspect: session.framedAspect,
                        zoom: canvasZoom,
                        sourceLabel: src.label,
                        isML: src.isML,
                        isLoadingAssets: session.isLoadingMaskAssets,
                        showHistogram: showHistogram,
                        pulseTick: focusReticleTick,
                        onTapEngine: {
                            Haptics.selectionChanged()
                            maskEngineOptions = MaskEngineOptions.load()
                            showMaskEngineSheet = true
                        }
                    )
                }

                if isMixerTab, !session.isLoading, !showOriginal {
                    ColorEyedropperOverlay(
                        isPicking: isMixerPicking,
                        cursor: eyedropperCursor,
                        sample: eyedropperSample,
                        isolateActive: mixerIsolateActive,
                        showHistogram: showHistogram,
                        onDismissIsolate: {
                            Haptics.selectionChanged()
                            withAnimation(.snappy(duration: 0.18)) { mixerIsolateActive = false }
                        }
                    )
                }

                if tool == .mask, !session.isLoading, !showOriginal {
                    MaskCanvasOverlay(
                        mask: activeMask,
                        recipe: session.recipe,
                        baseAspect: session.baseAspect,
                        framedAspect: session.framedAspect,
                        zoom: canvasZoom,
                        isRefining: isRefiningMask,
                        refineTool: maskRefineTool,
                        isLoadingAssets: session.isLoadingMaskAssets,
                        showOverlay: session.maskOverlayID != nil,
                        brushSize: brushSize,
                        brushSubtract: brushSubtract,
                        brushCursor: brushCursor,
                        liveShape: liveMaskShape,
                        onToggleOverlay: {
                            Haptics.selectionChanged()
                            if session.maskOverlayID != nil {
                                maskOverlayPinned = false
                                maskOverlayFlash = false
                                overlayFlashTask?.cancel()
                            } else {
                                maskOverlayPinned = true
                            }
                            syncMaskOverlay()
                        },
                        onBeginGeometryDrag: {
                            pushUndo()
                            overlayFlashTask?.cancel()
                            maskOverlayFlash = true
                            syncMaskOverlay()
                        },
                        onUpdateLinear: { linear in
                            updateActiveMask { $0.linear = linear }
                        },
                        onUpdateRadial: { radial in
                            updateActiveMask { $0.radial = radial }
                        },
                        onEndGeometryDrag: {
                            maskOverlayFlash = false
                            syncMaskOverlay()
                        }
                    )
                }

                if isMixerTab, !session.isLoading, !showOriginal {
                    ColorEyedropperOverlay(
                        isPicking: isMixerPicking,
                        cursor: eyedropperCursor,
                        sample: eyedropperSample,
                        isolateActive: mixerIsolateActive,
                        showHistogram: showHistogram,
                        onDismissIsolate: {
                            Haptics.selectionChanged()
                            withAnimation(.snappy(duration: 0.18)) { mixerIsolateActive = false }
                        }
                    )
                }

                if tool == .mask, !session.isLoading, !showOriginal {
                    let _ = session.recipeRevision
                    let _ = session.overlayRevision
                    let summary = MaskEngine.activeEngineSummary(
                        for: activeMask,
                        assets: session.maskAssets,
                        options: maskEngineOptions,
                        isPreparingSAM: session.isPreparingSAM
                    )
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                Haptics.selectionChanged()
                                maskEngineOptions = MaskEngineOptions.load()
                                showMaskEngineSheet = true
                            } label: {
                                HStack(spacing: 5) {
                                    if session.isPreparingSAM {
                                        ProgressView().controlSize(.mini).tint(.tan)
                                    } else {
                                        Image(systemName: "cpu")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(summary.isML ? Color.tan : .white.opacity(0.72))
                                    }
                                    Text(summary.label)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 9).padding(.vertical, 5)
                                .background(.black.opacity(0.68), in: Capsule())
                                .overlay(Capsule().stroke(summary.isML ? Color.tan.opacity(0.42) : Color.white.opacity(0.16), lineWidth: 0.75))
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("editor.mask.activeEngineChip")
                            .padding(.top, showHistogram ? 64 : 4)
                            .padding(.trailing, 12)
                        }
                        Spacer()
                    }
                    .transition(.opacity)
                }

                if let notice = MLModelManager.shared.lastRuntimeNotice, tool == .mask {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.tan)
                            Text(notice.message)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                            Button {
                                MLModelManager.shared.dismissNotice()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.7))
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, -10)
                            .padding(.trailing, -10)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(.black.opacity(0.84), in: Capsule())
                        .overlay(Capsule().stroke(Color.tan.opacity(0.4), lineWidth: 0.75))
                        .padding(.horizontal, 16)
                        .padding(.top, 52)
                        Spacer()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if showHistogram && tool != .crop && !session.isLoading {
                    VStack {
                        HStack {
                            Spacer()
                            HistogramView(histogram: session.histogram, width: 132, height: 56)
                                .padding(.top, 8)
                                .padding(.trailing, 12)
                        }
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                if let notice = actionNotice {
                    VStack {
                        Text(notice.message)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(.black.opacity(0.78), in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
                            .padding(.top, 12)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }

                if session.isLoading || session.isSaving {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                        .padding(24)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }
    }

    /// Zoomed in: render from the sharper source (loaded the first time).
    /// Zoomed back out: purge cached 12–48 MP Core Image intermediates so RAM stays low,
    /// deferring until the pinch ends so `clearCaches()` never locks `CIContext` mid-gesture.
    private func zoomChanged(_ scale: CGFloat) {
        let zoomed = scale > 1.01
        let wasZoomed = session.zoomedIn
        if wasZoomed != zoomed {
            session.zoomedIn = zoomed
            if wasZoomed && !zoomed {
                if isCanvasPinching {
                    pendingZoomOutCacheClear = true
                } else {
                    session.releaseDetailResources()
                }
            } else if zoomed {
                pendingZoomOutCacheClear = false
            }
        }
        if zoomed && !session.detailReady { Task { await session.loadDetail() } }
    }

    private func showActionNotice(_ message: String) {
        withAnimation(.snappy(duration: 0.18)) {
            actionNotice = (UUID(), message)
        }
    }

    // MARK: Panels

    @ViewBuilder
    private var toolPanel: some View {
        switch tool {
        case .looks:
            looksPanel
        case .tone, .color, .texture:
            gradePanel
        case .mask:
            maskPanel
        case .film:
            if isFilm {
                gradePanel
            } else {
                filmRequiresLookPanel
            }
        case .crop:
            cropPanel
        }
    }

    private var gradePanel: some View {
        let tabs = subTabs(tool)
        let current = currentSubTab
        let compact = (current?.controls.count ?? 0) >= 4
        return VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(tabs) { tab in
                        let selected = tab.id == current?.id
                        let edited = isSubTabEdited(tab)
                        Button {
                            withAnimation(.snappy(duration: 0.2)) { subTab[tool] = tab.id }
                            selectionTick += 1
                        } label: {
                            Text(tab.name)
                                .font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .foregroundStyle(selected ? Color.black : (edited ? Color.tan : Color.white.opacity(0.8)))
                                .background(selected ? Color.white : (edited ? Color.tan.opacity(0.14) : Color.white.opacity(0.1)), in: Capsule())
                                .overlay(
                                    Capsule().stroke(edited ? Color.tan.opacity(selected ? 1.0 : 0.78) : Color.clear,
                                                     lineWidth: selected ? 1.5 : 1.25)
                                )
                        }
                        .buttonStyle(PressScaleStyle(scale: 0.94))
                        // Double-tap a pill: everything in it back to its default (like a
                        // slider's double-tap). The tool tabs below don't do this.
                        .simultaneousGesture(TapGesture(count: 2).onEnded { resetSubTab(tab) })
                        .accessibilityIdentifier("editor.sub.\(tab.id)")
                        .accessibilityAction(named: "Reset \(tab.name)") { resetSubTab(tab) }
                    }
                    // Per-panel `+ More` / `- Less` toggle (only shown on tools with extra controls;
                    // auto-collapses whenever you switch panels).
                    if hasAdvancedControls(in: tool) {
                        let hiddenEdited = !showMoreInTool && hasHiddenAdvancedEdits(in: tool)
                        Button {
                            withAnimation(.snappy(duration: 0.22)) { showMoreInTool.toggle() }
                            selectionTick += 1
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: showMoreInTool ? "minus" : "plus")
                                    .font(.system(size: 10, weight: .bold))
                                Text(showMoreInTool ? "Less" : "More")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .foregroundStyle((showMoreInTool || hiddenEdited) ? Color.tan : Color.white.opacity(0.65))
                            .background(hiddenEdited ? Color.tan.opacity(0.14) : Color.white.opacity(0.06), in: Capsule())
                            .overlay(
                                Capsule().stroke(hiddenEdited ? Color.tan.opacity(0.78) : Color.white.opacity(0.16),
                                                 lineWidth: hiddenEdited ? 1.25 : 0.75)
                            )
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("editor.advancedToggle")
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 8)
            }
            // What this tab's controls do and how they work together.
            if let current {
                Button {
                    Haptics.selectionChanged()
                    showControlHelp = true
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .padding(.trailing, 8)
                .accessibilityIdentifier("editor.info")
                .accessibilityLabel("About these controls")
                // Its own anchor (one presentation per view).
                .sheet(isPresented: $showControlHelp) {
                    ControlHelpSheet(title: current.name, tabID: current.id,
                                     controls: current.controls.map(\.help), isFilm: isFilm)
                }
            }
            }
            if let current {
                let controlsStack = VStack(spacing: compact ? 6 : 10) {
                    ForEach(current.controls) { control in
                        controlView(control)
                    }
                }
                .padding(.horizontal, (current.id == "toneCurve" || current.id == "mixer") ? 16 : 20)
                if current.controls.count >= 5 {
                    ScrollView(.vertical, showsIndicators: false) {
                        controlsStack.padding(.bottom, 6)
                    }
                } else {
                    controlsStack
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 10)
    }

    @ViewBuilder
    private func controlView(_ control: EditorControl) -> some View {
        switch control {
        case .slider(let a):
            let rawOnly = a.id == "rawNR"
            let pixelLocked = session.recipe.pixelGrainValue
                && (a.id == "grainSize" || a.id == "grainTexture" || a.id == "grainBlur")
            let off = (rawOnly && !session.developsFromRAW) || pixelLocked
            GradeSlider(adjustment: a,
                        value: Binding(get: { session.recipe[keyPath: a.keyPath] },
                                       set: { v in
                                           // Fast-path: skip migration check on every drag tick once already on current engine.
                                           var r = (session.recipe.film != nil && session.recipe.film?.engine != FilmRecipe.currentEngine)
                                               ? FilmMigration.migrate(session.recipe, developsFromRAW: session.developsFromRAW).recipe
                                               : session.recipe
                                           r[keyPath: a.keyPath] = v
                                           if a.id == "focusDepth" { r.focusPoint = nil }
                                           session.recipe = r
                                       }),
                        defaultValue: defaultValue(a),
                        onBegin: pushUndo,
                        identifier: a.id == "appleTone" ? "editor.appleTone" : nil)
                .disabled(off)
                .opacity(off ? 0.35 : 1)
        case .toggle(let id, let name, let keyPath):
            Toggle(isOn: Binding(get: { session.recipe[keyPath: keyPath] },
                                 set: { v in pushUndo(); withAnimation(.snappy) { session.recipe[keyPath: keyPath] = v } })) {
                Text(name).font(.system(size: 13, weight: .semibold))
            }
            .tint(.tan)
            .accessibilityIdentifier("editor.toggle.\(id)")
        case .colorMixer:
            ColorMixerView(
                recipe: Binding(
                    get: { session.recipe },
                    set: { next in
                        let migrated = (next.film != nil && next.film?.engine != FilmRecipe.currentEngine)
                            ? FilmMigration.migrate(next, developsFromRAW: session.developsFromRAW).recipe
                            : next
                        session.recipe = migrated
                    }),
                mode: $mixerMode,
                selectedBand: $colorBand,
                selectedPointID: $selectedColorPointID,
                isPicking: $isMixerPicking,
                isolateActive: $mixerIsolateActive,
                onBegin: pushUndo,
                onTogglePick: {
                    Haptics.selectionChanged()
                    withAnimation(.snappy(duration: 0.18)) { isMixerPicking.toggle() }
                }
            )
        case .gradeZone:
            Picker("Zone", selection: Binding(get: { gradeZone }, set: { gradeZone = $0; Haptics.selectionChanged() })) {
                Text("Shadows").tag(0)
                Text("Midtones").tag(1)
                Text("Highlights").tag(2)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("editor.gradeZone")
        case .toneCurve:
            ToneCurveView(
                recipe: Binding(
                    get: { session.recipe },
                    set: { next in
                        let migrated = (next.film != nil && next.film?.engine != FilmRecipe.currentEngine)
                            ? FilmMigration.migrate(next, developsFromRAW: session.developsFromRAW).recipe
                            : next
                        session.recipe = migrated
                    }),
                histogram: session.histogram,
                onBegin: pushUndo)
        case .focusHeader:
            focusHeaderView
        case .grainHeader:
            grainHeaderView
        }
    }

    /// Compact single-row header for `Texture → Grain`: Snapseed vs Chromagraph engine toggle
    /// on the left, always-visible Pixel Size Grain button on the right (never hidden in `+ More`).
    private var grainHeaderView: some View {
        let style = session.recipe.effectiveGrainStyle
        let pixelOn = session.recipe.pixelGrainValue
        return HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(GrainStyle.allCases, id: \.self) { option in
                    let active = style == option
                    Button {
                        guard style != option else { return }
                        Haptics.selectionChanged()
                        pushUndo()
                        var r = session.recipe
                        r.effectiveGrainStyle = option
                        session.recipe = r
                    } label: {
                        Text(option.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(active ? .black : .white.opacity(0.8))
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(active ? Color.tan : Color.clear, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("editor.grainStyle.\(option.rawValue)")
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .padding(2)
            .background(Color.white.opacity(0.1), in: Capsule())
            .frame(minHeight: 36)

            Spacer(minLength: 4)

            Button {
                Haptics.selectionChanged()
                pushUndo()
                withAnimation(.snappy(duration: 0.18)) {
                    var r = session.recipe
                    r.pixelGrainValue.toggle()
                    session.recipe = r
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: pixelOn ? "square.grid.3x3.fill" : "square.grid.3x3")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Pixel Size")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(pixelOn ? .black : .white.opacity(0.85))
                .padding(.horizontal, 11)
                .frame(height: 34)
                .background(pixelOn ? Color.tan : Color.white.opacity(0.12), in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(PressScaleStyle(scale: 0.95))
            .accessibilityIdentifier("editor.toggle.pixelGrain")
            .accessibilityLabel("Pixel Size Grain")
            .accessibilityAddTraits(pixelOn ? .isSelected : [])
        }
        .frame(height: 36)
    }

    private var focusHeaderView: some View {
        let isAutoSubject = session.recipe.focusPoint == nil && session.recipe.focusDepth == nil
        let blurActive = session.recipe.focusBlurValue > 0
        return HStack(spacing: 8) {
            Button {
                Haptics.selectionChanged()
                pushUndo()
                var r = session.recipe
                r.focusPoint = nil
                r.focusDepth = nil
                if r.focusBlurValue <= 0 { r.focusBlurValue = 45 }
                session.recipe = r
                flashFocusMap(duration: 0.7)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Subject")
                        .font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 11).padding(.vertical, 6)
                .foregroundStyle((isAutoSubject && blurActive) ? Color.black : Color.white.opacity(0.9))
                .background((isAutoSubject && blurActive) ? Color.tan : Color.white.opacity(0.12), in: Capsule())
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.94))
            .accessibilityIdentifier("editor.focus.subject")

            Button {
                Haptics.selectionChanged()
                focusMapPinned.toggle()
                if !focusMapPinned {
                    focusMapFlash = false
                    focusFlashTask?.cancel()
                }
                syncFocusMap()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: focusMapPinned ? "eye.fill" : "eye")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Map")
                        .font(.system(size: 12, weight: .semibold))
                }
                .padding(.horizontal, 11).padding(.vertical, 6)
                .foregroundStyle(focusMapPinned ? Color.black : Color.white.opacity(0.85))
                .background(focusMapPinned ? Color.tan : Color.white.opacity(0.12), in: Capsule())
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.94))
            .accessibilityIdentifier("editor.focus.map")

            Spacer(minLength: 4)

            Text(session.recipe.focusPoint != nil ? "Drag photo to rack focus" : "Tap photo to focus")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(1)
        }
        .frame(height: 34)
    }

    private func syncFocusMap() {
        let shouldShow = isFocusTab && !showOriginal && !session.isLoading && (focusMapPinned || focusMapFlash)
        if session.showFocusMap != shouldShow { session.showFocusMap = shouldShow }
    }

    private func flashFocusMap(duration: TimeInterval = 0.7) {
        focusFlashTask?.cancel()
        focusMapFlash = true
        syncFocusMap()
        focusFlashTask = Task {
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard !Task.isCancelled else { return }
            focusMapFlash = false
            syncFocusMap()
        }
    }

    private func handleFocusTap(_ phase: MaskBrushPhase, _ point: CGPoint, _ viewSize: CGSize) {
        func basePoint(_ pt: CGPoint) -> MaskPoint? {
            guard let framed = MaskCoordinates.viewToFramed(pt, viewSize: viewSize,
                                                            framedAspect: session.framedAspect,
                                                            zoom: canvasZoom) else { return nil }
            return MaskCoordinates.framedToBase(framed, recipe: session.recipe, baseAspect: session.baseAspect)
        }
        switch phase {
        case .began:
            guard let bp = basePoint(point) else { return }
            if !focusTapPushedUndo {
                pushUndo()
                focusTapPushedUndo = true
            }
            var r = session.recipe
            r.focusPoint = bp
            if let assets = session.maskAssets, let d = LensBlur.sampleDepth(at: bp, in: assets) {
                r.focusDepth = d.rounded()
            } else {
                r.focusDepth = nil
            }
            if r.focusBlurValue <= 0 { r.focusBlurValue = 45 }
            session.recipe = r
            focusReticleTick += 1
            Haptics.impact(.light)
            focusFlashTask?.cancel()
            focusMapFlash = true
            syncFocusMap()
        case .changed:
            guard let bp = basePoint(point) else { return }
            var r = session.recipe
            r.focusPoint = bp
            if let assets = session.maskAssets, let d = LensBlur.sampleDepth(at: bp, in: assets) {
                r.focusDepth = d.rounded()
            }
            session.recipe = r
        case .ended, .cancelled:
            focusTapPushedUndo = false
            flashFocusMap(duration: 0.55)
        }
    }

    /// Original plus the chosen set's looks (or every look), and the photo's own look when
    /// it's from another set, so the one in use always shows.
    private var shownLooks: [Look] {
        guard let set = LookSet.named(lookSet) else { return Look.all }
        var looks = [Look.all[0]] + set.looks
        if let id = session.recipe.look, let look = Look.named(id), !looks.contains(where: { $0.id == id }) {
            looks.insert(look, at: 1)
        }
        return looks
    }

    private var lookSetMenu: some View {
        let current = LookSet.named(lookSet)
        return Menu {
            Picker("Look set", selection: Binding(get: { LookSet.named(lookSet)?.rawValue ?? "all" },   // unknown id = all
                                                  set: { Haptics.selectionChanged(); lookSet = $0 })) {
                Text("All looks").tag("all")
                ForEach(LookSet.allCases) { set in
                    Text("\(set.name) (\(set.looks.count))").tag(set.rawValue)
                }
            }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(current == nil ? Color.white : Color.tan)
                    .frame(width: 68, height: 68)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(current?.name ?? "All looks")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(current == nil ? Color.white.opacity(0.8) : Color.tan)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("editor.lookSet")
        .accessibilityLabel("Look set: \(current?.name ?? "All looks")")
    }

    /// Apple Tone under the looks strip, on a RAW (the owner: "put this apple tone slider in
    /// the main looks page"): how much of Apple's local tone mapping the photo gets. Under a
    /// film look it's the gain map's strength (`appleToneSlider`; a classic Apple Tone edit
    /// shows 100, labelled Classic, until the slider moves); on Original it's Apple's own
    /// local tone mapping in the develop (`rawLocalTone`). It stays as the look changes.
    /// Hidden with Preferences → Editor Controls → Apple Tone. (Local Tone, our own dodge
    /// and burn, left the editor; older grades with it still render so.)
    private var localToneControls: [EditorControl] {
        var controls: [EditorControl] = []
        if shows(.localTone), session.hasRAW {
            // A switch, then its Amount while it's on (the owner: "Apple tone on off and then a
            // slider for it"). On under a film look prints Apple's own rendering (the classic
            // path that worked on the phone); the gain-map strength is no longer offered.
            controls.append(.toggle(id: "appleToneOn", name: "Apple Tone", keyPath: \.appleToneOn))
            if session.recipe.appleToneOn && !session.recipe.lutSnapseedRawBase {
                controls.append(.slider(Adjustment.appleToneAmount))
            }
        }
        if session.recipe.lut != nil {
            controls.append(.toggle(id: "snapseedRawBase", name: "Snapseed RAW", keyPath: \.lutSnapseedRawBase))
        }
        return controls
    }

    private var looksPanel: some View {
        let hasLook = session.recipe.film != nil || session.recipe.lut != nil
        let controls = localToneControls
        return VStack(alignment: .leading, spacing: 8) {
            looksStrip
            if hasLook {
                HStack(alignment: .bottom, spacing: 14) {
                    controlView(.slider(Adjustment.lookStrength))
                        .frame(maxWidth: 230)
                    Spacer(minLength: 0)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Grain")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Toggle("Grain", isOn: Binding(
                            get: { session.recipe.grain > 0 },
                            set: { on in
                                pushUndo()
                                withAnimation(.snappy) {
                                if on {
                                    session.recipe.enableDefaultGrain(remembered: rememberedGrain)
                                } else {
                                    if session.recipe.grain > 0 { rememberedGrain = session.recipe.grain }
                                    session.recipe.grain = 0
                                }
                                }
                            }))
                            .labelsHidden()
                            .tint(.tan)
                            .frame(height: 28)
                    }
                    .fixedSize()
                    .accessibilityIdentifier("editor.toggle.grainOn")
                }
                .padding(.horizontal, 20)
            }
            if !controls.isEmpty {
                HStack(alignment: .bottom, spacing: 10) {
                    ForEach(controls) { control in
                        switch control {
                        case .toggle(let id, let name, let keyPath):
                            // Compact, labelled like a slider, so everything fits cleanly on one row.
                            VStack(alignment: .leading, spacing: 4) {
                                Text(name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Toggle(name, isOn: Binding(get: { session.recipe[keyPath: keyPath] },
                                                           set: { v in
                                                               pushUndo()
                                                               withAnimation(.snappy) {
                                                                   if id == "appleToneOn" { session.setAppleTone(v) } else { session.recipe[keyPath: keyPath] = v }
                                                               }
                                                           }))
                                    .labelsHidden()
                                    .tint(.tan)
                                    .frame(height: 28)
                            }
                            .fixedSize()
                            .accessibilityIdentifier("editor.toggle.\(id)")
                        default:
                            controlView(control)
                        }
                    }
                    Spacer(minLength: 0)
                    Button {
                        Haptics.selectionChanged()
                        showControlHelp = true
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle())
                    .accessibilityIdentifier("editor.looks.info")
                    .accessibilityLabel("About Looks Controls")
                    // Its own anchor (one presentation per view).
                    .sheet(isPresented: $showControlHelp) {
                        var helpItems = controls.map(\.help)
                        if hasLook {
                            helpItems.insert((id: "grainOn", name: "Grain"), at: 0)
                            helpItems.insert((id: "lookStrength", name: "Strength"), at: 0)
                        }
                        return ControlHelpSheet(title: "Looks Controls", tabID: "local",
                                                controls: helpItems, isFilm: isFilm)
                    }
                }
                .padding(.leading, 20)
                .padding(.trailing, 10)
            }
            Spacer(minLength: 0)
        }
    }

    private var looksStrip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    lookSetMenu
                    ForEach(shownLooks) { look in
                        let selected = (session.recipe.look ?? "none") == look.id
                        Button {
                            Haptics.selectionChanged()
                            pushUndo()
                            rememberedGrain = 0
                            withAnimation(.snappy) { session.apply(look: look) }
                        } label: {
                            VStack(spacing: 6) {
                                Group {
                                    if let thumb = session.lookThumbnails[look.id] {
                                        Image(uiImage: thumb).resizable().scaledToFill()
                                    } else {
                                        Color.white.opacity(0.08)
                                    }
                                }
                                .frame(width: 68, height: 68)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(selected ? Color.tan : Color.clear, lineWidth: 2))
                                Text(look.name)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(selected ? Color.tan : Color.white.opacity(0.8))
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(PressScaleStyle(scale: 0.94))
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 4)
                .padding(.top, 10)
            }
            // Pinned at right (just like Camera's LOOK strip) so About is never buried past 25+ cards.
            Button {
                Haptics.selectionChanged()
                showFilterGuide = true
            } label: {
                VStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 46, height: 68)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text("About").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.94))
            .padding(.trailing, 12)
            .padding(.top, 10)
            .accessibilityLabel("About looks")
        }
        .sheet(isPresented: $showFilterGuide) {
            FilterGuide(thumbnails: session.lookThumbnails, selectedID: session.recipe.look, looks: shownLooks) { id in
                pushUndo()
                rememberedGrain = 0
                let look = Look.all.first { $0.id == (id ?? "none") } ?? Look.all[0]
                withAnimation(.snappy) { session.apply(look: look) }
            }
            .presentationDetents([.medium, .large])
        }
    }

    // MARK: Color Mixer Eyedropper & Isolate

    private func syncMixerIsolate() {
        guard isMixerTab, mixerIsolateActive, !showOriginal, !session.isLoading else {
            if session.mixerIsolate != nil { session.mixerIsolate = nil }
            return
        }
        let target: ColorMixer.IsolateTarget?
        if mixerMode == .wheel, isMixerPicking, let s = eyedropperSample, !s.isNearNeutral {
            target = .point(ColorMixerPoint(targetHue: s.hue,
                                            targetSaturation: max(0.08, s.saturation),
                                            targetLuminance: s.luminance,
                                            range: activeColorPoint?.range ?? 50))
        } else if mixerMode == .bands {
            target = .band(colorBand)
        } else if let pt = activeColorPoint {
            target = .point(pt)
        } else {
            target = nil
        }
        if session.mixerIsolate != target { session.mixerIsolate = target }
    }

    private func handleMixerPick(_ phase: MaskBrushPhase, _ point: CGPoint, _ viewSize: CGSize) {
        func sampleAt(_ pt: CGPoint) -> ColorMixer.Sample? {
            guard let framed = MaskCoordinates.viewToFramed(pt, viewSize: viewSize,
                                                            framedAspect: session.framedAspect,
                                                            zoom: canvasZoom) else { return nil }
            return session.samplePreMixerColor(at: framed)
        }

        switch phase {
        case .began, .changed:
            eyedropperCursor = point
            guard let sample = sampleAt(point) else { return }
            eyedropperSample = sample
            if mixerMode == .bands, !sample.isNearNeutral, colorBand != sample.nearestBand {
                withAnimation(.snappy(duration: 0.15)) { colorBand = sample.nearestBand }
                Haptics.selectionChanged()
            }
        case .ended:
            let finalSample = sampleAt(point) ?? eyedropperSample
            eyedropperCursor = nil
            eyedropperSample = nil
            withAnimation(.snappy(duration: 0.18)) { isMixerPicking = false }
            guard let sample = finalSample else { return }
            if sample.isNearNeutral {
                Haptics.impact(.light)
                showActionNotice("Near neutral — pick a coloured area")
                return
            }
            switch mixerMode {
            case .bands:
                withAnimation(.snappy(duration: 0.18)) { colorBand = sample.nearestBand }
                Haptics.impact(.light)
                showActionNotice("\(sample.nearestBand.name) · \(Int(sample.hue.rounded()))°")
            case .wheel:
                pushUndo()
                var r = (session.recipe.film != nil && session.recipe.film?.engine != FilmRecipe.currentEngine)
                    ? FilmMigration.migrate(session.recipe, developsFromRAW: session.developsFromRAW).recipe
                    : session.recipe
                var list = r.colorPointList
                let clampedSat = max(0.08, min(1.0, sample.saturation))
                // Update an untouched active point in place; add a new point once the active one has edits.
                if let active = activeColorPoint,
                   let idx = list.firstIndex(where: { $0.id == active.id }),
                   (!active.isActive || list.count >= ColorMixerView.maxPoints) {
                    list[idx].targetHue = sample.hue
                    list[idx].targetSaturation = clampedSat
                    list[idx].targetLuminance = sample.luminance
                    r.colorPointList = list
                    selectedColorPointID = list[idx].id
                } else {
                    let pt = ColorMixerPoint(targetHue: sample.hue,
                                             targetSaturation: clampedSat,
                                             targetLuminance: sample.luminance)
                    list.append(pt)
                    r.colorPointList = list
                    selectedColorPointID = pt.id
                }
                session.recipe = r
                Haptics.impact(.light)
                showActionNotice("\(sample.nearestBand.name) · \(Int(sample.hue.rounded()))°")
            }
        case .cancelled:
            // Keep eyedropper armed if cancelled by a two-finger pinch-to-zoom.
            eyedropperCursor = nil
            eyedropperSample = nil
        }
    }

    private var cropPanel: some View {
        CropPanel(controller: cropper)
    }

    private var maskPanel: some View {
        MaskPanel(
            masks: Binding(
                get: { session.recipe.maskList },
                set: { next in
                    var r = (session.recipe.film != nil && session.recipe.film?.engine != FilmRecipe.currentEngine)
                        ? FilmMigration.migrate(session.recipe, developsFromRAW: session.developsFromRAW).recipe
                        : session.recipe
                    r.maskList = next
                    session.recipe = r
                }
            ),
            selectedMaskID: $selectedMaskID,
            showingCreator: $showingMaskCreator,
            isRefining: $isRefiningMask,
            refineTool: $maskRefineTool,
            adjustmentGroup: $maskGroup,
            brushSubtract: $brushSubtract,
            brushSize: $brushSize,
            brushEdgeAware: $brushEdgeAware,
            smartTolerance: $smartTolerance,
            smartMatchSimilar: $smartMatchSimilar,
            shapeExpand: $shapeExpand,
            shapeSmartSnap: $shapeSmartSnap,
            depthShowTools: $depthShowTools,
            histogram: session.histogram,
            isFilm: isFilm,
            depthSource: session.maskAssets?.depthSource,
            engineOptions: maskEngineOptions,
            onBeginEdit: pushUndo,
            onCreateMask: createMask,
            onSelectMask: { id in
                selectedMaskID = id
                if let m = session.recipe.maskList.first(where: { $0.id == id }) {
                    if let last = m.regionList.last {
                        smartTolerance = last.tolerance
                        smartMatchSimilar = last.matchSimilar
                    }
                    if let lastShape = m.shapeList.last {
                        shapeExpand = lastShape.expand
                        shapeSmartSnap = lastShape.smartSnap
                    }
                }
                flashMaskOverlay()
            },
            onToggleOverlay: {
                maskOverlayPinned.toggle()
                syncMaskOverlay()
            },
            onSliderTouch: {
                if maskOverlayFlash || maskOverlayPinned {
                    overlayFlashTask?.cancel()
                    maskOverlayFlash = false
                    maskOverlayPinned = false
                    syncMaskOverlay()
                }
            },
            onShowHelp: { showMaskHelp = true },
            onShowEngineSheet: {
                maskEngineOptions = MaskEngineOptions.load()
                showMaskEngineSheet = true
            }
        )
    }

    // MARK: Mask helpers

    private func createMask(_ kind: MaskKind) {
        pushUndo()
        session.ensureMaskAssets()
        let centerBase = MaskCoordinates.framedToBase(MaskPoint(x: 0.5, y: 0.5),
                                                      recipe: session.recipe, baseAspect: session.baseAspect)
        let linStart = MaskCoordinates.framedToBase(MaskPoint(x: 0.5, y: 0.14),
                                                    recipe: session.recipe, baseAspect: session.baseAspect)
        let linEnd = MaskCoordinates.framedToBase(MaskPoint(x: 0.5, y: 0.56),
                                                  recipe: session.recipe, baseAspect: session.baseAspect)
        var r = session.recipe
        let mask = EditMask.make(kind, existing: r.maskList,
                                 defaultCenter: centerBase,
                                 defaultLinear: LinearMask(start: linStart, end: linEnd))
        r.maskList.append(mask)
        session.recipe = r
        selectedMaskID = mask.id
        withAnimation(.snappy(duration: 0.2)) {
            showingMaskCreator = false
            if kind == .select {
                maskRefineTool = .smart
                brushSubtract = false
                isRefiningMask = true
            } else if kind == .brush {
                maskRefineTool = .brush
                brushSubtract = false
                isRefiningMask = true
            } else if kind == .depth {
                depthShowTools = false
                isRefiningMask = true
            } else {
                isRefiningMask = false
            }
        }
        if kind == .select || kind == .foreground {
            session.prewarmSAMIfNeeded()
        }
        if kind != .brush && kind != .select && kind != .depth { flashMaskOverlay() }
        syncMaskOverlay()
    }

    private func updateActiveMask(_ mutate: (inout EditMask) -> Void) {
        guard let id = activeMask?.id,
              let idx = session.recipe.maskList.firstIndex(where: { $0.id == id }) else { return }
        var r = session.recipe
        mutate(&r.maskList[idx])
        session.recipe = r
    }

    private func ensureValidMaskSelection() {
        let list = session.recipe.maskList
        if list.isEmpty {
            selectedMaskID = nil
            isRefiningMask = false
        } else if selectedMaskID == nil || !list.contains(where: { $0.id == selectedMaskID }) {
            selectedMaskID = list.first?.id
        }
    }

    private func flashMaskOverlay(duration: TimeInterval = 0.85) {
        overlayFlashTask?.cancel()
        maskOverlayFlash = true
        syncMaskOverlay()
        overlayFlashTask = Task {
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard !Task.isCancelled else { return }
            maskOverlayFlash = false
            syncMaskOverlay()
        }
    }

    private func syncMaskOverlay() {
        guard tool == .mask, !showOriginal, !session.isLoading, let id = activeMask?.id else {
            if session.maskOverlayID != nil { session.maskOverlayID = nil }
            return
        }
        let show = maskOverlayPinned || maskOverlayFlash
        let target: UUID? = show ? id : nil
        if session.maskOverlayID != target { session.maskOverlayID = target }
    }

    private func handleMaskBrush(_ phase: MaskBrushPhase, _ point: CGPoint, _ viewSize: CGSize) {
        guard let maskID = activeMask?.id else { return }
        func basePoint(_ pt: CGPoint) -> MaskPoint? {
            guard let framed = MaskCoordinates.viewToFramed(pt, viewSize: viewSize,
                                                            framedAspect: session.framedAspect,
                                                            zoom: canvasZoom) else { return nil }
            return MaskCoordinates.framedToBase(framed, recipe: session.recipe, baseAspect: session.baseAspect)
        }
        if maskRefineTool == .box || maskRefineTool == .lasso {
            let form: MaskShapeSnap.Form = maskRefineTool == .box ? .box : .lasso
            switch phase {
            case .began:
                guard let bp = basePoint(point) else { return }
                liveMaskShape = MaskShapeSnap(form: form,
                                              points: form == .box ? [bp, bp] : [bp],
                                              subtract: brushSubtract,
                                              expand: shapeExpand,
                                              smartSnap: shapeSmartSnap)
            case .changed:
                guard let bp = basePoint(point) else { return }
                if var shape = liveMaskShape {
                    if form == .box {
                        if shape.points.count >= 2 { shape.points[1] = bp } else { shape.points.append(bp) }
                        liveMaskShape = shape
                    } else {
                        if let last = shape.points.last {
                            let dx = bp.x - last.x, dy = bp.y - last.y
                            guard dx * dx + dy * dy >= 0.00003 else { return }
                        }
                        shape.points.append(bp)
                        liveMaskShape = shape
                    }
                }
            case .ended:
                guard var finished = liveMaskShape else { return }
                liveMaskShape = nil
                if form == .box {
                    guard finished.points.count >= 2,
                          abs(finished.points[1].x - finished.points[0].x) > 0.015,
                          abs(finished.points[1].y - finished.points[0].y) > 0.015 else { return }
                } else {
                    finished.points = MaskStroke.simplified(finished.points, minStep: 0.006)
                    guard finished.points.count >= 3 else { return }
                }
                guard let idx = session.recipe.maskList.firstIndex(where: { $0.id == maskID }) else { return }
                pushUndo()
                var r = session.recipe
                r.maskList[idx].shapeList.append(finished)
                session.recipe = r
                Haptics.selectionChanged()
            case .cancelled:
                liveMaskShape = nil
            }
            return
        }

        if maskRefineTool == .smart {
            switch phase {
            case .began:
                brushCursor = point
                guard let bp = basePoint(point) else { return }
                session.liveMaskRegion = MaskRegionTap(points: [bp], subtract: brushSubtract,
                                                       tolerance: smartTolerance,
                                                       matchSimilar: smartMatchSimilar)
            case .changed:
                brushCursor = point
                guard let bp = basePoint(point) else { return }
                if var region = session.liveMaskRegion {
                    if let last = region.points.last {
                        let dx = bp.x - last.x, dy = bp.y - last.y
                        guard dx * dx + dy * dy >= 0.0001 else { return }
                    }
                    region.points.append(bp)
                    session.liveMaskRegion = region
                } else {
                    session.liveMaskRegion = MaskRegionTap(points: [bp], subtract: brushSubtract,
                                                           tolerance: smartTolerance,
                                                           matchSimilar: smartMatchSimilar)
                }
            case .ended:
                brushCursor = nil
                guard var finished = session.liveMaskRegion, !finished.points.isEmpty else {
                    session.liveMaskRegion = nil
                    return
                }
                finished.points = MaskStroke.simplified(finished.points, minStep: 0.008)
                session.liveMaskRegion = nil
                guard let idx = session.recipe.maskList.firstIndex(where: { $0.id == maskID }) else { return }
                pushUndo()
                var r = session.recipe
                r.maskList[idx].regionList.append(finished)
                session.recipe = r
                Haptics.selectionChanged()
            case .cancelled:
                brushCursor = nil
                session.liveMaskRegion = nil
            }
            return
        }

        switch phase {
        case .began:
            brushCursor = point
            guard let bp = basePoint(point) else { return }
            session.liveMaskStroke = MaskStroke(subtract: brushSubtract, size: brushSize,
                                                feather: 0.55, edgeAware: brushEdgeAware,
                                                points: [bp])
        case .changed:
            brushCursor = point
            guard let bp = basePoint(point) else { return }
            if var stroke = session.liveMaskStroke {
                if let last = stroke.points.last {
                    let dx = bp.x - last.x, dy = bp.y - last.y
                    guard dx * dx + dy * dy >= 0.000009 else { return }
                }
                stroke.points.append(bp)
                session.liveMaskStroke = stroke
            } else {
                session.liveMaskStroke = MaskStroke(subtract: brushSubtract, size: brushSize,
                                                    feather: 0.55, edgeAware: brushEdgeAware,
                                                    points: [bp])
            }
        case .ended:
            brushCursor = nil
            guard var finished = session.liveMaskStroke, !finished.points.isEmpty else {
                session.liveMaskStroke = nil
                return
            }
            finished.points = MaskStroke.simplified(finished.points)
            session.liveMaskStroke = nil
            guard let idx = session.recipe.maskList.firstIndex(where: { $0.id == maskID }) else { return }
            pushUndo()
            var r = session.recipe
            r.maskList[idx].strokeList.append(finished)
            session.recipe = r
        case .cancelled:
            brushCursor = nil
            session.liveMaskStroke = nil
        }
    }

    private var filmRequiresLookPanel: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 0)
            Text("Pick a film look to edit Printer Lights, Push / Pull, Crossover, Silver and Halation.")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Button {
                select(.looks)
            } label: {
                Text("Choose a Look")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Color.tan, in: Capsule())
            }
            .buttonStyle(PressScaleStyle(scale: 0.96))
            Spacer(minLength: 0)
        }
    }

    private var toolTabs: some View {
        HStack(spacing: 0) {
            ForEach(tools) { t in
                let edited = isToolEdited(t)
                let unavailable = t == .film && !isFilm
                Button {
                    select(t)
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: t.symbol).font(.system(size: 18, weight: .medium))
                        Text(t.label).font(.system(size: 10, weight: .semibold))
                        Circle()
                            .fill(edited ? Color.tan : Color.clear)
                            .frame(width: 4, height: 4)
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(tool == t ? Color.white : Color.white.opacity(unavailable ? 0.24 : 0.42))
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.93))
                .accessibilityIdentifier("editor.tool.\(t.rawValue)")
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 4)
        .background(Color.black)
    }

    // MARK: Crop

    /// Leaving Crop plays its animation first (the box's piece of photo fills the canvas).
    private func select(_ t: EditorTool) {
        guard t != tool else { return }
        Haptics.selectionChanged()
        if tool == .crop {
            cropper.leave { withAnimation(.snappy(duration: 0.25)) { tool = t } }
        } else {
            withAnimation(.snappy(duration: 0.25)) { tool = t }
            if t == .crop { enterCrop() }
        }
    }

    /// What the horizon search depends on: the photo's turn and flip, in Crop only.
    private var horizonKey: String {
        guard tool == .crop, !session.isLoading else { return "off" }
        let r = session.recipe
        return "\(r.cropState.turns)-\(r.flipped)"
    }

    private func enterCrop() {
        guard !session.isLoading else { return }   // again once it has loaded
        cropper.reduceMotion = reduceMotion
        cropper.enter(session.recipe.cropState, baseAspect: session.orientedAspect)
    }

    private func connectCropper() {
        cropper.reduceMotion = reduceMotion
        cropper.onBeginChange = { pushUndo() }
        cropper.onCommit = { state in
            var r = session.recipe
            r.cropState = state
            if r != session.recipe { session.recipe = r }
        }
    }

    // MARK: Helpers

    private func pushUndo() {
        undoStack.append(session.recipe)
        if undoStack.count > 50 { undoStack.removeFirst() }
    }

    private func undo() {
        guard let last = undoStack.popLast() else { return }
        Haptics.selectionChanged()
        withAnimation(.snappy) { session.recipe = last }
        if let id = selectedMaskID, let mask = last.maskList.first(where: { $0.id == id }) {
            if let lastRegion = mask.regionList.last {
                smartTolerance = lastRegion.tolerance
                smartMatchSimilar = lastRegion.matchSimilar
            }
            if let lastShape = mask.shapeList.last {
                shapeExpand = lastShape.expand
                shapeSmartSnap = lastShape.smartSnap
            }
        }
    }

    // MARK: Edited indicators

    /// Baseline recipe for the active look (used for reset detents and edited-state dots).
    private var lookBaseline: EditRecipe {
        if let look = Look.named(session.recipe.look) { return look.recipe }
        var base = EditRecipe()
        if session.recipe.film != nil { base.grain = FilmRecipe.defaultGrain }
        if session.recipe.lut != nil { base.lut = session.recipe.lut }
        return base
    }

    private func isSubTabEdited(_ tab: EditorSubTab) -> Bool {
        let r = session.recipe
        let base = lookBaseline
        switch tab.id {
        case "toneCurve":
            return r.hasAnyPointCurve || r.hasParametricCurve
        case "mixer":
            return r.hasActiveMixer
        case "tinting":
            return r.gradeShadowAmountValue != 0 || r.gradeMidAmountValue != 0 || r.gradeHighlightAmountValue != 0
        case "focus":
            return r.focusBlurValue > 0
        case "grain":
            if r.effectiveGrainStyle != base.effectiveGrainStyle || r.pixelGrainValue != base.pixelGrainValue {
                return true
            }
            for control in tab.controls {
                if case .slider(let a) = control, abs(r[keyPath: a.keyPath] - defaultValue(a)) > 0.5 {
                    return true
                }
            }
            return false
        default:
            for control in tab.controls {
                switch control {
                case .slider(let a):
                    if abs(r[keyPath: a.keyPath] - defaultValue(a)) > 0.5 { return true }
                case .toggle(_, _, let kp):
                    if r[keyPath: kp] != base[keyPath: kp] { return true }
                default:
                    break
                }
            }
            return false
        }
    }

    /// Double-tapping a sub-tab pill: every control in it back to the active look's default
    /// (the whole mixer, all three tinting zones, every curve channel and the parametric
    /// sliders), as one Undo step. Already at its defaults, nothing happens.
    private func resetSubTab(_ tab: EditorSubTab) {
        let base = lookBaseline
        func reset(_ r: inout EditRecipe) {
            switch tab.id {
            case "toneCurve":
                r.pointCurveRGB = base.pointCurveRGB
                r.pointCurveR = base.pointCurveR
                r.pointCurveG = base.pointCurveG
                r.pointCurveB = base.pointCurveB
                r.curveHighlights = base.curveHighlights
                r.curveLights = base.curveLights
                r.curveDarks = base.curveDarks
                r.curveShadows = base.curveShadows
            case "mixer":
                r.mixer = base.mixer
                r.colorPoints = base.colorPoints
            case "tinting":
                r.gradeShadowHue = base.gradeShadowHue
                r.gradeShadowAmount = base.gradeShadowAmount
                r.gradeMidHue = base.gradeMidHue
                r.gradeMidAmount = base.gradeMidAmount
                r.gradeHighlightHue = base.gradeHighlightHue
                r.gradeHighlightAmount = base.gradeHighlightAmount
            case "focus":
                r.focusBlur = nil
                r.focusDepth = nil
                r.focusRange = nil
                r.focusPoint = nil
            case "grain":
                r.grainStyle = base.grainStyle
                r.pixelGrainValue = base.pixelGrainValue
                for control in tab.controls {
                    if case .slider(let a) = control { r[keyPath: a.keyPath] = defaultValue(a) }
                }
            default:
                for control in tab.controls {
                    switch control {
                    case .slider(let a): r[keyPath: a.keyPath] = defaultValue(a)
                    case .toggle(_, _, let kp): r[keyPath: kp] = base[keyPath: kp]
                    default: break
                    }
                }
            }
        }
        var untouched = session.recipe
        reset(&untouched)
        guard untouched != session.recipe else { return }
        // As a slider edit does: an older film photo moves to the current film math first.
        var r = (session.recipe.film != nil && session.recipe.film?.engine != FilmRecipe.currentEngine)
            ? FilmMigration.migrate(session.recipe, developsFromRAW: session.developsFromRAW).recipe
            : session.recipe
        reset(&r)
        pushUndo()
        Haptics.impact(.medium)
        withAnimation(.snappy) { session.recipe = r }
        if tab.id == "mixer", r.colorPoints == nil {
            selectedColorPointID = nil
            if mixerMode == .wheel { mixerIsolateActive = false }
        }
    }

    private func hasHiddenAdvancedEdits(in t: EditorTool) -> Bool {
        let r = session.recipe
        switch t {
        case .color:
            return r.gradeShadowAmountValue != 0 || r.gradeMidAmountValue != 0 || r.gradeHighlightAmountValue != 0
        case .film:
            return isFilm && (r.filmSilver != 0 || r.filmGrainColor != 0
                              || r.filmHalationSize != 100 || r.filmHalationColor != 0)
        case .texture:
            return r.dehazeValue != 0
        default:
            return false
        }
    }

    private func isToolEdited(_ t: EditorTool) -> Bool {
        switch t {
        case .looks:
            return session.recipe.look != nil || session.recipe.appleToneOn
        case .mask:
            return !session.recipe.maskList.isEmpty
        case .crop:
            return !session.recipe.isGeometryIdentity
        case .tone, .color, .film, .texture:
            let expanded = t == tool && showMoreInTool
            if subTabs(t, advanced: expanded).contains(where: isSubTabEdited) { return true }
            return !expanded && hasHiddenAdvancedEdits(in: t)
        }
    }

    private func defaultValue(_ adj: Adjustment) -> Double {
        switch adj.id {
        case "rawNR", "rawLTM", "rawBoost":
            return session.rawDefault(adj.id) ?? EditRecipe()[keyPath: adj.keyPath]
        case "appleTone" where session.recipe.film == nil:
            return session.rawDefault("rawLTM") ?? EditRecipe()[keyPath: adj.keyPath]
        case "appleToneAmount" where isFilm:
            return 100
        case "appleToneAmount":
            let camera = session.rawDefault("rawLTM") ?? 0
            return camera > 0 ? camera : 100
        default:
            // Reset to the active look's own starting value (e.g. Phromagraph grain = 0,
            // Noir vignette = 34, Portrait 400+ highlightRecovery = 60).
            return lookBaseline[keyPath: adj.keyPath]
        }
    }
}

/// A labelled slider: name and value above the track, a mark at the default, the fill
/// running from the default to the value. Double-tap resets; a tick when it crosses the
/// default. Dragging vertically away from the track slows scrubbing for fine precision.
struct GradeSlider: View {
    let id: String
    let name: String
    let range: ClosedRange<Double>
    let format: ((Double) -> String)?
    @Binding var value: Double
    let defaultValue: Double
    var onBegin: () -> Void = {}
    /// The accessibility identifier, when not `editor.slider.<id>`.
    var identifier: String? = nil

    init(adjustment: Adjustment, value: Binding<Double>, defaultValue: Double,
         onBegin: @escaping () -> Void = {}, identifier: String? = nil) {
        self.id = adjustment.id
        self.name = adjustment.name
        self.range = adjustment.range
        self.format = adjustment.format
        self._value = value
        self.defaultValue = defaultValue
        self.onBegin = onBegin
        self.identifier = identifier
    }

    init(id: String, name: String, range: ClosedRange<Double>,
         format: ((Double) -> String)? = nil,
         value: Binding<Double>, defaultValue: Double,
         onBegin: @escaping () -> Void = {}, identifier: String? = nil) {
        self.id = id
        self.name = name
        self.range = range
        self.format = format
        self._value = value
        self.defaultValue = defaultValue
        self.onBegin = onBegin
        self.identifier = identifier
    }

    @State private var lastDragX: CGFloat?
    @State private var rawValue: Double?
    /// True while a drag is in progress; SwiftUI resets it even when the drag is cancelled
    /// (which `onEnded` never hears about), so a stale start never leaks into the next drag.
    @GestureState private var dragging = false
    /// The drag has changed the value (and pushed its undo step).
    @State private var dragMoved = false
    @State private var crossTick = 0

    private var label: String {
        if let format { return format(value) }
        let i = Int(value.rounded())
        return (range.lowerBound < 0 && i > 0) ? "+\(i)" : "\(i)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(name).font(.system(size: 12, weight: .semibold))
                Text(label)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(value == defaultValue ? Color.white.opacity(0.45) : Color.tan)
                    .contentTransition(.numericText())
            }
            GeometryReader { geo in
                let w = geo.size.width
                let span = range.upperBound - range.lowerBound
                let x = CGFloat((value - range.lowerBound) / span) * w
                let d = CGFloat((defaultValue - range.lowerBound) / span) * w
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18)).frame(height: 3)
                    Capsule().fill(Color.tan)
                        .frame(width: max(0, abs(x - d)), height: 3)
                        .offset(x: min(x, d))
                    Circle().fill(Color.white.opacity(0.6)).frame(width: 5, height: 5)
                        .offset(x: d - 2.5)
                    Circle().fill(Color.white)
                        .frame(width: 24, height: 24)
                        .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                        .offset(x: x - 12)
                }
                .frame(height: 28)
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
                            // Pulling vertically away from the track scales down sensitivity for fine control.
                            let vy = abs(g.translation.height)
                            let precision: Double = vy < 30 ? 1.0 : vy < 90 ? 0.4 : 0.15
                            let delta = Double(dx / max(w, 1)) * span * precision
                            let nextRaw = min(max((rawValue ?? value) + delta, range.lowerBound), range.upperBound)
                            rawValue = nextRaw
                            var v = nextRaw
                            // A little detent at the default.
                            if abs(v - defaultValue) < span * 0.012 { v = defaultValue }
                            v = v.rounded()
                            if v != value {
                                // One undo step per drag, and only once it changes something.
                                if !dragMoved { dragMoved = true; onBegin() }
                                if (value - defaultValue).sign != (v - defaultValue).sign || v == defaultValue { crossTick += 1 }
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
            .frame(height: 28)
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
        .accessibilityIdentifier(identifier ?? "editor.slider.\(id)")
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) / 50
            onBegin()
            value = min(max(value + (direction == .increment ? step : -step), range.lowerBound), range.upperBound)
        }
    }
}
