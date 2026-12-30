#if !APP_EXTENSION
import SwiftUI

/// Bottom tool panel for Masking & Local Lighting.
/// Three crisp states (2-second rule):
/// 1. Creator strip (when no masks exist or `+` is tapped): 1-tap Select (Smart), Sky, Subject,
///    People, Background, Radial, Linear, Brush.
/// 2. Lighting, Curve, Color & Detail controls for the active mask.
/// 3. Refine mode: Add/Subtract with Smart (tap/swipe region + live Range + All Similar) or
///    manual Edge-Aware Brush, plus Invert and Feather.
struct MaskPanel: View {
    @Binding var masks: [EditMask]
    @Binding var selectedMaskID: UUID?
    @Binding var showingCreator: Bool
    @Binding var isRefining: Bool
    @Binding var refineTool: MaskRefineTool
    @Binding var adjustmentGroup: MaskAdjustmentGroup
    @Binding var brushSubtract: Bool
    @Binding var brushSize: Double
    @Binding var brushEdgeAware: Bool
    @Binding var smartTolerance: Double
    @Binding var smartMatchSimilar: Bool
    @Binding var shapeExpand: Double
    @Binding var shapeSmartSnap: Bool
    @Binding var depthShowTools: Bool
    let histogram: Histogram
    let isFilm: Bool
    let depthSource: String?
    let engineOptions: MaskEngineOptions

    var onBeginEdit: () -> Void
    var onCreateMask: (MaskKind) -> Void
    var onSelectMask: (UUID) -> Void
    var onToggleOverlay: () -> Void
    var onSliderTouch: () -> Void
    var onShowHelp: () -> Void
    var onShowEngineSheet: () -> Void

    @State private var selectionTick = 0

    private var engineBadgeLabel: String {
        switch engineOptions.selectBackend {
        case .auto:
            let mlReady = (engineOptions.samEnabled && MLModelStorage.isInstalled(.sam2Tiny))
                || (engineOptions.depthMLEnabled && MLModelStorage.isInstalled(.depthAnythingV2))
            return mlReady ? "ML" : "Engine"
        case .sam2: return "SAM 2"
        case .vision: return "Vision"
        case .classic: return "Edge"
        }
    }

    private var engineBadgeActive: Bool {
        (engineOptions.wantsSAM && MLModelStorage.isInstalled(.sam2Tiny))
            || (engineOptions.depthMLEnabled && MLModelStorage.isInstalled(.depthAnythingV2))
    }

    private var selectedIndex: Int? {
        guard let id = selectedMaskID else { return masks.isEmpty ? nil : 0 }
        return masks.firstIndex(where: { $0.id == id }) ?? (masks.isEmpty ? nil : 0)
    }

    var body: some View {
        Group {
            if masks.isEmpty || showingCreator {
                creatorPanel
            } else if isRefining, let idx = selectedIndex {
                refinePanel(index: idx)
            } else if let idx = selectedIndex {
                adjustPanel(index: idx)
            }
        }
        .sensoryFeedback(.selection, trigger: selectionTick)
    }

    // MARK: - 1. Creator Strip

