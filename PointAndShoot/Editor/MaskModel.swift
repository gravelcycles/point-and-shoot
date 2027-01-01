import CoreGraphics
import Foundation

/// What a local adjustment mask starts from. Any mask (AI, gradient, or brush) can also
/// be inverted, feathered, and refined with edge-aware Add/Subtract brush strokes.
enum MaskKind: String, Codable, CaseIterable, Identifiable, Hashable {
    case select
    case sky
    case subject
    case people
    case foreground
    case background
    case depth
    case radial
    case linear
    case brush

    var id: String { rawValue }

    var label: String {
        switch self {
        case .select: "Select"
        case .sky: "Sky"
        case .subject: "Subject"
        case .people: "People"
        case .foreground: "Foreground"
        case .background: "Background"
        case .depth: "Depth"
        case .radial: "Radial"
        case .linear: "Linear"
        case .brush: "Brush"
        }
    }

    var symbol: String {
        switch self {
        case .select: "wand.and.stars"
        case .sky: "cloud.sun.fill"
        case .subject: "viewfinder"
        case .people: "person.2.fill"
        case .foreground: "square.stack.3d.up.fill"
        case .background: "square.on.square.dashed"
        case .depth: "cube.transparent"
        case .radial: "circle.dotted.and.circle"
        case .linear: "rectangle.bottomhalf.inset.filled"
        case .brush: "paintbrush.pointed.fill"
        }
    }

    /// Needs semantic/Vision/Depth mattes computed from the photo.
    var usesSemanticAssets: Bool {
        switch self {
        case .sky, .subject, .people, .foreground, .background, .depth: true
        case .select, .radial, .linear, .brush: false
        }
    }

    /// Has direct interactive geometry handles on the canvas.
    var hasCanvasHandles: Bool {
        self == .radial || self == .linear
    }

    /// Default feather (0…100) when a new mask of this kind is created.
    /// Edge-snapped masks default to 0 (crisp RGB-guided & GPU edge-preserved boundaries);
    /// gradients and brush keep smooth feathering. Users can still dial up Feather anytime.
    var defaultFeather: Double {
        switch self {
        case .select, .sky, .subject, .people, .foreground, .background, .depth: 0
        case .radial, .linear: 50
        case .brush: 20
        }
    }
}

/// A normalized 2D point in the upright, uncropped photo frame (top-left origin, 0…1).
struct MaskPoint: Codable, Equatable, Hashable {
    var x: Double
    var y: Double

    init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    init(_ p: CGPoint) {
        self.x = Double(p.x)
        self.y = Double(p.y)
    }

    var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

/// A linear gradient mask: 100% at `start` (and behind it), fading smoothly to 0% at `end`.
struct LinearMask: Codable, Equatable, Hashable {
    var start: MaskPoint = MaskPoint(x: 0.5, y: 0.14)
    var end: MaskPoint = MaskPoint(x: 0.5, y: 0.56)

    var center: MaskPoint {
        MaskPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
    }

    /// Weight 0…1 at normalized point `(x, y)` (top-left origin, aspect-corrected with `aspect = w/h`).
    func weight(at x: Double, y: Double, aspect: Double) -> Float {
        let ax = max(aspect, 0.01)
        let dx = (end.x - start.x) * ax
        let dy = end.y - start.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 1e-8 else { return 0.5 }
        let px = (x - start.x) * ax
        let py = y - start.y
        let t = min(max((px * dx + py * dy) / lenSq, 0), 1)
        return Float(1 - t * t * (3 - 2 * t))
    }
}

/// A radial spotlight/vignette mask: 100% inside the core, fading across `feather` (0…100) to the rim.
struct RadialMask: Codable, Equatable, Hashable {
    var center: MaskPoint = MaskPoint(x: 0.5, y: 0.5)
    /// Horizontal and vertical radii as fractions of photo width and height.
    var radiusX: Double = 0.28
    var radiusY: Double = 0.28
    /// Clockwise rotation in radians.
    var rotation: Double = 0
    /// Edge softness 0…100 (0 = sharp rim, 100 = fades all the way from the center).
    var feather: Double = 55

