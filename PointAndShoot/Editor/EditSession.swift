import CoreImage
import ImageIO
import Observation
import UIKit
import Vision

enum EditError: LocalizedError {
    case couldNotLoad, couldNotRender
    var errorDescription: String? {
        switch self {
        case .couldNotLoad: "Couldn't open this photo."
        case .couldNotRender: "Couldn't render the edit."
        }
    }
}

/// Edits one shot's grade. Main-actor isolated; heavy work stays in explicit
/// `Task.detached` blocks. Saving writes the grade to the app's library (instant,
/// non-destructive: the RAW is never touched); exporting renders it into Photos.
@MainActor
@Observable
final class EditSession {
    let shot: Shot
    let store: ShotStore

    var recipe = EditRecipe() {
        didSet {
            // Every change goes through here (a look picked, a paste, undo, a reset), so the
            // film develop's exposure is settled for this photo's RAW in one place: the
            // preview always renders exactly what Save will store. (Picking a look leaves it
            // nil; rendered as nil, the preview came out ~2 stops darker than the save.)
            let settled = recipe.withFilmDevelopExposure(for: shot)
            if settled != recipe { recipe = settled }
            if recipe.usesAppleToneMap { loadAppleToneMap() }
            if recipe.usesPeopleMasks { loadPeopleMasks() }
            if recipe.usesMaskAssets { ensureMaskAssets() }
            if recipe != oldValue {
                recipeRevision &+= 1
                // The crop tool draws the photo before crop and straighten and places it
                // itself, so its bitmap survives every crop gesture.
                if Self.cropBase(recipe) != Self.cropBase(oldValue) { cropBaseRevision &+= 1 }
                if wantsHistogram { scheduleHistogram() }
            }
        }
    }
    /// Bumped on every change to the grade: the canvas re-renders its zoom bitmap then.
    @ObservationIgnored private(set) var recipeRevision = 0
    /// Bumped when mask overlay visibility or a live brush stroke changes (never alters recipe).
    private(set) var overlayRevision = 0
    /// Bumped when what the crop tool draws changes (anything but crop and straighten).
    @ObservationIgnored private(set) var cropBaseRevision = 0
    /// The recipe as it was when opened (or last saved) — for "discard changes?".
    private(set) var savedRecipe = EditRecipe()
    /// Quick screen-size image shown instantly while the real source decodes.
    private(set) var placeholder: CIImage?
    private(set) var isLoading = true
    private(set) var hasRAW = false
    private(set) var isSaving = false
    private(set) var lookThumbnails: [String: UIImage] = [:]
    /// Live histogram of the edited photo (for the Tone Curve backdrop and optional overlay).
    private(set) var histogram = Histogram()
    /// True while either the Tone Curve tab or the editor's histogram overlay is visible.
    @ObservationIgnored var wantsHistogram = false {
        didSet {
            if wantsHistogram && !oldValue && !isLoading { scheduleHistogram(immediate: true) }
        }
    }
    @ObservationIgnored private var histogramTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailTask: Task<Void, Never>?
    @ObservationIgnored private var framedMaskObserver: NSObjectProtocol?
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?
    @ObservationIgnored private var histogramGeneration = 0
    nonisolated private static let histogramContext = CIContext(mtlDevice: EditPipeline.device, options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .cacheIntermediates: false,
        .name: "editor.histogram",
    ])
    /// Dedicated GPU context for look strip thumbnails so they never contend with the live editor canvas.
    nonisolated private static let thumbnailContext = CIContext(
        mtlCommandQueue: EditPipeline.device.makeCommandQueue() ?? EditPipeline.queue,
        options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .cacheIntermediates: false,
            .name: "editor.thumbnails",
        ])
    var errorMessage: String?
    /// The shot was moved to the trash while it was open.
    var assetDeleted = false

    /// Downsampled processed source (the camera's preview of a RAW shot, or a processed
    /// original): the compare image, and the source when there's no decodable RAW.
    @ObservationIgnored private var previewBase: CIImage?
    @ObservationIgnored private var previewRAW: CIRAWFilter?
    @ObservationIgnored private var rawDefaults = RAWDefaults()
    @ObservationIgnored private var previewMaxPixels: CGFloat = 2048
    /// Size of the (upright, uncropped) preview source.
    @ObservationIgnored private var sourceSize: CGSize = .zero
    /// Sharper sources for zooming in (`loadDetail`), used while `zoomedIn`.
    @ObservationIgnored private var detailBase: CIImage?
    @ObservationIgnored private var detailRAW: CIRAWFilter?
    @ObservationIgnored private var detailLoading = false
    private(set) var detailReady = false
    /// The canvas is zoomed in: render from the detail source once it's loaded.
    var zoomedIn = false
    /// Apple Tone's gain map for this RAW (`AppleToneMap`), loaded off the main thread the
    /// first time the slider is above 0. Until it arrives the preview renders without it.
    private(set) var appleToneMap: CIImage?
    @ObservationIgnored private var appleToneMapRequested = false
    /// People and Foreground's masks (`PeopleMask`), found by Vision off the main thread the
    /// first time either slider moves. Until they arrive People renders nothing and Foreground
    /// uses the sky alone.
    private(set) var peopleMasks: PeopleMask.Images?
    @ObservationIgnored private var peopleMasksRequested = false
    /// Smart mask assets (ProRAW mattes + Vision subject/people + 512 px RGB/luma guide).
    private(set) var maskAssets: MaskEngine.Assets?
    private(set) var isLoadingMaskAssets = false
    /// True while SAM 2.1 Tiny is encoding the current shot's 1024×1024 embedding off the main thread.
    private(set) var isPreparingSAM = false
    @ObservationIgnored private var maskAssetsRequested = false
    @ObservationIgnored private var maskAssetsTask: Task<Void, Never>?
    @ObservationIgnored private var samPrewarmTask: Task<Void, Never>?
    @ObservationIgnored private var maskAssetsGeneration = 0
    /// Which mask currently draws the darkroom red overlay on the canvas (nil = off).
    var maskOverlayID: UUID? = nil {
        didSet { if maskOverlayID != oldValue { overlayRevision &+= 1 } }
    }
    /// In-flight brush stroke while a finger is dragging (rendered live, committed on lift).
    var liveMaskStroke: MaskStroke? = nil {
        didSet { if liveMaskStroke != oldValue { overlayRevision &+= 1 } }
    }
    /// In-flight Smart Select swipe while a finger is dragging across pillars/regions.
    var liveMaskRegion: MaskRegionTap? = nil {
        didSet { if liveMaskRegion != oldValue { overlayRevision &+= 1 } }
    }
    /// Editor-only Color Mixer Isolate preview: desaturates everything outside this band or point.
    var mixerIsolate: ColorMixer.IsolateTarget? = nil {
        didSet { if mixerIsolate != oldValue { overlayRevision &+= 1 } }
    }
    /// Editor-only Focus Map amber visualizer overlay (sharp focal plane clear, bokeh amber).
    var showFocusMap = false {
        didSet { if showFocusMap != oldValue { overlayRevision &+= 1 } }
    }
    /// Cached 256 px pre-mixer sRGB buffer for 120 fps eyedropper sampling without GPU stalls.
    @ObservationIgnored private var mixerSampleCache: (key: EditRecipe, buffer: ColorMixer.SampleBuffer)?
    @ObservationIgnored private var mixerSampleTask: Task<Void, Never>?
    @ObservationIgnored private var mixerSampleGeneration = 0
    private var useDetail: Bool { zoomedIn && detailReady }
    /// Changes when the preview switches between fit and zoomed-in detail source.
    var detailSourceKey: Int { (useDetail ? 2 : 0) + (isLoading ? 1 : 0) }

    private struct PreviewCacheKey: Equatable {
        enum Kind { case edited, cropBase, untouched }
        let kind: Kind
        let revision: Int
        let overlayRevision: Int
        let detail: Bool
    }
    /// Caches the constructed CIImage graph so unrelated SwiftUI body updates (tab switches,
    /// menu opens, histogram updates) don't re-configure CIRAWFilter or rebuild the graph.
    @ObservationIgnored private var previewGraphCache: (key: PreviewCacheKey, image: CIImage)?
    /// Caches the developed `CIRAWFilter` output across look switches and post-RAW slider drags
    /// whose RAW develop parameters didn't change (avoids re-running 70–200 ms Apple LTM).
    @ObservationIgnored private var cachedRAWDevelop: (key: EditPipeline.RAWDevelopKey, image: CIImage, appleToneOff: CIImage?, filmNeutral: CIImage?)?

    @ObservationIgnored private let customInitialRecipe: EditRecipe?
    @ObservationIgnored private let onCommit: ((EditRecipe) -> Bool)?

    init(shot: Shot, store: ShotStore, initialRecipe: EditRecipe? = nil,
         onCommit: ((EditRecipe) -> Bool)? = nil) {
        self.shot = shot
        self.store = store
        self.customInitialRecipe = initialRecipe
        self.onCommit = onCommit
        let initial = initialRecipe ?? store.recipe(for: shot.id)
        self.savedRecipe = initial
        self.recipe = initial
    }

    /// True when editing an alternate version or temporary batch draft rather than the shot's Main grade.
    var isCustomTarget: Bool { onCommit != nil }

    private var dir: URL { store.dir(shot.id) }
    /// A RAW shot always develops from its RAW (its only processed image is the camera's
    /// small preview).
    var developsFromRAW: Bool { hasRAW }
    var hasChanges: Bool { !isLoading && recipe != savedRecipe }

    /// A fresh grade keeping the RAW develop settled for this shot.
    private static func blank(_ r: EditRecipe) -> EditRecipe {
        var b = EditRecipe()
        b.useRAW = r.useRAW
        b.rawInitialized = r.rawInitialized
        b.rawNoiseReduction = r.rawNoiseReduction
        b.rawLocalTone = r.rawLocalTone
        b.rawBoost = r.rawBoost
        // Matched to the viewfinder at capture and never recomputed: keep it, or a film look
        // picked again later would come out darker than the viewfinder showed.
        b.rawFilmExposure = r.rawFilmExposure
        return b
    }

    // MARK: Loading

    func load(maxPixels: CGFloat) async {
        previewMaxPixels = maxPixels
        if let image = await store.image(shot, .preview) {
            placeholder = CIImage(image: image, options: [.applyOrientationProperty: true])
        }
        let shot = self.shot
        let dir = self.dir
        let loadStart = Date()
        var loaded = customInitialRecipe ?? store.recipe(for: shot.id)

        // Decode fallback preview and open the 25–75 MB DNG in parallel off the main thread.
        async let baseTask: CIImage? = Task.detached(priority: .userInitiated) {
            let url = shot.isRAW ? dir.appendingPathComponent("capture.jpg") : ShotRenderer.originalURL(for: shot, in: dir)
            return Self.decodeSource(url, maxPixels: maxPixels)
        }.value
        async let rawTask: RAWBox? = Task.detached(priority: .userInitiated) { () -> RAWBox? in
            guard let raw = ShotRenderer.rawFilter(shot, in: dir) else { return nil }
            let native = raw.nativeSize
            raw.scaleFactor = Float(min(1, maxPixels / max(native.width, native.height, 1)))
            return RAWBox(raw: raw, defaults: EditPipeline.readDefaults(raw, shadowBiasStops: shot.shadowBiasStops ?? 0),
                          size: raw.outputImage?.extent.size ?? .zero)
        }.value
        let (base, opened) = await (baseTask, rawTask)
        previewBase = base
        if let opened {
            let raw = opened.raw
            rawDefaults = opened.defaults
            previewRAW = raw
            hasRAW = true
            if !loaded.rawInitialized {
                loaded.rawNoiseReduction = Double(rawDefaults.noiseReduction * 100)
                loaded.rawLocalTone = Double(rawDefaults.localTone * 100)
                loaded.rawBoost = Double(rawDefaults.boost * 100)
                loaded.rawInitialized = true
            }
        } else {
            loaded.useRAW = false
        }
        sourceSize = opened?.size ?? previewBase?.extent.size ?? .zero
        guard previewRAW != nil || previewBase != nil else {
            errorMessage = EditError.couldNotLoad.localizedDescription
            Diag.error(.editor, "couldn't load \(shot.id.uuidString.prefix(8)) for editing")
            previewGraphCache = nil
        isLoading = false
            return
        }

        savedRecipe = loaded
        // A film photo from before film looks had a develop exposure (shot before
        // 2026-11-14) developed its RAW ~1.9 EV dark. Develop it like every film photo now,
        // from the RAW at the fixed exposure; it opens as an unsaved change, so Save keeps it.
        recipe = loaded.withFilmDevelopExposure(for: shot)
        if recipe.usesAppleToneMap { loadAppleToneMap() }
        if recipe.usesPeopleMasks { loadPeopleMasks() }
        if recipe.usesMaskAssets { ensureMaskAssets() }
        Diag.log(.editor, "editor open \(shot.id.uuidString.prefix(8)) (\(shot.kind.rawValue)\(hasRAW ? "" : ", no RAW"), \(Int(Date().timeIntervalSince(loadStart) * 1000)) ms): "
                 + recipe.developSummary + (recipe != loaded ? " (settled from: \(loaded.developSummary))" : ""))
        previewGraphCache = nil
        cachedRAWDevelop = nil
        isLoading = false
        installFramedMaskObserver()
        installMemoryWarningObserver()
        if wantsHistogram { scheduleHistogram(immediate: true) }
        thumbnailTask?.cancel()
        thumbnailTask = Task { await renderLookThumbnails() }
    }

    private func installFramedMaskObserver() {
        guard framedMaskObserver == nil else { return }
        let targetID = shot.id.uuidString
        framedMaskObserver = NotificationCenter.default.addObserver(
            forName: MaskEngine.framedMaskDidBakeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let cid = note.userInfo?["cacheID"] as? String, cid == targetID else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isLoading else { return }
                self.previewGraphCache = nil
                self.overlayRevision &+= 1
            }
        }
    }

    private func installMemoryWarningObserver() {
        guard memoryWarningObserver == nil else { return }
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cachedRAWDevelop = nil
                self.previewGraphCache = nil
                LensBlur.clearCache()
                if !self.zoomedIn {
                    self.detailRAW = nil
                    self.detailBase = nil
                    self.detailReady = false
                }
            }
        }
    }

    /// Computes the edited photo's histogram off the main thread on a dedicated CIContext
    /// (debounced during rapid drags so slider/curve responsiveness stays at 60 fps, and
    /// building the CIImage graph only *after* the debounce expires so dragged frames never
    /// configure CIRAWFilter twice on the main thread).
    func scheduleHistogram(immediate: Bool = false) {
        histogramTask?.cancel()
        guard !isLoading else { return }
        histogramGeneration &+= 1
        let gen = histogramGeneration
        histogramTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
            }
            guard !isLoading, let edited = editedPreview(includeOverlay: false) else { return }
            let box = CIImageBox(image: edited)
            let h = await Task.detached(priority: .utility) { () -> Histogram in
                Histogram.compute(from: box.image, context: Self.histogramContext,
                                  colorSpace: EditPipeline.displayColorSpace, bins: 64, maxSide: 144)
            }.value
            guard !Task.isCancelled, self.histogramGeneration == gen else { return }
            self.histogram = h
        }
    }

    /// The photo, downsampled to `maxPixels` on its long side and baked into memory once so
    /// every edit starts from pixels, not a decode.
    nonisolated private static func decodeSource(_ url: URL, maxPixels: CGFloat) -> CIImage? {
        guard let full = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
        let scale = min(1, maxPixels / max(full.extent.width, full.extent.height))
        let scaled = full.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0,
        ])
        guard let cg = EditPipeline.context.createCGImage(scaled, from: scaled.extent, format: .RGBA8,
                                                          colorSpace: EditPipeline.displayColorSpace) else { return nil }
        return CIImage(cgImage: cg)
    }

    // MARK: Detail (zoomed in)

    /// The long side of the sharper source used while zoomed in (12 MP photos at full size).
    static let detailMaxPixels: CGFloat = 4096

    /// Loads the sharper source for zooming in: the RAW at (up to) full size. The
    /// screen-size preview stays in use at fit, where it's much cheaper per slider step.
    func loadDetail() async {
        guard !detailLoading, !detailReady, !isLoading else { return }
        detailLoading = true
        defer { detailLoading = false }
        let started = Date()
        let maxPixels = Self.detailMaxPixels
        let shot = self.shot
        let dir = self.dir
        detailRAW = await Task.detached(priority: .userInitiated) { () -> RAWBox? in
            guard let raw = ShotRenderer.rawFilter(shot, in: dir) else { return nil }
            let native = raw.nativeSize
            raw.scaleFactor = Float(min(1, maxPixels / max(native.width, native.height, 1)))
            return RAWBox(raw: raw, defaults: RAWDefaults(), size: .zero)
        }.value?.raw
        if !shot.isRAW || detailRAW == nil {
            let url = shot.isRAW ? dir.appendingPathComponent("capture.jpg") : ShotRenderer.originalURL(for: shot, in: dir)
            detailBase = await Task.detached(priority: .userInitiated) {
                Self.decodeSource(url, maxPixels: maxPixels)
            }.value
        }
        guard detailRAW != nil || detailBase != nil else {
            Diag.error(.editor, "couldn't load the zoomed-in source for \(shot.id.uuidString.prefix(8))")
            return
        }
        detailReady = true
        Diag.log(.editor, "zoom source in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
    }

    /// Frees the 4096 px zoomed-in RAW filter and baked detail texture once back at fit zoom.
    func releaseDetailResources() {
        guard !zoomedIn else { return }
        if cachedRAWDevelop?.key.detail == true { cachedRAWDevelop = nil }
        previewGraphCache = nil
        detailRAW = nil
        detailBase = nil
        detailReady = false
        EditPipeline.context.clearCaches()
    }

    /// The photo's native pixel size (for how far the canvas can zoom).
    var pixelSize: CGSize { CGSize(width: shot.pixelWidth ?? 4032, height: shot.pixelHeight ?? 3024) }

    // MARK: Rendering

    /// The grade without its crop and straighten, so neither changes the image.
    private static func cropBase(_ r: EditRecipe) -> EditRecipe {
        var b = r
        b.crop = CropGeometry.full
        b.straighten = 0
        return b
    }

    /// What the crop tool draws: the graded photo turned and flipped, before straighten and
    /// crop (the canvas rotates, scales and moves it itself, so gestures never re-render).
    func cropBasePreview() -> CIImage? {
        let key = PreviewCacheKey(kind: .cropBase, revision: cropBaseRevision, overlayRevision: 0, detail: useDetail)
        if let cached = previewGraphCache, cached.key == key { return cached.image }
        // Not the placeholder: it's the saved preview, already cropped.
        guard let source = sourcePreview() else { return nil }
        let out = EditPipeline.apply(Self.cropBase(recipe), to: source.image, developedFromRAW: developsFromRAW, applyCrop: false,
                                     appleTone: appleToneMap, people: peopleMasks, appleToneOff: source.appleToneOff,
                                     filmNeutral: source.filmNeutral,
                                     maskAssets: maskAssets, maskCacheID: shot.id.uuidString)
        previewGraphCache = (key, out)
        return out
    }

    /// The angle (degrees, clockwise, like `straighten`) that levels the horizon Vision finds
    /// in the photo as turned and flipped now, or nil when there's none to find.
    func detectHorizon() async -> Double? {
        guard let base = previewBase else { return nil }
        var r = EditRecipe()
        r.quarterTurns = recipe.quarterTurns
        r.flipped = recipe.flipped
        let oriented = EditPipeline.orient(base, recipe: r)
        return await Task.detached(priority: .utility) { () -> Double? in
            let e = oriented.extent
            let s = min(1, 768 / max(e.width, e.height, 1))
            let small = oriented.transformed(by: CGAffineTransform(scaleX: s, y: s))
            guard let cg = EditPipeline.context.createCGImage(small, from: small.extent) else { return nil }
            let request = VNDetectHorizonRequest()
            do {
                try VNImageRequestHandler(cgImage: cg, orientation: .up).perform([request])
            } catch {
                Diag.error(.editor, "horizon detection failed", error)
                return nil
            }
            guard let horizon = request.results?.first else { return nil }
            // Vision's angle is counter-clockwise in its y-up space: a horizon rising to the
            // right. Leveling it turns the photo clockwise by as much.
            let degrees = Double(horizon.angle) * 180 / .pi
            guard degrees.isFinite, abs(degrees) <= 45 else { return nil }
            return degrees
        }.value
    }

    /// The photo with nothing done to it, for press-and-hold compare: no look, every slider
    /// at zero, no crop or rotation, and the RAW developed with the camera's own settings
    /// (the owner: "hold press should show original image without anything"). It used to
    /// show the camera's processed quick preview, which isn't the original.
    func untouchedPreview() -> CIImage? {
        let key = PreviewCacheKey(kind: .untouched, revision: 0, overlayRevision: 0, detail: useDetail)
        if let cached = previewGraphCache, cached.key == key { return cached.image }
        var o = EditRecipe()
        o.useRAW = recipe.useRAW
        o.rawInitialized = true
        o.rawNoiseReduction = rawDefault("rawNR") ?? o.rawNoiseReduction
        o.rawLocalTone = rawDefault("rawLTM") ?? o.rawLocalTone
        o.rawBoost = rawDefault("rawBoost") ?? o.rawBoost
        if developsFromRAW, let raw = (useDetail ? detailRAW : nil) ?? previewRAW {
            EditPipeline.configure(raw, recipe: o, defaults: rawDefaults)
            guard let developed = raw.outputImage else { return placeholder }
            let out = EditPipeline.apply(o, to: developed, developedFromRAW: true)
            previewGraphCache = (key, out)
            return out
        }
        guard let base = (useDetail ? detailBase : nil) ?? previewBase else { return placeholder }
        let out = EditPipeline.apply(o, to: base, developedFromRAW: false)
        previewGraphCache = (key, out)
        return out
    }

    func editedPreview(includeOverlay: Bool = true) -> CIImage? {
        let key = PreviewCacheKey(kind: .edited, revision: recipeRevision, overlayRevision: overlayRevision, detail: useDetail)
        if includeOverlay, let cached = previewGraphCache, cached.key == key { return cached.image }
        guard let source = sourcePreview() else { return placeholder }
        let overlayMask = includeOverlay ? maskOverlayID.flatMap { id in recipe.maskList.first { $0.id == id } } : nil
        let out = EditPipeline.apply(recipe, to: source.image, developedFromRAW: developsFromRAW, appleTone: appleToneMap,
                                     people: peopleMasks, appleToneOff: source.appleToneOff,
                                     filmNeutral: source.filmNeutral,
                                     maskAssets: maskAssets, maskCacheID: shot.id.uuidString,
                                     overlayMask: overlayMask, liveMaskStroke: includeOverlay ? liveMaskStroke : nil,
                                     liveMaskRegion: includeOverlay ? liveMaskRegion : nil,
                                     showFocusMap: includeOverlay && showFocusMap,
                                     mixerIsolate: includeOverlay ? mixerIsolate : nil)
        if includeOverlay { previewGraphCache = (key, out) }
        return out
    }

    /// Pre-mixer key: excludes mixer bands, custom points and B&W mono so moving mixer
    /// sliders (or switching B&W) doesn't invalidate or desaturate the eyedropper's source buffer.
    private static func preMixerKey(_ r: EditRecipe) -> EditRecipe {
        var k = r
        k.mixer = nil
        k.colorPoints = nil
        k.mono = false
        return k
    }

    /// Pre-mixer graded CIImage (reflects look, WB, exposure, masks and crop, before Color Mixer & B&W).
    private func preMixerPreview() -> CIImage? {
        guard let source = sourcePreview() else { return placeholder }
        var pre = recipe
        pre.mono = false
        return EditPipeline.apply(pre, to: source.image, developedFromRAW: developsFromRAW, appleTone: appleToneMap,
                                  people: peopleMasks, appleToneOff: source.appleToneOff,
                                  filmNeutral: source.filmNeutral,
                                  maskAssets: maskAssets, maskCacheID: shot.id.uuidString,
                                  skipMixer: true)
    }

    /// Pre-renders a 256 px pre-mixer sRGB buffer off the main thread when the eyedropper arms
    /// so dragging across the photo samples pixels at 120 fps.
    func prepareMixerSampleBuffer() {
        guard !isLoading else { return }
        let key = Self.preMixerKey(recipe)
        if mixerSampleCache?.key == key { return }
        guard let image = preMixerPreview() else { return }
        mixerSampleTask?.cancel()
        mixerSampleGeneration &+= 1
        let gen = mixerSampleGeneration
        let box = CIImageBox(image: image)
        mixerSampleTask = Task {
            let buffer = await Task.detached(priority: .userInitiated) { () -> ColorMixer.SampleBuffer? in
                ColorMixer.SampleBuffer.make(from: box.image, context: Self.histogramContext, maxSide: 256)
            }.value
            guard !Task.isCancelled, self.mixerSampleGeneration == gen, let buffer else { return }
            self.mixerSampleCache = (key, buffer)
        }
    }

    /// Samples a 5×5 patch at normalized top-left framed coordinates (0…1) from the pre-mixer photo.
    func samplePreMixerColor(at framed: MaskPoint) -> ColorMixer.Sample? {
        let key = Self.preMixerKey(recipe)
        if let cached = mixerSampleCache, cached.key == key {
            return cached.buffer.sample(at: framed)
        }
        // Fallback if the user tapped before the ~5 ms async warm-up completed.
        guard let image = preMixerPreview(),
              let buffer = ColorMixer.SampleBuffer.make(from: image, context: Self.histogramContext, maxSide: 256)
        else { return nil }
        mixerSampleCache = (key, buffer)
        return buffer.sample(at: framed)
    }

    /// The image the grade applies to, plus secondary RAW develops when blending Apple Tone
    /// Amount (`appleToneOff`) or a film look's Style Strength (`filmNeutral`).
    private func sourcePreview() -> (image: CIImage, appleToneOff: CIImage?, filmNeutral: CIImage?)? {
        if developsFromRAW, let raw = (useDetail ? detailRAW : nil) ?? previewRAW {
            let detail = useDetail && detailRAW != nil
            let key = EditPipeline.RAWDevelopKey(recipe: recipe, defaults: rawDefaults, detail: detail)
            if let cached = cachedRAWDevelop, cached.key == key {
                return (cached.image, cached.appleToneOff, cached.filmNeutral)
            }
            let developed = EditPipeline.develop(raw, recipe: recipe, defaults: rawDefaults)
            guard let rawImage = developed.image else { return nil }
            // Bake the developed RAW once per `RAWDevelopKey` into a single GPU-private
            // `.rgba16Float` texture (~34 MB fit, ~67–96 MB zoomed). Because `EditPipeline.context`
            // has `cacheIntermediates: false`, scrubbing Grain/Blur/Curve sliders at 60 fps never
            // re-runs `CIRAWFilter` demosaic AND never accumulates multi-GB CI intermediates.
            let image = EditPipeline.bakeLinearTexture(rawImage) ?? rawImage
            let off = developed.appleToneOff.map { EditPipeline.bakeLinearTexture($0) ?? $0 }
            let neutral = developed.filmNeutral.map { EditPipeline.bakeLinearTexture($0) ?? $0 }
            cachedRAWDevelop = (key, image, off, neutral)
            return (image, off, neutral)
        }
        return ((useDetail ? detailBase : nil) ?? previewBase).map { ($0, nil, nil) }
    }

    /// Loads Apple Tone's gain map once (from the shot's folder, or measured from the RAW:
    /// two small develops, a few hundred ms), then re-renders the canvas.
    private func loadAppleToneMap() {
        guard hasRAW, !appleToneMapRequested else { return }
        appleToneMapRequested = true
        let shot = self.shot
        let dir = self.dir
        Task {
            let map = await Task.detached(priority: .userInitiated) { () -> GainBox in
                GainBox(image: AppleToneMap.gain(for: shot, in: dir))
            }.value.image
            guard let map else { return }
            appleToneMap = map
            recipeRevision &+= 1
            cropBaseRevision &+= 1
        }
    }

    /// Loads People and Foreground's masks once (from the shot's folder, or Vision on the photo:
    /// a few hundred ms), then re-renders the canvas.
    private func loadPeopleMasks() {
        guard !peopleMasksRequested else { return }
        peopleMasksRequested = true
        let shot = self.shot
        let dir = self.dir
        Task {
            let masks = await Task.detached(priority: .userInitiated) { () -> PeopleBox in
                PeopleBox(images: PeopleMask.masks(for: shot, in: dir))
            }.value.images
            guard let masks else { return }
            peopleMasks = masks
            recipeRevision &+= 1
            cropBaseRevision &+= 1
        }
    }

    /// Loads semantic + edge-guide mask assets off the main thread once per shot.
    /// Safe to call repeatedly (no-op once started).
    func ensureMaskAssets() {
        guard !maskAssetsRequested else { return }
        maskAssetsRequested = true
        reloadMaskAssets(clearAssets: false)
    }

    /// Rebuilds or refreshes mask rasterization after toggling ML / Apple Vision / GPU Upsample
    /// options or finishing an on-device CoreML model download. Cancels stale in-flight builds so
    /// rapid toggle taps never race.
    func reloadMaskAssets(clearAssets: Bool) {
        MaskEngine.clearMaskImages()
        if !clearAssets {
            if maskAssets != nil {
                recipeRevision &+= 1
                overlayRevision &+= 1
                cropBaseRevision &+= 1
                previewGraphCache = nil
                prewarmSAMIfNeeded()
                return
            }
        } else {
            MaskEngine.clearAllCaches()
        }
        maskAssetsTask?.cancel()
        samPrewarmTask?.cancel()
        isPreparingSAM = false
        maskAssetsGeneration &+= 1
        let gen = maskAssetsGeneration
        isLoadingMaskAssets = true
        let shot = self.shot
        let dir = self.dir
        let shotID = shot.id.uuidString
        let fallbackSource = previewBase.map { CIImageBox(image: $0) }
        maskAssetsTask = Task {
            // Seed lightweight guide assets off the main thread immediately (~15 ms) if none are
            // loaded yet so slider moves never fall back to synchronous main-thread rendering while
            // Vision + Depth Anything V2 (~2–3 s) run in the background.
            if self.maskAssets == nil, let src = fallbackSource {
                let quick: MaskEngine.Assets? = await withCheckedContinuation { cont in
                    MaskEngine.assetQueue.async {
                        cont.resume(returning: MaskEngine.quickAssets(from: src.image, cacheID: shotID))
                    }
                }
                guard !Task.isCancelled, self.maskAssetsGeneration == gen else { return }
                if let quick, self.maskAssets == nil {
                    self.maskAssets = quick
                    self.previewGraphCache = nil
                    self.overlayRevision &+= 1
                }
            }
            let assets: MaskEngine.Assets?
            if let full = await MaskEngine.loadAssetsAsync(for: shot, in: dir) {
                assets = full
            } else {
                assets = self.maskAssets
            }
            guard !Task.isCancelled, self.maskAssetsGeneration == gen else { return }
            isLoadingMaskAssets = false
            guard let assets else { return }
            maskAssets = assets
            previewGraphCache = nil
            recipeRevision &+= 1
            overlayRevision &+= 1
            cropBaseRevision &+= 1
            if recipe.maskList.contains(where: { $0.kind == .select || $0.kind == .foreground || !$0.regionList.isEmpty || !$0.shapeList.isEmpty }) {
                prewarmSAMIfNeeded()
            }
        }
    }

    /// Pre-encodes the shot's 1024×1024 SAM 2.1 Tiny embedding on `MLMaskRuntime.queue`
    /// (off Swift Concurrency's cooperative pool and off the main thread) so Tap/Box stays
    /// responsive and never starves `EditSession.load` ("Developing…").
    func prewarmSAMIfNeeded() {
        let options = MaskEngineOptions.load()
        guard options.wantsSAM, MLModelStorage.isInstalled(.sam2Tiny),
              let sam2 = maskAssets?.sam2, !sam2.isReady, !sam2.hasFailed else { return }
        guard samPrewarmTask == nil else { return }
        isPreparingSAM = true
        samPrewarmTask = Task {
            let ok = await sam2.prewarmAsync()
            self.samPrewarmTask = nil
            self.isPreparingSAM = false
            guard !Task.isCancelled, ok else { return }
            MaskEngine.clearMaskImages()
            self.previewGraphCache = nil
            self.recipeRevision &+= 1
            self.overlayRevision &+= 1
            self.cropBaseRevision &+= 1
        }
        // Watchdog: if SAM 2 hasn't finished within 25 s (e.g. heavy thermal throttling + Low Power Mode),
        // hide the spinner and surface a clear fallback notice instead of appearing stuck.
        let startedTask = samPrewarmTask
        Task {
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, self.samPrewarmTask == startedTask, self.isPreparingSAM else { return }
            self.isPreparingSAM = false
            Diag.error(.editor, "SAM 2.1 prewarm exceeded 25 s — continuing with Classic Edge")
            MLModelManager.shared.recordRuntimeError(.sam2Tiny,
                                                     message: "SAM 2.1 took too long to prepare — using Classic Edge.")
        }
    }

    /// Releases loaded CoreML model weights, RAW filters, and GPU caches when closing the
    /// editor so returning to the Viewer/Camera frees RAM immediately.
    func releaseMLMemory() {
        if let observer = framedMaskObserver {
            NotificationCenter.default.removeObserver(observer)
            framedMaskObserver = nil
        }
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
            memoryWarningObserver = nil
        }
        thumbnailTask?.cancel()
        thumbnailTask = nil
        histogramTask?.cancel()
        histogramTask = nil
        maskAssetsTask?.cancel()
        maskAssetsTask = nil
        samPrewarmTask?.cancel()
        samPrewarmTask = nil
        mixerSampleTask?.cancel()
        mixerSampleTask = nil
        mixerSampleCache = nil
        cachedRAWDevelop = nil
        previewGraphCache = nil
        previewRAW = nil
        detailRAW = nil
        previewBase = nil
        detailBase = nil
        detailReady = false
        lookThumbnails.removeAll()
        isPreparingSAM = false
        MLMaskRuntime.unloadAll(reason: "editor closed")
        MaskEngine.clearMaskImages()
        LensBlur.clearCache()
        EditPipeline.context.clearCaches()
    }

    /// Aspect (w/h) of the upright, uncropped develop (`base`) frame.
    var baseAspect: Double {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return 1 }
        return Double(sourceSize.width / sourceSize.height)
    }

    /// Aspect (w/h) of the oriented, straightened frame — for crop aspect presets.
    var orientedAspect: CGFloat {
        let size = sourceSize
        guard size.width > 0, size.height > 0 else { return 1 }
        let turned = ((recipe.quarterTurns % 4) + 4) % 2 == 1
        return turned ? size.height / size.width : size.width / size.height
    }

    /// Aspect (w/h) of the currently displayed framed (oriented + cropped) photo.
    var framedAspect: Double {
        let oa = Double(orientedAspect)
        let c = recipe.crop
        guard c.width > 1e-6, c.height > 1e-6 else { return oa }
        return oa * Double(c.width / c.height)
    }

    /// Renders look thumbnails progressively: pre-bakes one small 180 px base bitmap once
    /// (instead of scaling 2400 px for every look), prioritizes the active look + Essentials,
    /// and publishes batches of 4 so the strip populates immediately.
    private func renderLookThumbnails() async {
        guard let base = previewBase ?? placeholder else { return }
        let recipe = self.recipe
        let activeID = recipe.look
        let orderedLooks: [Look] = {
            let all = Look.all
            var head: [Look] = []
            var tail: [Look] = []
            for look in all {
                if look.id == "none" || look.id == activeID || look.set == .essentials {
                    head.append(look)
                } else {
                    tail.append(look)
                }
            }
            return head + tail
        }()
        let smallBox: CIImageBox? = await Task.detached(priority: .utility) { () -> CIImageBox? in
            let s = min(1, 180 / max(base.extent.width, base.extent.height, 1))
            var small = base.transformed(by: CGAffineTransform(scaleX: s, y: s))
            small = small.transformed(by: CGAffineTransform(translationX: -small.extent.minX, y: -small.extent.minY))
            guard let cg = Self.thumbnailContext.createCGImage(small, from: small.extent, format: .RGBA8,
                                                               colorSpace: EditPipeline.displayColorSpace) else { return nil }
            return CIImageBox(image: CIImage(cgImage: cg))
        }.value
        guard let smallBox else { return }
        let batchSize = 4
        var index = 0
        while index < orderedLooks.count {
            guard !Task.isCancelled else { return }
            let end = min(index + batchSize, orderedLooks.count)
            let slice = Array(orderedLooks[index..<end])
            let batch = await Task.detached(priority: .utility) { () -> [String: UIImage] in
                var result: [String: UIImage] = [:]
                for look in slice {
                    var r = recipe
                    r.resetTone()
                    r.masks = nil
                    r.crop = CGRect(x: 0, y: 0, width: 1, height: 1)
                    look.apply(&r)
                    r.grain = 0
                    let img = EditPipeline.apply(r, to: smallBox.image, developedFromRAW: false)
                    if let cg = Self.thumbnailContext.createCGImage(img, from: img.extent, format: .RGBA8,
                                                                    colorSpace: EditPipeline.displayColorSpace) {
                        result[look.id] = UIImage(cgImage: cg)
                    }
                }
                return result
            }.value
            guard !Task.isCancelled else { return }
            lookThumbnails.merge(batch) { _, new in new }
            index = end
        }
    }

    func apply(look: Look) {
        recipe = recipe.withLook(look)
        Diag.log(.editor, "look picked on \(shot.id.uuidString.prefix(8)) (\(shot.kind.rawValue)): \(recipe.developSummary)")
    }

    /// Pastes a copied grade's look onto this photo (its crop and RAW develop are kept).
    func paste(_ copied: EditRecipe) {
        recipe = copied.look(appliedTo: recipe)
        Diag.log(.editor, "grade pasted on \(shot.id.uuidString.prefix(8)) (\(shot.kind.rawValue)): \(recipe.developSummary)")
    }

    /// Apple Tone's switch. On starts from the camera's own local tone mapping (if it was at
    /// 0) and, under a film look, the camera's own tone curve, so the render is Apple's as the
    /// Camera app makes it; off is the plain develop.
    func setAppleTone(_ on: Bool) {
        var r = recipe
        r.appleToneOn = on
        if on {
            if r.rawLocalTone <= 0 {
                let camera = rawDefault("rawLTM") ?? 0
                r.rawLocalTone = camera > 0 ? camera : 100
            }
            if r.film != nil, let boost = rawDefault("rawBoost") { r.rawBoost = boost }
        }
        recipe = r
        Diag.log(.editor, "Apple Tone \(on ? "on" : "off") on \(shot.id.uuidString.prefix(8)) (\(shot.kind.rawValue))"
                 + (on ? String(format: ", amount %.0f", r.rawLocalTone) : ""))
    }

    /// The camera's own value for a RAW develop slider (what its reset goes back to).
    func rawDefault(_ id: String) -> Double? {
        guard hasRAW else { return nil }
        switch id {
        case "rawNR": return Double(rawDefaults.noiseReduction * 100)
        case "rawLTM": return Double(rawDefaults.localTone * 100)
        case "rawBoost": return Double(rawDefaults.boost * 100)
        default: return nil
        }
    }

    /// "Reset This Image": back to `grade` (the default grade), or with nil to the untouched
    /// original. The crop and this photo's RAW develop are kept.
    func resetToGrade(_ grade: EditRecipe?) {
        var r = Self.blank(recipe)
        if let grade {
            let geometry = recipe
            r = grade
            r.useRAW = geometry.useRAW
            r.rawInitialized = geometry.rawInitialized
            r.rawNoiseReduction = geometry.rawNoiseReduction
            r.rawLocalTone = geometry.rawLocalTone
            r.rawBoost = geometry.rawBoost
            r.rawFilmExposure = geometry.rawFilmExposure
        }
        r.crop = recipe.crop
        r.straighten = recipe.straighten
        r.quarterTurns = recipe.quarterTurns
        r.flipped = recipe.flipped
        // A film grade develops at the fixed film exposure for this photo's RAW type.
        r = r.withFilmDevelopExposure(for: shot)
        recipe = r
    }

    // MARK: Saving

    /// Saves the grade to the library (or via `onCommit` when editing a version or batch draft).
    @discardableResult
    func save() async -> Bool {
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        guard store.shots.contains(where: { $0.id == shot.id }) else {
            assetDeleted = true
            return false
        }
        let shown = recipe
        if let onCommit {
            var settled = recipe
            settled.freezeFilmTuning()
            settled = settled.withFilmDevelopExposure(for: shot)
            settled = FilmMigration.migrate(settled, developsFromRAW: shot.isRAW && settled.useRAW).recipe
            guard onCommit(settled) else {
                errorMessage = "Couldn't save the edit. Is the phone's storage full?"
                return false
            }
            recipe = settled
            savedRecipe = settled
            Diag.log(.editor, "saved custom edit \(shot.id.uuidString.prefix(8)): \(settled.developSummary)")
            return true
        }
        guard store.setRecipe(recipe, for: shot.id) else {
            errorMessage = "Couldn't save the edit. Is the phone's storage full?"
            return false
        }
        recipe = store.recipe(for: shot.id)
        savedRecipe = recipe
        // The saved develop must be what the editor showed; say so loudly if not.
        if recipe.developSummary != shown.developSummary {
            Diag.error(.editor, "saved \(shot.id.uuidString.prefix(8)) develops differently from the editor: showed "
                       + shown.developSummary + "; saved " + recipe.developSummary)
        } else {
            Diag.log(.editor, "saved \(shot.id.uuidString.prefix(8)): \(recipe.developSummary)")
        }
        return true
    }

    /// Saves the grade, then exports the photo rendered into Photos.
    @discardableResult
    func saveCopy(options: ShotExporter.Options = ShotExporter.Options(CameraSettings.load())) async -> Bool {
        isSaving = true
        defer { isSaving = false }
        if onCommit != nil {
            guard await save() else { return false }
            guard let current = store.shot(shot.id) else { return false }
            do {
                try await ShotExporter.exportToPhotos([.init(shot: current, recipe: recipe)],
                                                      store: store, options: options)
                return true
            } catch {
                Diag.error(.editor, "export failed", error)
                errorMessage = error.localizedDescription
                return false
            }
        }
        if store.shot(shot.id) != nil, !store.setRecipe(recipe, for: shot.id) {
            errorMessage = "Couldn't save the edit. Is the phone's storage full?"
            return false
        }
        savedRecipe = recipe
        guard let current = store.shot(shot.id) else { return false }
        do {
            try await ShotExporter.exportToPhotos([current], store: store, options: options)
            return true
        } catch {
            Diag.error(.editor, "export failed", error)
            errorMessage = error.localizedDescription
            return false
        }
    }

}

/// A gain map built off the main thread, handed back once.
private struct GainBox: @unchecked Sendable {
    let image: CIImage?
}

/// People and Foreground's masks built off the main thread, handed back once.
private struct PeopleBox: @unchecked Sendable {
    let images: PeopleMask.Images?
}

/// A RAW filter opened off the main thread, handed back once (never shared after).
private struct RAWBox: @unchecked Sendable {
    let raw: CIRAWFilter
    let defaults: RAWDefaults
    let size: CGSize
}

/// Passes an immutable CIImage graph to a detached histogram task.
private struct CIImageBox: @unchecked Sendable {
    let image: CIImage
}