    private var creatorPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Add Mask")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                if !masks.isEmpty {
                    Button("Cancel") {
                        Haptics.selectionChanged()
                        withAnimation(.snappy(duration: 0.2)) { showingCreator = false }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.tan)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .buttonStyle(PressScaleStyle(scale: 0.93))
                    .accessibilityIdentifier("editor.mask.creator.cancel")
                }
                enginePillButton
                Button {
                    Haptics.selectionChanged()
                    onShowHelp()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 40, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityIdentifier("editor.info")
                .accessibilityLabel("About masks")
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(MaskKind.allCases) { kind in
                        Button {
                            selectionTick += 1
                            onCreateMask(kind)
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: kind.symbol)
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(kind == .select ? Color.tan : .white)
                                    .frame(width: 62, height: 62)
                                    .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(kind == .select ? Color.tan.opacity(0.45) : Color.white.opacity(0.14), lineWidth: 0.75)
                                    )
                                Text(kind.label)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScaleStyle(scale: 0.94))
                        .accessibilityIdentifier("editor.mask.add.\(kind.rawValue)")
                    }
                }
                .padding(.horizontal, 16)
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 10)
    }

    // MARK: - 2. Mask Lighting, Curve, Color & Detail Panel

    private func deleteMask(id: UUID) {
        guard let i = masks.firstIndex(where: { $0.id == id }) else { return }
        Haptics.impact(.medium)
        onBeginEdit()
        var next = masks
        next.remove(at: i)
        masks = next
        selectedMaskID = next.indices.contains(i) ? next[i].id : next.last?.id
    }

    private func adjustPanel(index idx: Int) -> some View {
        let mask = masks[idx]
        let maskID = mask.id
        return VStack(alignment: .leading, spacing: 6) {
            // Row 1: Mask pills + Refine + More + 1-tap Delete
            HStack(spacing: 2) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(masks.enumerated()), id: \.element.id) { i, item in
                            let selected = item.id == mask.id
                            let edited = !item.adjustments.isIdentity
                            Button {
                                selectionTick += 1
                                onSelectMask(item.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: item.enabled ? item.kind.symbol : "eye.slash")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(item.name)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 11).padding(.vertical, 6)
                                .foregroundStyle(selected ? Color.black : (edited ? Color.tan : Color.white.opacity(item.enabled ? 0.85 : 0.45)))
                                .background(selected ? Color.white : (edited ? Color.tan.opacity(0.14) : Color.white.opacity(0.1)), in: Capsule())
                                .overlay(
                                    Capsule().stroke(edited ? Color.tan.opacity(selected ? 1.0 : 0.78) : Color.clear,
                                                     lineWidth: selected ? 1.5 : 1.25)
                                )
                                .opacity(item.enabled ? 1 : 0.6)
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(PressScaleStyle(scale: 0.95))
                            .contextMenu {
                                Button {
                                    Haptics.selectionChanged()
                                    guard let k = masks.firstIndex(where: { $0.id == item.id }) else { return }
                                    onBeginEdit()
                                    masks[k].inverted.toggle()
                                    onSelectMask(item.id)
                                } label: {
                                    Label(item.inverted ? "Un-invert Mask" : "Invert Mask",
                                          systemImage: "circle.lefthalf.filled")
                                }
                                Button {
                                    Haptics.selectionChanged()
                                    guard let k = masks.firstIndex(where: { $0.id == item.id }) else { return }
                                    onBeginEdit()
                                    masks[k].enabled.toggle()
                                } label: {
                                    Label(item.enabled ? "Hide Mask Effect" : "Show Mask Effect",
                                          systemImage: item.enabled ? "eye.slash" : "eye")
                                }
                                Button {
                                    Haptics.selectionChanged()
                                    onBeginEdit()
                                    var copy = item
                                    copy.id = UUID()
                                    copy.name = "\(item.name) Copy"
                                    masks.append(copy)
                                    onSelectMask(copy.id)
                                } label: {
                                    Label("Duplicate Mask", systemImage: "plus.square.on.square")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    deleteMask(id: item.id)
                                } label: {
                                    Label("Delete Mask", systemImage: "trash")
                                }
                            }
                            .accessibilityIdentifier("editor.mask.pill.\(i)")
                        }

                        // Add another mask
                        Button {
                            selectionTick += 1
                            withAnimation(.snappy(duration: 0.2)) { showingCreator = true }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Color.white.opacity(0.08), in: Capsule())
                                .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScaleStyle(scale: 0.93))
                        .accessibilityLabel("Add mask")
                        .accessibilityIdentifier("editor.mask.add")
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 4)
                }

                // Refine (Depth Range, Foreground Range, Smart tap/swipe + Edge-aware Brush + Feather)
                Button {
                    selectionTick += 1
                    depthShowTools = false
                    if mask.kind == .brush && mask.regionList.isEmpty {
                        refineTool = .brush
                    } else if mask.kind == .select {
                        refineTool = .smart
                    }
                    withAnimation(.snappy(duration: 0.2)) { isRefining = true }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mask.kind == .depth ? "cube.transparent" : (mask.kind == .select ? "wand.and.stars" : "paintbrush.pointed"))
                            .font(.system(size: 11, weight: .semibold))
                        Text(mask.kind == .depth ? "Depth" : "Refine")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .foregroundStyle(mask.hasRefinements ? Color.tan : Color.white.opacity(0.9))
                    .background(mask.hasRefinements ? Color.tan.opacity(0.16) : Color.white.opacity(0.12), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.95))
                .accessibilityIdentifier("editor.mask.refine")

                // Mask actions menu (44 pt tap target with visible circular pill)
                Menu {
                    Button {
                        Haptics.selectionChanged()
                        guard let k = masks.firstIndex(where: { $0.id == maskID }) else { return }
                        onBeginEdit()
                        masks[k].inverted.toggle()
                        onSelectMask(maskID)
                    } label: {
                        Label(mask.inverted ? "Un-invert Mask" : "Invert Mask",
                              systemImage: "circle.lefthalf.filled")
                    }
                    Button {
                        Haptics.selectionChanged()
                        guard let k = masks.firstIndex(where: { $0.id == maskID }) else { return }
                        onBeginEdit()
                        masks[k].enabled.toggle()
                    } label: {
                        Label(mask.enabled ? "Hide Mask Effect" : "Show Mask Effect",
                              systemImage: mask.enabled ? "eye.slash" : "eye")
                    }
                    Button {
                        Haptics.selectionChanged()
                        onBeginEdit()
                        var copy = mask
                        copy.id = UUID()
                        copy.name = "\(mask.name) Copy"
                        masks.append(copy)
                        onSelectMask(copy.id)
                    } label: {
                        Label("Duplicate Mask", systemImage: "plus.square.on.square")
                    }
                    if !mask.adjustments.isIdentity {
                        Button {
                            Haptics.impact(.medium)
                            guard let k = masks.firstIndex(where: { $0.id == maskID }) else { return }
                            onBeginEdit()
                            masks[k].adjustments = MaskAdjustments()
                        } label: {
                            Label("Reset Lighting", systemImage: "arrow.counterclockwise")
                        }
                    }
                    Button {
                        Haptics.selectionChanged()
                        onShowEngineSheet()
                    } label: {
                        Label("Mask Engines & ML…", systemImage: "cpu")
                    }
                    Button {
                        Haptics.selectionChanged()
                        onShowHelp()
                    } label: {
                        Label("About Masks…", systemImage: "info.circle")
                    }
                    Divider()
                    Button(role: .destructive) {
                        deleteMask(id: maskID)
                    } label: {
                        Label("Delete Mask", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.12), in: Circle())
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Mask options")
                .accessibilityIdentifier("editor.mask.more")

                // Direct 1-tap Delete button (Undo restores immediately)
                Button {
                    deleteMask(id: maskID)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.10), in: Circle())
                        .frame(width: 40, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.92))
                .padding(.trailing, 8)
                .accessibilityLabel("Delete mask")
                .accessibilityIdentifier("editor.mask.delete")
            }

            // Row 2: Light / Curve / Color / Detail switch (spacious SwiftUI capsule buttons)
            HStack(spacing: 6) {
                ForEach(MaskAdjustmentGroup.allCases) { group in
                    let selected = adjustmentGroup == group
                    let edited = isGroupEdited(group, in: mask.adjustments)
                    Button {
                        selectionTick += 1
                        withAnimation(.snappy(duration: 0.18)) { adjustmentGroup = group }
                    } label: {
                        HStack(spacing: 4) {
                            Text(group.label)
                                .font(.system(size: 12, weight: .semibold))
                            if edited {
                                Circle()
                                    .fill(selected ? Color.black.opacity(0.65) : Color.tan)
                                    .frame(width: 4, height: 4)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .foregroundStyle(selected ? Color.black : (edited ? Color.tan : Color.white.opacity(0.85)))
                        .background(selected ? Color.white : (edited ? Color.tan.opacity(0.14) : Color.white.opacity(0.1)), in: Capsule())
                        .overlay(
                            Capsule().stroke(edited && !selected ? Color.tan.opacity(0.55) : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle(scale: 0.95))
                    .simultaneousGesture(TapGesture(count: 2).onEnded {
                        resetGroup(group, at: idx)
                    })
                    .accessibilityIdentifier("editor.mask.group.\(group.rawValue)")
                }
            }
            .padding(.horizontal, 16)

            // Row 3: Controls for the active category
            switch adjustmentGroup {
            case .light:
                VStack(spacing: 4) {
                    maskSlider(id: "maskExposure", name: "Exposure", range: -150...150,
                               format: Adjustment.stops, index: idx, keyPath: \.exposure)
                    maskSlider(id: "maskHighlights", name: "Highlights", range: -100...100,
                               format: Adjustment.unitScale, index: idx, keyPath: \.highlights)
                    maskSlider(id: "maskShadows", name: "Shadows", range: -100...100,
                               format: Adjustment.unitScale, index: idx, keyPath: \.shadows)
                    maskSlider(id: "maskBlackPoint", name: "Black Point", range: -100...100,
                               index: idx, keyPath: \.blackPointValue)
                }
                .padding(.horizontal, 20)
            case .curve:
                ToneCurveView(
                    maskAdjustments: Binding(
                        get: { masks.indices.contains(idx) ? masks[idx].adjustments : MaskAdjustments() },
                        set: { next in
                            guard masks.indices.contains(idx) else { return }
                            onSliderTouch()
                            masks[idx].adjustments = next
                        }),
                    histogram: histogram,
                    onBegin: {
                        onSliderTouch()
                        onBeginEdit()
                    })
                .id(mask.id)
                .padding(.horizontal, 16)
            case .color:
                VStack(spacing: 8) {
                    maskSlider(id: "maskWarmth", name: "Warmth", range: -100...100,
                               index: idx, keyPath: \.warmth)
                    maskSlider(id: "maskTint", name: "Tint", range: -100...100,
                               index: idx, keyPath: \.tint)
                    maskSlider(id: "maskSaturation", name: "Saturation", range: -100...100,
                               index: idx, keyPath: \.saturation)
                }
                .padding(.horizontal, 20)
            case .detail:
                VStack(spacing: 4) {
                    maskSlider(id: "maskContrast", name: "Contrast", range: -100...100,
                               format: Adjustment.contrastScale, index: idx, keyPath: \.contrast)
                    maskSlider(id: "maskStructure", name: "Structure", range: -100...100,
                               index: idx, keyPath: \.structure)
                    maskSlider(id: "maskDehaze", name: "Dehaze", range: -100...100,
                               index: idx, keyPath: \.dehaze)
                    maskSlider(id: "maskBlur", name: "Blur", range: 0...100,
                               format: LensBlur.apertureLabel, index: idx, keyPath: \.blurValue)
                }
                .padding(.horizontal, 20)
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 4)
    }

    private func resetGroup(_ group: MaskAdjustmentGroup, at idx: Int) {
        guard masks.indices.contains(idx), isGroupEdited(group, in: masks[idx].adjustments) else { return }
        onSliderTouch()
        onBeginEdit()
        switch group {
        case .light:
            masks[idx].adjustments.exposure = 0
            masks[idx].adjustments.highlights = 0
            masks[idx].adjustments.shadows = 0
            masks[idx].adjustments.blackPoint = nil
        case .curve:
            masks[idx].adjustments.curveHighlights = nil
            masks[idx].adjustments.curveLights = nil
            masks[idx].adjustments.curveDarks = nil
            masks[idx].adjustments.curveShadows = nil
            masks[idx].adjustments.pointCurveRGB = nil
            masks[idx].adjustments.pointCurveR = nil
            masks[idx].adjustments.pointCurveG = nil
            masks[idx].adjustments.pointCurveB = nil
        case .color:
            masks[idx].adjustments.warmth = 0
            masks[idx].adjustments.tint = 0
            masks[idx].adjustments.saturation = 0
        case .detail:
            masks[idx].adjustments.contrast = 0
            masks[idx].adjustments.structure = 0
            masks[idx].adjustments.dehaze = 0
            masks[idx].adjustments.blur = nil
        }
        selectionTick += 1
    }

    private func isGroupEdited(_ group: MaskAdjustmentGroup, in a: MaskAdjustments) -> Bool {
        switch group {
        case .light:
            a.exposure != 0 || a.highlights != 0 || a.shadows != 0 || a.blackPointValue != 0
        case .curve:
            a.hasAnyCurve
        case .color:
            a.warmth != 0 || a.tint != 0 || a.saturation != 0
        case .detail:
            a.contrast != 0 || a.structure != 0 || a.dehaze != 0 || a.blurValue > 0
        }
    }

    private var enginePillButton: some View {
        Button {
            Haptics.selectionChanged()
            onShowEngineSheet()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                    .font(.system(size: 11, weight: .semibold))
                Text(engineBadgeLabel)
                    .font(.system(size: 11, weight: .semibold))
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .foregroundStyle(engineBadgeActive ? Color.tan : Color.white.opacity(0.82))
            .background(engineBadgeActive ? Color.tan.opacity(0.16) : Color.white.opacity(0.1), in: Capsule())
            .overlay(Capsule().stroke(engineBadgeActive ? Color.tan.opacity(0.45) : Color.white.opacity(0.15), lineWidth: 0.75))
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle(scale: 0.94))
        .accessibilityIdentifier("editor.mask.engine")
        .accessibilityLabel("Mask engines and ML settings")
    }

    // MARK: - 3. Refine Mode (Depth Range / Tap / Box / Lasso / Brush + Feather)

    private func refinePanel(index idx: Int) -> some View {
        let mask = masks[idx]
        let hasForegroundRange = mask.kind == .foreground && depthSource != nil
        let showingDepthRange = mask.kind == .depth && !depthShowTools
        let showingForegroundRange = hasForegroundRange && !depthShowTools
        let showingRangeView = showingDepthRange || showingForegroundRange
        return VStack(alignment: .leading, spacing: 8) {
            // Row 1: Mode / Depth / Foreground Range toggle + Invert + Clear + Engine + Done
            HStack(spacing: 6) {
                if mask.kind == .depth || hasForegroundRange {
                    Picker("Range Mode", selection: Binding(
                        get: { depthShowTools },
                        set: { next in
                            depthShowTools = next
                            Haptics.selectionChanged()
                        }
                    )) {
                        Text("Range").tag(false)
                        Text("Refine").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 138)
                    .accessibilityIdentifier(mask.kind == .depth ? "editor.mask.depth.mode" : "editor.mask.foreground.mode")
                } else {
                    Picker("Mode", selection: Binding(
                        get: { brushSubtract },
                        set: { next in
                            brushSubtract = next
                            Haptics.selectionChanged()
                        }
                    )) {
                        Text("Add").tag(false)
                        Text("Subtract").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 138)
                    .accessibilityIdentifier("editor.mask.refine.mode")
                }

                Button {
                    onBeginEdit()
                    masks[idx].inverted.toggle()
                    selectionTick += 1
                } label: {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(mask.inverted ? Color.black : Color.white)
                        .frame(width: 30, height: 30)
                        .background(mask.inverted ? Color.tan : Color.white.opacity(0.12), in: Capsule())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.94))
                .padding(.horizontal, -7)
                .accessibilityLabel("Invert mask")
                .accessibilityIdentifier("editor.mask.refine.invert")

                if mask.hasRefinements && !showingRangeView {
                    Button("Clear") {
                        Haptics.impact(.medium)
                        onBeginEdit()
                        masks[idx].strokes = nil
                        masks[idx].regions = nil
                        masks[idx].shapes = nil
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 4).padding(.vertical, 6)
                    .contentShape(Rectangle())
                    .buttonStyle(PressScaleStyle(scale: 0.93))
                    .accessibilityIdentifier("editor.mask.refine.clear")
                }

                Spacer(minLength: 2)

                enginePillButton

                Button {
                    selectionTick += 1
                    withAnimation(.snappy(duration: 0.2)) { isRefining = false }
                } label: {
                    Text("Done")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.tan, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.95))
                .accessibilityIdentifier("editor.mask.refine.done")
            }
            .padding(.horizontal, 16)

            if showingDepthRange {
                depthRangeControls(index: idx, mask: mask)
            } else if showingForegroundRange {
                foregroundRangeControls(index: idx, mask: mask)
            } else {
            // Row 2: 4 spacious tool pills (Tap · Box · Lasso · Brush)
            HStack(spacing: 6) {
                ForEach(MaskRefineTool.allCases) { t in
                    let selected = refineTool == t
                    Button {
                        selectionTick += 1
                        withAnimation(.snappy(duration: 0.18)) { refineTool = t }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: t.symbol)
                                .font(.system(size: 11, weight: .semibold))
                            Text(t.label)
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .foregroundStyle(selected ? Color.black : Color.white.opacity(0.85))
                        .background(selected ? Color.white : Color.white.opacity(0.1), in: Capsule())
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle(scale: 0.95))
                    .accessibilityIdentifier("editor.mask.refine.tool.\(t.rawValue)")
                }
            }
            .padding(.horizontal, 16)

            switch refineTool {
            case .smart:
                // Match Similar toggle: switches between Connected Surface and All Matching Surfaces.
                HStack(spacing: 8) {
                    Image(systemName: "square.on.square.dashed")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(smartMatchSimilar ? Color.tan : Color.white.opacity(0.55))
                    Text("All Similar")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Toggle("All Similar", isOn: Binding(
                        get: { smartMatchSimilar },
                        set: { next in
                            smartMatchSimilar = next
                            if masks.indices.contains(idx), !masks[idx].regionList.isEmpty {
                                onBeginEdit()
                                let last = masks[idx].regionList.count - 1
                                masks[idx].regionList[last].matchSimilar = next
                            }
                        }
                    ))
                    .labelsHidden()
                    .tint(.tan)
                }
                .padding(.horizontal, 20)
                .accessibilityIdentifier("editor.mask.refine.similar")

                VStack(spacing: 6) {
                    let bindsForegroundRange = mask.kind == .foreground && mask.regionList.isEmpty && depthSource != nil
                    GradeSlider(
                        id: "maskSmartRange",
                        name: bindsForegroundRange ? "Foreground Range" : "Range",
                        range: 5...100,
                        value: Binding(
                            get: {
                                if bindsForegroundRange {
                                    return masks.indices.contains(idx) ? masks[idx].foregroundRangeValue : 50
                                }
                                return smartTolerance
                            },
                            set: { v in
                                if bindsForegroundRange {
                                    guard masks.indices.contains(idx) else { return }
                                    masks[idx].foregroundRangeValue = v
                                } else {
                                    smartTolerance = v
                                    if masks.indices.contains(idx), !masks[idx].regionList.isEmpty {
                                        let last = masks[idx].regionList.count - 1
                                        masks[idx].regionList[last].tolerance = v
                                    }
                                }
                            }
                        ),
                        defaultValue: 50,
                        onBegin: {
                            if bindsForegroundRange || (masks.indices.contains(idx) && !masks[idx].regionList.isEmpty) {
                                onBeginEdit()
                            }
                        },
                        identifier: "editor.slider.maskSmartRange"
                    )
                    featherSlider(index: idx, mask: mask)
                }
                .padding(.horizontal, 20)

            case .box, .lasso:
                // Smart Snap toggle (GrabCut tighten/grow vs exact drawn shape) + live Tighten/Grow slider.
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(shapeSmartSnap ? Color.tan : Color.white.opacity(0.55))
                    Text("Smart Snap")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Toggle("Smart Snap", isOn: Binding(
                        get: { shapeSmartSnap },
                        set: { next in
                            shapeSmartSnap = next
                            if masks.indices.contains(idx), !masks[idx].shapeList.isEmpty {
                                onBeginEdit()
                                let last = masks[idx].shapeList.count - 1
                                masks[idx].shapeList[last].smartSnap = next
                            }
                        }
                    ))
                    .labelsHidden()
                    .tint(.tan)
                }
                .padding(.horizontal, 20)
                .accessibilityIdentifier("editor.mask.refine.smartSnap")

                VStack(spacing: 6) {
                    GradeSlider(
                        id: "maskShapeExpand",
                        name: "Tighten / Grow",
                        range: -100...100,
                        value: Binding(
                            get: { shapeExpand },
                            set: { v in
                                shapeExpand = v
                                if masks.indices.contains(idx), !masks[idx].shapeList.isEmpty {
                                    let last = masks[idx].shapeList.count - 1
                                    masks[idx].shapeList[last].expand = v
                                }
                            }
                        ),
                        defaultValue: 0,
                        onBegin: {
                            if masks.indices.contains(idx), !masks[idx].shapeList.isEmpty {
                                onBeginEdit()
                            }
                        },
                        identifier: "editor.slider.maskShapeExpand"
                    )
                    featherSlider(index: idx, mask: mask)
                }
                .padding(.horizontal, 20)

            case .brush:
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(brushEdgeAware ? Color.tan : Color.white.opacity(0.5))
                    Text("Edge Aware")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Toggle("Edge Aware", isOn: $brushEdgeAware)
                        .labelsHidden()
                        .tint(.tan)
                }
                .padding(.horizontal, 20)
                .accessibilityIdentifier("editor.mask.refine.edgeAware")

                VStack(spacing: 6) {
                    GradeSlider(
                        id: "maskBrushSize",
                        name: "Brush Size",
                        range: 5...100,
                        value: Binding(
                            get: { ((brushSize - 0.02) / 0.23 * 95 + 5).rounded() },
                            set: { v in brushSize = 0.02 + (v - 5) / 95 * 0.23 }
                        ),
                        defaultValue: 35,
                        identifier: "editor.slider.maskBrushSize"
                    )
                    featherSlider(index: idx, mask: mask)
                }
                .padding(.horizontal, 20)
            }
            } // end if !showingDepthRange

            Spacer(minLength: 0)
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private func foregroundRangeControls(index idx: Int, mask: EditMask) -> some View {
        let isCustomRange = masks.indices.contains(idx) && masks[idx].foregroundRange != nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.tan)
                Text(depthSource ?? "Depth Foreground")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))
                Spacer()
                if isCustomRange {
                    Button {
                        Haptics.selectionChanged()
                        onBeginEdit()
                        masks[idx].foregroundRange = nil
                    } label: {
                        Text("Auto")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.tan)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(Color.tan.opacity(0.16), in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleStyle(scale: 0.93))
                    .accessibilityIdentifier("editor.mask.foreground.auto")
                } else {
                    Text("Auto · Drag to adjust")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .padding(.horizontal, 20)

            VStack(spacing: 6) {
                GradeSlider(
                    id: "maskForegroundRange",
                    name: "Foreground Range",
                    range: 5...100,
                    value: Binding(
                        get: { masks.indices.contains(idx) ? masks[idx].foregroundRangeValue : 50 },
                        set: { v in
                            guard masks.indices.contains(idx) else { return }
                            masks[idx].foregroundRangeValue = v
                        }
                    ),
                    defaultValue: 50,
                    onBegin: onBeginEdit,
                    identifier: "editor.slider.maskForegroundRange"
                )
                featherSlider(index: idx, mask: mask)
            }
            .padding(.horizontal, 20)
        }
    }

    @ViewBuilder
    private func depthRangeControls(index idx: Int, mask: EditMask) -> some View {
        if let source = depthSource {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.tan)
                    Text(source)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                    Spacer()
                    Text("0 = Sky · 100 = Closest")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .padding(.horizontal, 20)

                VStack(spacing: 4) {
                    GradeSlider(
                        id: "maskDepthFar",
                        name: "Far Cutoff",
                        range: 0...100,
                        value: Binding(
                            get: { masks.indices.contains(idx) ? (masks[idx].depth ?? DepthMask()).far : 45 },
                            set: { v in
                                guard masks.indices.contains(idx) else { return }
                                var d = masks[idx].depth ?? DepthMask()
                                d.far = v
                                masks[idx].depth = d
                            }
                        ),
                        defaultValue: 45,
                        onBegin: onBeginEdit,
                        identifier: "editor.slider.maskDepthFar"
                    )
                    GradeSlider(
                        id: "maskDepthNear",
                        name: "Near Cutoff",
                        range: 0...100,
                        value: Binding(
                            get: { masks.indices.contains(idx) ? (masks[idx].depth ?? DepthMask()).near : 100 },
                            set: { v in
                                guard masks.indices.contains(idx) else { return }
                                var d = masks[idx].depth ?? DepthMask()
                                d.near = v
                                masks[idx].depth = d
                            }
                        ),
                        defaultValue: 100,
                        onBegin: onBeginEdit,
                        identifier: "editor.slider.maskDepthNear"
                    )
                    GradeSlider(
                        id: "maskDepthFalloff",
                        name: "Falloff",
                        range: 2...50,
                        value: Binding(
                            get: { masks.indices.contains(idx) ? (masks[idx].depth ?? DepthMask()).falloff : 18 },
                            set: { v in
                                guard masks.indices.contains(idx) else { return }
                                var d = masks[idx].depth ?? DepthMask()
                                d.falloff = v
                                masks[idx].depth = d
                            }
                        ),
                        defaultValue: 18,
                        onBegin: onBeginEdit,
                        identifier: "editor.slider.maskDepthFalloff"
                    )
                }
                .padding(.horizontal, 20)
            }
        } else {
            let mgr = MLModelManager.shared
            let status = mgr.status(for: .depthAnythingV2)
            VStack(alignment: .leading, spacing: 10) {
                Text("This photo has no embedded depth map. Download Depth Anything V2 (~25 MB) to slice near vs. far depth on any photo.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.78))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    switch status {
                    case .downloading(let p):
                        ProgressView(value: p)
                            .tint(.tan)
                        Text("\(Int(p * 100))%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                    case .compiling:
                        ProgressView().tint(.tan)
                        Text("Compiling model…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                    default:
                        Button {
                            Haptics.selectionChanged()
                            mgr.download(.depthAnythingV2)
                        } label: {
                            Label("Download Depth AI (~25 MB)", systemImage: "arrow.down.circle.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(Color.tan, in: Capsule())
                        }
                        .buttonStyle(PressScaleStyle(scale: 0.95))
                        .accessibilityIdentifier("editor.mask.depth.download")
                    }
                    Spacer()
                }
            }
            .padding(14)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 16)
        }
    }

    private func featherSlider(index idx: Int, mask: EditMask) -> some View {
        GradeSlider(
            id: "maskFeather",
            name: "Feather",
            range: 0...100,
            value: Binding(
                get: {
                    guard masks.indices.contains(idx) else { return 20 }
                    if masks[idx].kind == .radial, let r = masks[idx].radial { return r.feather }
                    return masks[idx].feather
                },
                set: { v in
                    guard masks.indices.contains(idx) else { return }
                    if masks[idx].kind == .radial {
                        var r = masks[idx].radial ?? RadialMask()
                        r.feather = v
                        masks[idx].radial = r
                    } else {
                        masks[idx].feather = v
                    }
                }
            ),
            defaultValue: mask.kind.defaultFeather,
            onBegin: onBeginEdit,
            identifier: "editor.slider.maskFeather"
        )
    }

    // MARK: - Slider Helper

    private func maskSlider(id: String, name: String, range: ClosedRange<Double>,
                            format: ((Double) -> String)? = nil,
                            index idx: Int,
                            keyPath: WritableKeyPath<MaskAdjustments, Double>) -> some View {
        GradeSlider(
            id: id,
            name: name,
            range: range,
            format: format,
            value: Binding(
                get: { masks.indices.contains(idx) ? masks[idx].adjustments[keyPath: keyPath] : 0 },
                set: { v in
                    guard masks.indices.contains(idx) else { return }
                    onSliderTouch()
                    masks[idx].adjustments[keyPath: keyPath] = v
                }
            ),
            defaultValue: 0,
            onBegin: {
                onSliderTouch()
                onBeginEdit()
            },
            identifier: "editor.slider.\(id)"
        )
    }
}