    /// Weight 0…1 at normalized point `(x, y)` (top-left origin).
    func weight(at x: Double, y: Double) -> Float {
        let rx = max(radiusX, 0.01)
        let ry = max(radiusY, 0.01)
        let dx = x - center.x
        let dy = y - center.y
        let cosA = cos(-rotation), sinA = sin(-rotation)
        let lx = (dx * cosA - dy * sinA) / rx
        let ly = (dx * sinA + dy * cosA) / ry
        let d = (lx * lx + ly * ly).squareRoot()
        let f = min(max(feather / 100, 0.02), 1)
        let inner = 1 - f
        if d <= inner { return 1 }
        if d >= 1 { return 0 }
        let t = (d - inner) / f
        return Float(1 - t * t * (3 - 2 * t))
    }
}

/// One hand-painted Add or Subtract stroke on a mask. Stored as normalized coordinates so
/// it stays tiny in JSON, supports Undo per stroke, and scales cleanly to 48 MP export.
struct MaskStroke: Codable, Equatable, Hashable, Identifiable {
    var id: UUID = UUID()
    /// false = Add to mask, true = Subtract from mask.
    var subtract: Bool = false
    /// Brush diameter as a fraction of the photo's long side (0.02…0.30).
    var size: Double = 0.09
    /// Softness of the brush edge (0…1).
    var feather: Double = 0.55
    /// Auto-Mask: sample color under each dab so painting loosely hugs real edges.
    var edgeAware: Bool = true
    var points: [MaskPoint]

    /// Simplifies a raw drag path so consecutive points are at least `minStep` apart
    /// (keeps JSON compact without changing visual stroke quality).
    static func simplified(_ raw: [MaskPoint], minStep: Double = 0.004) -> [MaskPoint] {
        guard raw.count > 2 else { return raw }
        var out: [MaskPoint] = [raw[0]]
        let stepSq = minStep * minStep
        for p in raw.dropFirst().dropLast() {
            let last = out[out.count - 1]
            let dx = p.x - last.x, dy = p.y - last.y
            if dx * dx + dy * dy >= stepSq { out.append(p) }
        }
        if let last = raw.last { out.append(last) }
        return out
    }
}

/// A depth-range mask (Lightroom-style Near ↔ Far focus slice), powered by Apple's embedded
/// ProRAW/Portrait depth map or on-device CoreML Depth Anything V2 Small.
/// In normalized depth (0 = farthest background / sky, 1 = closest foreground):
/// selects pixels within `[far…near]` with smooth falloff `falloff`.
struct DepthMask: Codable, Equatable, Hashable {
    /// Lower bound in normalized depth (0…100; 0 = infinity/sky, 100 = closest).
    var far: Double = 45
    /// Upper bound in normalized depth (0…100; 100 = closest foreground).
    var near: Double = 100
    /// Smooth falloff width at both ends of the depth band (0…50).
    var falloff: Double = 18

    /// Weight 0…1 for normalized pixel depth `d` (0 = far, 1 = near).
    func weight(at d: Float) -> Float {
        let lo = Float(min(far, near) / 100)
        let hi = Float(max(far, near) / 100)
        let f = max(0.02, Float(falloff / 100))
        let wLo: Float
        if lo <= 0.005 {
            wLo = 1
        } else if d <= lo - f {
            wLo = 0
        } else if d >= lo {
            wLo = 1
        } else {
            let t = (d - (lo - f)) / f
            wLo = t * t * (3 - 2 * t)
        }
        let wHi: Float
        if hi >= 0.995 {
            wHi = 1
        } else if d >= hi + f {
            wHi = 0
        } else if d <= hi {
            wHi = 1
        } else {
            let t = ((hi + f) - d) / f
            wHi = t * t * (3 - 2 * t)
        }
        return wLo * wHi
    }
}

/// Which segmentation backend powers interactive `Tap` and `Box` selections.
/// Stored in UserDefaults so the user can A/B test ML vs Apple Vision vs Classic Edge live.
enum MaskSelectBackend: String, Codable, CaseIterable, Identifiable {
    case auto
    case sam2
    case vision
    case classic

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: "Auto"
        case .sam2: "SAM 2 (ML)"
        case .vision: "Apple Vision"
        case .classic: "Classic Edge"
        }
    }

    var detail: String {
        switch self {
        case .auto: "Uses SAM 2.1 when installed, then Apple Vision instances, then edge-guided fill."
        case .sam2: "Meta SAM 2.1 Tiny on CoreML Neural Engine for semantic object & surface Tap/Box."
        case .vision: "Apple Vision person/object instance masks with edge-guided fallback."
        case .classic: "Fast OKLab edge-guided geodesic fill & texture match (zero ML)."
        }
    }
}

/// User-configurable toggles for testing Apple Vision, GPU Edge-Preserve Upsampling, and
/// on-device CoreML models (SAM 2.1 Tiny + Depth Anything V2 Small).
/// Which depth map source powers Focus Blur, Depth masks, and Depth edge barriers.
enum DepthSourcePreference: String, Codable, CaseIterable, Identifiable {
    case auto
    case iphone
    case ml

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: "Auto"
        case .iphone: "iPhone Depth"
        case .ml: "Depth AI"
        }
    }

    var detail: String {
        switch self {
        case .auto: "Uses the photo's embedded iPhone LiDAR / Portrait depth map when present, otherwise Depth Anything V2."
        case .iphone: "Uses only embedded iPhone LiDAR / Portrait depth maps (skips AI depth estimation)."
        case .ml: "Forces Depth Anything V2 CoreML even on photos that carry an embedded iPhone depth map."
        }
    }
}

struct MaskEngineOptions: Equatable {
    static let backendKey = "mask.selectBackend"
    static let samEnabledKey = "mask.ml.samEnabled"
    static let depthMLEnabledKey = "mask.ml.depthEnabled"
    static let depthPreferenceKey = "mask.depthPreference"
    static let gpuUpsampleKey = "mask.gpuEdgeUpsample"
    static let visionInstanceKey = "mask.visionPersonInstances"

    var selectBackend: MaskSelectBackend = .auto
    /// Allow SAM 2.1 Tiny (CoreML) when downloaded.
    var samEnabled: Bool = true
    /// Allow Depth Anything V2 Small (CoreML) for Depth masks & depth-edge barriers when downloaded.
    var depthMLEnabled: Bool = true
    /// Depth map priority: `.auto` prefers embedded iPhone hardware depth maps over ML.
    var depthPreference: DepthSourcePreference = .auto
    /// Use GPU `CIEdgePreserveUpsampleFilter` to snap 512 px masks to full-res edges.
    var gpuEdgeUpsample: Bool = true
    /// Use iOS 17 `VNGeneratePersonInstanceMaskRequest` + individual object instances.
    var visionInstances: Bool = true

    static func load(_ defaults: UserDefaults = .standard) -> MaskEngineOptions {
        var o = MaskEngineOptions()
        if let raw = defaults.string(forKey: backendKey), let b = MaskSelectBackend(rawValue: raw) {
            o.selectBackend = b
        }
        if defaults.object(forKey: samEnabledKey) != nil { o.samEnabled = defaults.bool(forKey: samEnabledKey) }
        if defaults.object(forKey: depthMLEnabledKey) != nil { o.depthMLEnabled = defaults.bool(forKey: depthMLEnabledKey) }
        if let raw = defaults.string(forKey: depthPreferenceKey), let p = DepthSourcePreference(rawValue: raw) {
            o.depthPreference = p
        }
        if defaults.object(forKey: gpuUpsampleKey) != nil { o.gpuEdgeUpsample = defaults.bool(forKey: gpuUpsampleKey) }
        if defaults.object(forKey: visionInstanceKey) != nil { o.visionInstances = defaults.bool(forKey: visionInstanceKey) }
        return o
    }

    func save(_ defaults: UserDefaults = .standard) {
        saveToDefaultsOnly(defaults)
        #if !APP_EXTENSION
        if defaults === UserDefaults.standard {
            PersistedSettingsStore.saveCurrent()
        }
        #endif
    }

    func saveToDefaultsOnly(_ defaults: UserDefaults = .standard) {
        defaults.set(selectBackend.rawValue, forKey: Self.backendKey)
        defaults.set(samEnabled, forKey: Self.samEnabledKey)
        defaults.set(depthMLEnabled, forKey: Self.depthMLEnabledKey)
        defaults.set(depthPreference.rawValue, forKey: Self.depthPreferenceKey)
        defaults.set(gpuEdgeUpsample, forKey: Self.gpuUpsampleKey)
        defaults.set(visionInstances, forKey: Self.visionInstanceKey)
    }

    /// True if SAM 2.1 should be used for Tap/Box when its compiled CoreML weights are present.
    var wantsSAM: Bool {
        samEnabled && (selectBackend == .auto || selectBackend == .sam2)
    }

    /// True if Vision instance snapping should be tried for Tap/Box.
    var wantsVisionSnap: Bool {
        visionInstances && (selectBackend == .auto || selectBackend == .vision)
    }
}