/// Settings sheet to A/B test segmentation engines (SAM 2.1 Tiny CoreML, Apple Vision Instances,
/// Classic OKLab Edge, GPU Edge-Preserve Upsample) and manage on-device CoreML model weights.
struct MaskEngineSheet: View {
    @Binding var options: MaskEngineOptions
    var onChanged: (_ clearAssets: Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    private let manager = MLModelManager.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Selection Engine", selection: Binding(
                        get: { options.selectBackend },
                        set: { next in
                            Haptics.selectionChanged()
                            options.selectBackend = next
                            options.save()
                            onChanged(false)
                        }
                    )) {
                        ForEach(MaskSelectBackend.allCases) { b in
                            Text(b.label).tag(b)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("editor.mask.engine.backend")

                    Text(options.selectBackend.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if options.selectBackend == .sam2 && (!options.samEnabled || !MLModelStorage.isInstalled(.sam2Tiny)) {
                        Label("SAM 2.1 Tiny isn't active yet — enable & download it below (falling back to Classic Edge).",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.tan)
                    }
                } header: {
                    Text("Tap & Box Backend")
                }

                Section {
                    Picker("Depth Source", selection: Binding(
                        get: { options.depthPreference },
                        set: { next in
                            Haptics.selectionChanged()
                            options.depthPreference = next
                            options.save()
                            onChanged(true)
                        }
                    )) {
                        ForEach(DepthSourcePreference.allCases) { p in
                            Text(p.label).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("editor.mask.engine.depthPreference")

                    Text(options.depthPreference.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Focus Blur & Depth Maps")
                }

                Section {
                    pipelineRow(task: "Tap & Box Select", engine: activeTapBoxEngineDescription)
                    pipelineRow(task: "All Similar Match", engine: "OKLab Color + Texture")
                    pipelineRow(task: "Depth & Edge Barrier", engine: activeDepthEngineDescription)
                    pipelineRow(task: "People & Subject", engine: options.visionInstances ? "Apple Vision Instances (iOS 17)" : "Apple Vision Standard")
                    pipelineRow(task: "Edge Upsampling", engine: options.gpuEdgeUpsample ? "GPU Edge-Preserve (Metal)" : "Bilinear")
                } header: {
                    Text(options.selectBackend == .auto ? "What Auto Uses Right Now" : "Active Pipeline")
                }

                Section {
                    modelRow(
                        id: .sam2Tiny,
                        isEnabled: Binding(
                            get: { options.samEnabled },
                            set: { v in
                                options.samEnabled = v
                                options.save()
                                onChanged(false)
                            }
                        ),
                        toggleID: "editor.mask.engine.sam"
                    )
                    modelRow(
                        id: .depthAnythingV2,
                        isEnabled: Binding(
                            get: { options.depthMLEnabled },
                            set: { v in
                                options.depthMLEnabled = v
                                options.save()
                                onChanged(true)
                            }
                        ),
                        toggleID: "editor.mask.engine.depth"
                    )
                } header: {
                    Text("On-Device CoreML Models")
                } footer: {
                    Text("Downloaded once from Apple's official HuggingFace CoreML repos and compiled for Neural Engine & Metal. Turn off or delete anytime to compare against Apple Vision and Classic Edge.")
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { options.visionInstances },
                        set: { v in
                            options.visionInstances = v
                            options.save()
                            onChanged(true)
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Apple Vision Instances")
                                .font(.subheadline.weight(.semibold))
                            Text("Individual people & foreground objects (iOS 17 Person/Foreground Instance masks).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.tan)
                    .accessibilityIdentifier("editor.mask.engine.vision")

                    Toggle(isOn: Binding(
                        get: { options.gpuEdgeUpsample },
                        set: { v in
                            options.gpuEdgeUpsample = v
                            options.save()
                            onChanged(false)
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("GPU Edge-Preserve Upsample")
                                .font(.subheadline.weight(.semibold))
                            Text("Snaps 512 px masks to full-resolution hair, foliage, and architectural edges on Metal.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.tan)
                    .accessibilityIdentifier("editor.mask.engine.gpu")

                    if MLMaskRuntime.isAnyModelLoaded {
                        Button {
                            Haptics.impact(.light)
                            MLMaskRuntime.unloadAll(reason: "manual release")
                            MaskEngine.clearMaskImages()
                        } label: {
                            Label("Release Loaded ML Memory", systemImage: "memorychip")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.tan)
                        }
                        .accessibilityIdentifier("editor.mask.engine.freeMemory")
                    }
                } header: {
                    Text("Apple Vision & GPU")
                }
            }
            .navigationTitle("Mask Engines & ML")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        Haptics.selectionChanged()
                        dismiss()
                    }
                        .accessibilityIdentifier("editor.mask.engine.done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
        .onAppear { manager.refreshStatuses() }
    }

    private var activeTapBoxEngineDescription: String {
        let samReady = options.samEnabled && MLModelStorage.isInstalled(.sam2Tiny)
        let depthReady = options.depthMLEnabled && MLModelStorage.isInstalled(.depthAnythingV2)
        let edgeLabel = depthReady ? "Classic + Depth" : "Classic Edge"
        switch options.selectBackend {
        case .auto:
            var chain: [String] = []
            if samReady { chain.append("SAM 2.1") }
            if options.visionInstances { chain.append("Vision") }
            chain.append(edgeLabel)
            return chain.joined(separator: " → ")
        case .sam2:
            return samReady ? "SAM 2.1 (CPU/GPU)" : "Fallback: \(edgeLabel)"
        case .vision:
            return options.visionInstances ? "Vision → \(edgeLabel)" : edgeLabel
        case .classic:
            return edgeLabel
        }
    }

    private var activeDepthEngineDescription: String {
        let mlReady = options.depthMLEnabled && MLModelStorage.isInstalled(.depthAnythingV2)
        switch options.depthPreference {
        case .auto:
            return mlReady ? "iPhone Depth → Depth Anything V2" : "iPhone Depth (Portrait / LiDAR)"
        case .iphone:
            return "iPhone Depth only (Portrait / LiDAR)"
        case .ml:
            return mlReady ? "Depth Anything V2 (forced)" : "iPhone Depth (AI not installed)"
        }
    }

    private func pipelineRow(task: String, engine: String) -> some View {
        HStack {
            Text(task)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(engine)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder
    private func modelRow(id: MLModelID, isEnabled: Binding<Bool>, toggleID: String) -> some View {
        let status = manager.status(for: id)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(id.title)
                            .font(.subheadline.weight(.semibold))
                        Text(id.sizeLabel)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Text(id.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle(id.title, isOn: isEnabled)
                    .labelsHidden()
                    .tint(.tan)
                    .accessibilityIdentifier(toggleID)
            }

            HStack(spacing: 10) {
                switch status {
                case .notInstalled:
                    Button {
                        Haptics.selectionChanged()
                        manager.download(id)
                    } label: {
                        Label("Download \(id.sizeLabel)", systemImage: "arrow.down.circle.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.tan, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("editor.mask.engine.download.\(id.rawValue)")

                case .downloading(let progress):
                    ProgressView(value: progress)
                        .tint(.tan)
                    Text("\(Int(progress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("Cancel") {
                        Haptics.selectionChanged()
                        manager.cancel(id)
                    }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)

                case .compiling:
                    ProgressView().controlSize(.small).tint(.tan)
                    Text("Compiling model…")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                case .ready:
                    Label("Installed · \(manager.installedSizes[id] ?? id.sizeLabel)", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.tan)
                    Spacer()
                    Button(role: .destructive) {
                        Haptics.impact(.medium)
                        manager.delete(id)
                        onChanged(true)
                    } label: {
                        Label("Delete", systemImage: "trash")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("editor.mask.engine.delete.\(id.rawValue)")

                case .failed(let message):
                    VStack(alignment: .leading, spacing: 4) {
                        Text(message)
                            .font(.caption2)
                            .foregroundStyle(.red)
                        Button {
                            Haptics.selectionChanged()
                            manager.download(id)
                        } label: {
                            Label("Retry Download", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.tan)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let runtimeErr = manager.runtimeErrors[id], status == .ready {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(runtimeErr)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Re-download") {
                        Haptics.selectionChanged()
                        manager.delete(id)
                        manager.download(id)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.tan)
                    .buttonStyle(.borderless)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
#endif