/// One interactive smart region selection (a tap on a wall/road or a quick swipe across
/// pillars). In connected mode (`matchSimilar == false`), grows an edge-guided geodesic
/// region from the touched pixels, stopping crisply at architectural/object boundaries.
/// In `matchSimilar == true` mode, matches surfaces with the same colour and local texture
/// across the whole photo (e.g. selecting all stone pillars from one tap).
struct MaskRegionTap: Codable, Equatable, Hashable, Identifiable {
    var id: UUID = UUID()
    /// Normalized points in the upright uncropped develop frame (1 point for tap, polyline for swipe).
    var points: [MaskPoint]
    /// false = Add region to mask, true = Subtract region from mask.
    var subtract: Bool = false
    /// How broadly the selection grows across shading/texture (5…100; 50 = balanced default).
    var tolerance: Double = 50
    /// false = connected surface only; true = all matching colour/texture surfaces in the photo.
    var matchSimilar: Bool = false
}

/// One rough Box or freehand Lasso drawn by the user, automatically tightened inward or
/// grown outward onto real photo edges via Dual-Geodesic foreground/background competition.
struct MaskShapeSnap: Codable, Equatable, Hashable, Identifiable {
    enum Form: String, Codable, Equatable, Hashable {
        /// Axis-aligned rectangle defined by two opposite corners (`points[0]`, `points[1]`).
        case box
        /// Closed freehand polygon defined by `points`.
        case lasso
    }

    var id: UUID = UUID()
    var form: Form
    /// Normalized points in the upright uncropped develop (`base`) frame (top-left origin 0…1).
    var points: [MaskPoint]
    /// false = Add snapped object to mask, true = Subtract snapped object from mask.
    var subtract: Bool = false
    /// -100 (tighten strongly) … 0 (auto smart snap) … +100 (grow outward generously).
    var expand: Double = 0
    /// true = snap to photo edges (GrabCut-style tighten/grow); false = keep exact drawn shape.
    var smartSnap: Bool = true
}

/// Local lighting, curve, color and detail edits applied through a single mask.
struct MaskAdjustments: Codable, Equatable, Hashable {
    /// Stored 50 per stop (±150 = ±3.0 stops), matching `EditRecipe.exposure`.
    var exposure: Double = 0
    /// -100…100
    var highlights: Double = 0
    /// -100…100
    var shadows: Double = 0
    /// -100…100 (+ deepens darkest tones toward pure rich black, − gently lifts blacks).
    var blackPoint: Double? = nil
    /// -100…100
    var contrast: Double = 0
    /// -100…100 (cooler to warmer)
    var warmth: Double = 0
    /// -100…100 (green to magenta)
    var tint: Double = 0
    /// -100…100
    var saturation: Double = 0
    /// -100…100
    var structure: Double = 0
    /// -100…100
    var dehaze: Double = 0
    /// Optical lens blur (0…100; 0/nil = sharp) applied inside this mask.
    var blur: Double? = nil

    // Per-mask Lightroom-style Tone Curve (parametric + RGB / R / G / B point curves).
    // Optional so untouched masks stay compact and existing saved recipes decode seamlessly.
    var curveHighlights: Double? = nil
    var curveLights: Double? = nil
    var curveDarks: Double? = nil
    var curveShadows: Double? = nil
    var pointCurveRGB: [CurvePoint]? = nil
    var pointCurveR: [CurvePoint]? = nil
    var pointCurveG: [CurvePoint]? = nil
    var pointCurveB: [CurvePoint]? = nil

    var blackPointValue: Double {
        get { blackPoint ?? 0 }
        set { blackPoint = newValue == 0 ? nil : newValue }
    }
    var blurValue: Double {
        get { blur ?? 0 }
        set { blur = newValue <= 0 ? nil : min(newValue, 100) }
    }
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

    var hasAnyCurve: Bool { hasAnyPointCurve || hasParametricCurve }

    var gradeParams: ExtraGrades.GradeParams {
        ExtraGrades.GradeParams(
            curve: [curveHighlightsValue, curveLightsValue, curveDarksValue, curveShadowsValue].map { $0 / 100 },
            tints: [210, 0, 30, 0, 45, 0],
            pointRGB: ToneCurveMath.isIdentity(pointCurveRGB) ? nil : pointCurveRGB,
            pointR: ToneCurveMath.isIdentity(pointCurveR) ? nil : pointCurveR,
            pointG: ToneCurveMath.isIdentity(pointCurveG) ? nil : pointCurveG,
            pointB: ToneCurveMath.isIdentity(pointCurveB) ? nil : pointCurveB)
    }

    var isIdentity: Bool {
        exposure == 0 && highlights == 0 && shadows == 0 && blackPointValue == 0 && contrast == 0
            && warmth == 0 && tint == 0 && saturation == 0 && structure == 0 && dehaze == 0
            && blurValue == 0 && !hasAnyCurve
    }

    /// Adjustments that act on linear scene light before the film stock renders.
    var hasPreFilmChanges: Bool {
        exposure != 0 || highlights != 0 || shadows != 0 || blackPointValue != 0 || warmth != 0 || tint != 0
    }

    /// Adjustments applied after the film stock (or all adjustments on Original).
    var hasPostFilmChanges: Bool {
        contrast != 0 || saturation != 0 || structure != 0 || dehaze != 0 || blurValue > 0 || hasAnyCurve
    }

    /// True if this mask darkens bright areas, so film RAWs keep highlight recovery headroom.
    var darkensHighlights: Bool {
        exposure < 0 || highlights < 0
    }
}

/// One non-destructive local adjustment mask layer in `EditRecipe`.
struct EditMask: Codable, Equatable, Hashable, Identifiable {
    var id: UUID = UUID()
    var kind: MaskKind
    var name: String
    var enabled: Bool = true
    var inverted: Bool = false
    /// Edge feathering 0…100 (for AI, Select and brush masks; radial uses `radial.feather`).
    var feather: Double = 20
    var linear: LinearMask? = nil
    var radial: RadialMask? = nil
    var depth: DepthMask? = nil
    /// Foreground depth reach override (5…100; nil = 50 Auto Otsu split).
    var foregroundRange: Double? = nil
    /// Interactive smart region selections (tap-to-select / swipe-to-select, nil when empty).
    var regions: [MaskRegionTap]? = nil
    /// Rough Box or freehand Lasso shapes snapped to real photo edges (nil when empty).
    var shapes: [MaskShapeSnap]? = nil
    /// Add/Subtract brush refinement strokes (nil when empty).
    var strokes: [MaskStroke]? = nil
    var adjustments: MaskAdjustments = MaskAdjustments()

    /// Hashable cache key covering only the mask's shape (not its lighting sliders),
    /// so dragging sliders never re-rasterizes the mask.
    struct ShapeKey: Hashable {
        let id: UUID
        let kind: MaskKind
        let inverted: Bool
        let feather: Double
        let linear: LinearMask?
        let radial: RadialMask?
        let depth: DepthMask?
        let foregroundRange: Double?
        let regions: [MaskRegionTap]?
        let shapes: [MaskShapeSnap]?
        let strokes: [MaskStroke]?
    }

    var shapeKey: ShapeKey {
        ShapeKey(id: id, kind: kind, inverted: inverted, feather: feather,
                 linear: linear, radial: radial, depth: depth, foregroundRange: foregroundRange,
                 regions: regions, shapes: shapes, strokes: strokes)
    }

    var foregroundRangeValue: Double {
        get { foregroundRange ?? 50 }
        set { foregroundRange = abs(newValue - 50) < 0.5 ? nil : min(max(newValue, 5), 100) }
    }

    var regionList: [MaskRegionTap] {
        get { regions ?? [] }
        set { regions = newValue.isEmpty ? nil : newValue }
    }

    var shapeList: [MaskShapeSnap] {
        get { shapes ?? [] }
        set { shapes = newValue.isEmpty ? nil : newValue }
    }

    var strokeList: [MaskStroke] {
        get { strokes ?? [] }
        set { strokes = newValue.isEmpty ? nil : newValue }
    }

    var hasRefinements: Bool {
        !(strokes?.isEmpty ?? true) || !(regions?.isEmpty ?? true) || !(shapes?.isEmpty ?? true)
    }
    var hasStrokes: Bool { !(strokes?.isEmpty ?? true) }

    var hasEdgeAwareStrokes: Bool {
        strokes?.contains(where: \.edgeAware) ?? false
    }

    /// Whether this mask actually affects the rendered image.
    var isActive: Bool {
        enabled && !adjustments.isIdentity
    }

    /// Saved masks made decodable by today's `EditMask`, for `EditRecipe.decodeSaved`: each
    /// one's missing keys (including inside `adjustments` and its shape) come from a fresh
    /// mask of its kind. A mask that still can't be read, such as a kind from a newer
    /// version, is left out on its own instead of failing the whole recipe.
    static func tolerant(_ saved: [[String: Any]]) -> [[String: Any]] {
        saved.compactMap { mask in
            guard let raw = mask["kind"] as? String, let kind = MaskKind(rawValue: raw),
                  let defaults = TolerantJSON.object(EditMask.make(kind, existing: [])) else { return nil }
            let merged = TolerantJSON.merging(mask, over: defaults)
            guard let data = try? JSONSerialization.data(withJSONObject: merged),
                  (try? JSONDecoder().decode(EditMask.self, from: data)) != nil else { return nil }
            return merged
        }
    }

    /// Creates a new mask with sensible defaults and a unique name among `existing`.
    static func make(_ kind: MaskKind, existing: [EditMask],
                     defaultCenter: MaskPoint = MaskPoint(x: 0.5, y: 0.5),
                     defaultLinear: LinearMask? = nil) -> EditMask {
        let sameCount = existing.filter { $0.kind == kind }.count
        let name = sameCount == 0 ? kind.label : "\(kind.label) \(sameCount + 1)"
        var mask = EditMask(kind: kind, name: name, feather: kind.defaultFeather)
        switch kind {
        case .linear:
            mask.linear = defaultLinear ?? LinearMask()
        case .radial:
            mask.radial = RadialMask(center: defaultCenter)
        case .depth:
            mask.depth = DepthMask()
        default:
            break
        }
        return mask
    }
}

/// Category tabs inside the Mask editor panel.
enum MaskAdjustmentGroup: String, CaseIterable, Identifiable {
    case light, curve, color, detail
    var id: String { rawValue }
    var label: String {
        switch self {
        case .light: "Light"
        case .curve: "Curve"
        case .color: "Color"
        case .detail: "Detail"
        }
    }
}

/// Which interactive refinement tool is active in Refine mode:
/// - `smart`: tap/swipe surface region selection
/// - `box`: drag a rough rectangle; tightens inward or grows outward to fit the object/surface
/// - `lasso`: draw any rough shape (e.g. an arch); auto-closes and snaps to real photo edges
/// - `brush`: manual edge-aware painting
enum MaskRefineTool: String, CaseIterable, Identifiable {
    case smart, box, lasso, brush
    var id: String { rawValue }
    var label: String {
        switch self {
        case .smart: "Tap"
        case .box: "Box"
        case .lasso: "Lasso"
        case .brush: "Brush"
        }
    }
    var symbol: String {
        switch self {
        case .smart: "wand.and.stars"
        case .box: "rectangle.dashed"
        case .lasso: "lasso"
        case .brush: "paintbrush.pointed"
        }
    }
}

/// Pure coordinate transforms between the displayed (oriented + cropped) normalized frame and
/// the upright uncropped develop (`base`) normalized frame, both top-left origin 0…1.
enum MaskCoordinates {
    /// Maps a point in the upright uncropped develop (`base`, top-left 0…1) to the oriented,
    /// straightened, cropped frame shown on the canvas (top-left 0…1).
    static func baseToFramed(_ p: MaskPoint, recipe r: EditRecipe, baseAspect: Double) -> MaskPoint {
        var x = p.x
        var y = p.y
        let aspect = max(baseAspect, 0.01)

        // 1. Quarter turns (clockwise in y-down space matches CIImage .right / .down / .left).
        let turns = ((r.quarterTurns % 4) + 4) % 4
        switch turns {
        case 1: (x, y) = (1 - y, x)
        case 2: (x, y) = (1 - x, 1 - y)
        case 3: (x, y) = (y, 1 - x)
        default: break
        }

        // 2. Horizontal flip (.upMirrored).
        if r.flipped { x = 1 - x }

        // 3. Straighten (clockwise around center with auto-fill scale, matching EditPipeline.orient).
        let orientedAspect = (turns % 2 == 1) ? (1 / aspect) : aspect
        if r.straighten != 0 {
            let a = abs(r.straighten) * .pi / 180
            let s = max((orientedAspect * cos(a) + sin(a)) / orientedAspect,
                        orientedAspect * sin(a) + cos(a))
            let rad = r.straighten * .pi / 180
            let dx = (x - 0.5) * orientedAspect
            let dy = y - 0.5
            let rx = (dx * cos(rad) - dy * sin(rad)) * s
            let ry = (dx * sin(rad) + dy * cos(rad)) * s
            x = rx / orientedAspect + 0.5
            y = ry + 0.5
        }

        // 4. Crop (normalized top-left rect in the oriented frame).
        let c = r.crop
        if c.width > 1e-6, c.height > 1e-6 {
            x = (x - Double(c.minX)) / Double(c.width)
            y = (y - Double(c.minY)) / Double(c.height)
        }
        return MaskPoint(x: x, y: y)
    }

    /// Inverse of `baseToFramed`: maps a touch point in the displayed framed photo (top-left 0…1)
    /// back into the upright uncropped develop (`base`, top-left 0…1).
    static func framedToBase(_ p: MaskPoint, recipe r: EditRecipe, baseAspect: Double) -> MaskPoint {
        let aspect = max(baseAspect, 0.01)
        let turns = ((r.quarterTurns % 4) + 4) % 4
        let orientedAspect = (turns % 2 == 1) ? (1 / aspect) : aspect

        // 1. Undo crop.
        let c = r.crop
        var x = Double(c.minX) + p.x * Double(c.width)
        var y = Double(c.minY) + p.y * Double(c.height)

        // 2. Undo straighten.
        if r.straighten != 0 {
            let a = abs(r.straighten) * .pi / 180
            let s = max((orientedAspect * cos(a) + sin(a)) / orientedAspect,
                        orientedAspect * sin(a) + cos(a))
            let rad = -r.straighten * .pi / 180
            let dx = (x - 0.5) * orientedAspect
            let dy = y - 0.5
            let rx = (dx * cos(rad) - dy * sin(rad)) / s
            let ry = (dx * sin(rad) + dy * cos(rad)) / s
            x = rx / orientedAspect + 0.5
            y = ry + 0.5
        }

        // 3. Undo flip.
        if r.flipped { x = 1 - x }

        // 4. Undo quarter turns.
        switch turns {
        case 1: (x, y) = (y, 1 - x)
        case 2: (x, y) = (1 - x, 1 - y)
        case 3: (x, y) = (1 - y, x)
        default: break
        }
        return MaskPoint(x: x, y: y)
    }

    /// Maps a SwiftUI/UIKit view point inside `viewSize` (given the displayed photo's aspect
    /// `framedAspect` and `MetalImageView`'s current `zoom`) to normalized framed image coords (0…1).
    static func viewToFramed(_ point: CGPoint, viewSize: CGSize, framedAspect: Double,
                             zoom: ZoomState) -> MaskPoint? {
        guard viewSize.width > 1, viewSize.height > 1, framedAspect > 0.01 else { return nil }
        let rect = displayedRect(viewSize: viewSize, framedAspect: framedAspect, zoom: zoom)
        guard rect.width > 1, rect.height > 1 else { return nil }
        return MaskPoint(x: Double((point.x - rect.minX) / rect.width),
                         y: Double((point.y - rect.minY) / rect.height))
    }

    /// Inverse of `viewToFramed`: maps a normalized framed coordinate (0…1) to view points.
    static func framedToView(_ p: MaskPoint, viewSize: CGSize, framedAspect: Double,
                             zoom: ZoomState) -> CGPoint {
        let rect = displayedRect(viewSize: viewSize, framedAspect: framedAspect, zoom: zoom)
        return CGPoint(x: rect.minX + CGFloat(p.x) * rect.width,
                       y: rect.minY + CGFloat(p.y) * rect.height)
    }

    /// Where `MetalImageView` currently draws the framed photo in view points (top-left origin).
    static func displayedRect(viewSize: CGSize, framedAspect: Double, zoom: ZoomState) -> CGRect {
        let vw = viewSize.width, vh = viewSize.height
        guard vw > 0, vh > 0, framedAspect > 0.01 else { return .zero }
        let viewAspect = Double(vw / vh)
        let fitW: CGFloat, fitH: CGFloat
        if framedAspect > viewAspect {
            fitW = vw
            fitH = vw / CGFloat(framedAspect)
        } else {
            fitH = vh
            fitW = vh * CGFloat(framedAspect)
        }
        let w = fitW * zoom.scale
        let h = fitH * zoom.scale
        let x = vw / 2 + zoom.offset.width - w / 2
        let y = vh / 2 + zoom.offset.height - h / 2
        return CGRect(x: x, y: y, width: w, height: h)
    }
}
