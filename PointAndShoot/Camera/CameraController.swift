import AVFoundation
import CoreImage
import Observation
import SwiftUI
import UIKit

struct Lens: Identifiable, Equatable {
    let device: AVCaptureDevice
    /// Zoom factor applied on this physical camera (2 = the 2× sensor crop on the main lens).
    let zoom: CGFloat
    /// 35 mm-equivalent focal length.
    let focalLength: Int
    /// Zoom relative to the main (wide) lens, as the lens picker labels it: 0.5, 1, 2, 3, 5.
    var relativeZoom: CGFloat = 1

    var id: String { "\(device.uniqueID)-\(zoom)" }
    var position: AVCaptureDevice.Position { device.position }

    static func == (a: Lens, b: Lens) -> Bool { a.id == b.id }
}

struct Histogram: Equatable {
    /// Per-channel clipping state (follows Lightroom's additive indicator colours: single
    /// channel = R/G/B, two channels = Y/C/M, all three = white).
    struct ClipFlags: Equatable {
        var red = false
        var green = false
        var blue = false
        var any: Bool { red || green || blue }
    }

    var red: [Float] = []
    var green: [Float] = []
    var blue: [Float] = []
    var luma: [Float] = []
    /// Channels clipping in the deepest shadows (≤ 2/255).
    var shadowClip = ClipFlags()
    /// Channels clipping in the brightest highlights (≥ 253/255).
    var highlightClip = ClipFlags()
    /// Share of pixels crushed in shadows (all channels ≤ 2/255) or blown in highlights (any channel ≥ 253/255).
    var shadowClippedFraction: Float = 0
    var highlightClippedFraction: Float = 0

    var isEmpty: Bool { luma.count <= 1 }

    /// Renders a small copy in `colorSpace` (Display P3 by default) and computes true
    /// per-pixel R, G, B and luminance histograms plus per-channel clipping flags.
    static func compute(from image: CIImage, context: CIContext,
                        colorSpace: CGColorSpace = EditPipeline.displayColorSpace,
                        bins: Int = 64, maxSide: CGFloat = 144) -> Histogram {
        let e = image.extent
        guard e.width > 0, e.height > 0, !e.isInfinite else { return Histogram() }
        let scale = min(1, maxSide / max(e.width, e.height))
        let w = max(1, Int((e.width * scale).rounded()))
        let h = max(1, Int((e.height * scale).rounded()))
        let small = image
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / e.width, y: CGFloat(h) / e.height))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &bytes, rowBytes: w * 4,
                       bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .RGBA8, colorSpace: colorSpace)
        return bytes.withUnsafeBufferPointer { compute(rgba: $0, pixels: w * h, bins: bins) }
    }

    /// Pure CPU binning over an RGBA8 bitmap (Display P3 or sRGB) — unit-testable.
    static func compute(rgba: UnsafeBufferPointer<UInt8>, pixels: Int, bins: Int = 64) -> Histogram {
        guard pixels > 0, bins > 1, rgba.count >= pixels * 4 else { return Histogram() }
        var rBins = [Int](repeating: 0, count: bins)
        var gBins = [Int](repeating: 0, count: bins)
        var bBins = [Int](repeating: 0, count: bins)
        var yBins = [Int](repeating: 0, count: bins)

        var loR = 0, loG = 0, loB = 0, loAll = 0
        var hiR = 0, hiG = 0, hiB = 0, hiAny = 0
        let loCut: UInt8 = 2
        let hiCut: UInt8 = 253

        let scale = Float(bins - 1) / 255.0
        var i = 0
        for _ in 0..<pixels {
            let r = rgba[i]
            let g = rgba[i + 1]
            let b = rgba[i + 2]
            i += 4

            rBins[Int((Float(r) * scale).rounded())] += 1
            gBins[Int((Float(g) * scale).rounded())] += 1
            bBins[Int((Float(b) * scale).rounded())] += 1
            let y = 0.2126 * Float(r) + 0.7152 * Float(g) + 0.0722 * Float(b)
            yBins[min(bins - 1, max(0, Int((y * scale).rounded())))] += 1

            let rLo = r <= loCut, gLo = g <= loCut, bLo = b <= loCut
            if rLo { loR += 1 }; if gLo { loG += 1 }; if bLo { loB += 1 }
            if rLo && gLo && bLo { loAll += 1 }

            let rHi = r >= hiCut, gHi = g >= hiCut, bHi = b >= hiCut
            if rHi { hiR += 1 }; if gHi { hiG += 1 }; if bHi { hiB += 1 }
            if rHi || gHi || bHi { hiAny += 1 }
        }

        let inv = 1.0 / Float(pixels)
        // Flag clipping when ≥ 0.2% of pixels hit the floor/ceiling (avoids isolated sensor noise).
        let clipThreshold = max(2, Int((Float(pixels) * 0.002).rounded(.up)))
        var out = Histogram()
        out.red = rBins.map { Float($0) * inv }
        out.green = gBins.map { Float($0) * inv }
        out.blue = bBins.map { Float($0) * inv }
        out.luma = yBins.map { Float($0) * inv }
        out.shadowClip = ClipFlags(red: loR >= clipThreshold, green: loG >= clipThreshold, blue: loB >= clipThreshold)
        out.highlightClip = ClipFlags(red: hiR >= clipThreshold, green: hiG >= clipThreshold, blue: hiB >= clipThreshold)
        out.shadowClippedFraction = Float(loAll) * inv
        out.highlightClippedFraction = Float(hiAny) * inv
        return out
    }
}

/// Owns the AVCaptureSession and everything that touches the hardware.
///
/// Threading: all session/device configuration happens on `sessionQueue`; viewfinder
/// frames arrive on `dataQueue`; observable UI state is only ever mutated on the main thread.
@Observable
final class CameraController: NSObject {

    // MARK: - UI state

    private(set) var settings: CameraSettings = .load()
    private(set) var authorization: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    private(set) var isSessionRunning = false
    private(set) var lenses: [Lens] = []
    /// The back cameras can run together (a virtual multi-camera device exists).
    private(set) var allLensesAvailable = false
    private(set) var currentLens: Lens?
    private(set) var zoomFactor: CGFloat = 1
    private(set) var isSwitchingLens = false
    private(set) var shutterBlink = 0
    private(set) var capturesInFlight = 0
    private(set) var lastThumbnail: UIImage?
    private(set) var lastThumbnailDate = Date.distantPast
    /// The most recent photo stored in the app's library — the viewer opens on it.
    private(set) var lastSavedShotID: UUID?
    private(set) var countdown: Int?
    private(set) var burstCount = 0
    /// Thermal state is serious or worse: heavy assists are paused.
    private(set) var isHot = false
    var toast: String?

    // Exposure / focus / white balance
    private(set) var exposureMode: ExposureMode = .auto
    private(set) var iso: Float = 100
    private(set) var shutter: Double = 1.0 / 60
    private(set) var exposureBias: Float = 0
    private(set) var meterOffset: Float = 0
    private(set) var isoRange: ClosedRange<Float> = 25...3200
    private(set) var shutterRange: ClosedRange<Double> = (1.0 / 16000)...1
    private(set) var focusMode: FocusMode = .auto
    private(set) var lensPosition: Float = 1
    private(set) var whiteBalance: WhiteBalanceMode = .auto
    private(set) var measuredKelvin: Float = 5500
    /// The WB dial's eyedropper is armed: the next viewfinder tap picks white balance.
    var pickingWhiteBalance = false
    private(set) var aeafLocked = false

    // Capabilities of the current lens / format
    private(set) var supportsBayerRAW = false
    private(set) var supportsProRAW = false
    private(set) var supportsFlash = false
    private(set) var supportsManualFocus = false
    private(set) var supportsCustomWB = false
    private(set) var supportsCustomExposure = false
    /// iOS 18+ lets the app mute the shutter click, except where the law requires it.
    private(set) var canSilenceShutter = false
    private(set) var supportsMaxResolution = false
    private(set) var histogram = Histogram()
    /// The EV readout's over/under badge; changes only when a warning starts or stops.
    private(set) var exposureWarning = ExposureWarning()
    /// The EV readout is held: the viewfinder flashes what's blown and crushed.
    var blinkHeld = false {
        didSet { if blinkHeld != oldValue { pushRendererConfig() } }
    }

    // MARK: - Hardware

    let session = AVCaptureSession()
    let renderer = PreviewRenderer()
    let location = LocationTagger()
    private let sessionQueue = DispatchQueue(label: "camera.session", qos: .userInitiated)
    private let dataQueue = DispatchQueue(label: "camera.data", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoDataOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored private var videoInput: AVCaptureDeviceInput?
    @ObservationIgnored private var device: AVCaptureDevice?
    @ObservationIgnored private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    /// How the phone is held, from gravity (`MotionManager.bucket`: 0 portrait, ±90
    /// landscape), set by the camera screen. It works with Rotation Lock on, where iOS's own
    /// device orientation (and so the rotation coordinator) can stay portrait.
    @ObservationIgnored var heldOrientation: Double = 0
    @ObservationIgnored private var inFlight: [Int64: PhotoCaptureProcessor] = [:]
    /// Custom destination for captured photos (the Lock Screen extension parks them in its
    /// session folder; nil in the main app stores directly into `ShotStore.shared`).
    @ObservationIgnored var onSavePhoto: (@Sendable (CapturedPhoto) async throws -> UUID)?
    /// Stacked RAW captures until merged and saved (session queue).
    @ObservationIgnored private var stacksInFlight: [ObjectIdentifier: StackCaptureProcessor] = [:]
    @ObservationIgnored private var inFlightAllLenses: [Int64: AllLensesCaptureProcessor] = [:]
    /// A stack is capturing or merging (main): the next shutter press waits for it.
    @ObservationIgnored private var stackBusy = false
    /// All lenses at once: the back camera as the virtual multi-camera device (session queue).
    @ObservationIgnored private var virtualLens: Lens?
    /// Formats that came back empty with constituent delivery since the last reconfigure.
    @ObservationIgnored private var allLensesFailed: Set<AllLenses.Format> = []
    /// Tracks whether the UI currently wants the capture session running (guards `startSession`
    /// racing with `stop()` so `meterTimer` never leaks after browsing/backgrounding).
    @ObservationIgnored private var wantRunning = false
    @ObservationIgnored private var meterTimer: Timer?
    /// The viewfinder's exposure correction under a film look (`ViewfinderMatch`), stops.
    @ObservationIgnored private var viewfinderExposure: Double = 0
    /// The look id + correction whose table has been built off the render queue; until it
    /// matches, the viewfinder shows the look uncorrected rather than stall on a build.
    @ObservationIgnored private var viewfinderReady: String?
    @ObservationIgnored private var viewfinderWarming: String?
    @ObservationIgnored private var subjectAreaObserver: NSObjectProtocol?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var isConfigured = false
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var lastISOAdjust = Date.distantPast
    @ObservationIgnored private var suspendWhenIdle = false
    @ObservationIgnored private var burstTimer: Timer?
    @ObservationIgnored private var meterSampling = false
    @ObservationIgnored private var nearFocus = NearFocusWatch()
    /// The telephoto in use can't focus as close as the subject (autofocus rests at its
    /// nearest): the camera offers the main lens cropped to the same framing.
    private(set) var tooCloseLens: Lens?
    /// Telephoto zoom avoided after tapping "use 1× lens", so a small pinch doesn't jump
    /// straight back onto the lens that couldn't focus. Cleared on any lens-chip tap or
    /// switching off the main glass.
    @ObservationIgnored private var closeFocusAvoidedZoom: CGFloat?
    /// The latest live reading, logged at the shutter next to the RAW's own check.
    @ObservationIgnored private var liveExposure = LiveExposureStats()

    override init() {
        super.init()
        renderer.onHistogram = { [weak self] h in
            DispatchQueue.main.async { self?.histogram = h }
        }
        renderer.onExposure = { [weak self] stats in
            DispatchQueue.main.async {
                guard let self else { return }
                self.liveExposure = stats
                // Also measured for Protect highlights' Auto: the badge only with warnings on.
                guard self.settings.exposureWarnings else { return }
                let next = self.exposureWarning.next(stats)
                if next != self.exposureWarning { self.exposureWarning = next }
            }
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.thermalChanged() })
        pushRendererConfig()
        #if !APP_EXTENSION
        settings.pushToAppContextIfNeeded()
        #endif
    }

    /// Merges any newer settings updated in the other process (main app ↔ Lock Screen extension).
    @MainActor
    func syncSettingsFromAppContext() async {
        guard let synced = await CameraSettings.syncedFromAppContext() else { return }
        let old = settings
        guard synced != old else { return }
        settings = synced
        apply(old: old, new: synced)
        if synced.lastLensID != old.lastLensID, let id = synced.lastLensID,
           let lens = lenses.first(where: { $0.id == id }) {
            select(lens: lens)
        }
    }

    // MARK: - Lifecycle

    func start() {
        #if !APP_EXTENSION
        if TestHooks.isUITest {
            authorization = .authorized
            // No camera: pretend the lens takes custom white balance, so the WB dial (and
            // its eyedropper) can be tested.
            supportsCustomWB = true
            return
        }
        #endif
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            authorization = .authorized
            startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    self.authorization = granted ? .authorized : .denied
                    if granted { self.startSession() }
                }
            }
        default:
            authorization = AVCaptureDevice.authorizationStatus(for: .video)
        }
    }

    func stop() {
        wantRunning = false
        countdownTask?.cancel()
        countdownTask = nil
        countdown = nil
        if blinkHeld { blinkHeld = false }
        location.stop()
        meterTimer?.invalidate()
        meterTimer = nil
        burstTimer?.invalidate()
        burstTimer = nil
        burstCount = 0
        renderer.releaseFrameBuffers()
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async { self.isSessionRunning = false }
        }
    }

    /// Opening the roll: free the camera, but never while a shot is still being processed
    /// and saved — stopping the session then could drop the photo.
    func suspendForBrowsing() {
        if capturesInFlight == 0 {
            stop()
        } else {
            suspendWhenIdle = true
        }
    }

    func resumeAfterBrowsing() {
        suspendWhenIdle = false
        start()
    }

    /// The capture's own thumbnail only bridges the gap until the library has rendered the
    /// shot. After that the library is the source of truth, so deleting it updates the
    /// camera's thumbnail button.
    func releaseCaptureThumbnail() {
        lastThumbnail = nil
    }

    private func captureFinished() {
        capturesInFlight = max(0, capturesInFlight - 1)
        if capturesInFlight == 0 && suspendWhenIdle {
            suspendWhenIdle = false
            stop()
        }
    }

    private func startSession() {
        wantRunning = true
        if settings.saveLocation { location.start() }
        if !isConfigured {
            isConfigured = true
            // Serial queue: discovery → configuration → startRunning, in that order.
            sessionQueue.async {
                self.discoverLenses()
                self.installObservers()
            }
            reconfigure(settings, lens: nil)
        }
        sessionQueue.async {
            if !self.session.isRunning { self.session.startRunning() }
            let running = self.session.isRunning
            DispatchQueue.main.async {
                guard self.wantRunning else {
                    self.isSessionRunning = false
                    return
                }
                self.isSessionRunning = running
                if running { self.startMetering() }
            }
        }
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            guard let self else { return }
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
            Diag.error(.session, "runtime error: \(error?.localizedDescription ?? "?") (code \(error?.code.rawValue ?? 0))")
            if error?.code == .mediaServicesWereReset {
                self.sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } }
            }
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { note in
            let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int) ?? -1
            Diag.log(.session, "interrupted (reason \(reason))")
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            Diag.log(.session, "interruption ended")
            self.sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } }
        })
    }

    // MARK: - Settings

    func update(_ change: (inout CameraSettings) -> Void) {
        var s = settings
        change(&s)
        guard s != settings else { return }
        let old = settings
        settings = s
        s.save()
        apply(old: old, new: s)
    }

    func binding<T>(_ keyPath: WritableKeyPath<CameraSettings, T>) -> Binding<T> {
        Binding(get: { self.settings[keyPath: keyPath] },
                set: { value in self.update { $0[keyPath: keyPath] = value } })
    }

    private func apply(old: CameraSettings, new s: CameraSettings) {
        pushRendererConfig()
        if !s.exposureWarnings { exposureWarning = ExposureWarning() }
        if s.zoomLocked != old.zoomLocked {
            if s.zoomLocked { enforceZoomLock() }
            let zoomAllowed = !s.zoomLocked
            sessionQueue.async {
                guard let device = self.device else { return }
                self.installCameraControls(device: device, zoom: zoomAllowed)
            }
        }
        if s.wantsPlainLiveView != old.wantsPlainLiveView {
            sessionQueue.async { self.applyPlainLiveView(s, announce: true) }
        }
        if old.saveLocation != s.saveLocation {
            if s.saveLocation { location.start() } else { location.stop(disabled: true) }
        }
        // ProRAW on or off in the photo output needs a reconfigure; looks don't. So does
        // switching between the single lenses and all of them.
        if old.shootsProRAW != s.shootsProRAW || Self.proRAWActive(old) != Self.proRAWActive(s)
            || old.allLenses != s.allLenses {
            reconfigure(s, lens: currentLens)
        }
    }

    private func pushRendererConfig() {
        let s = settings
        let manualFocus = focusMode == .manual
        let front = currentLens?.position == .front
        let hot = isHot
        renderer.update { c in
            c.peaking = !hot && s.focusPeaking && manualFocus
            c.peakingColor = s.peakingColor.rgb
            c.zebras = !hot && s.zebras
            c.zebraThreshold = s.zebraThreshold
            c.mirrored = front
            c.computeHistogram = !hot && s.showHistogram
            c.exposureWarnings = s.exposureWarnings || s.measuresLiveForStack
            c.blink = s.exposureWarnings && blinkHeld
            c.look = viewfinderLook(s)
        }
    }

    /// The look the viewfinder renders: the capture look, plus the exposure correction that
    /// makes it predict the RAW-developed photo (`ViewfinderMatch`). Returns nil when Plain
    /// live view is on so the viewfinder stays ungraded while captured photos still get the look.
    private func viewfinderLook(_ s: CameraSettings) -> EditRecipe? {
        guard let look = s.viewfinderLookRecipe else { return nil }
        guard look.film != nil, viewfinderExposure != 0 else { return look }
        let grade = (try? JSONEncoder().encode(look)).map { String($0.hashValue) } ?? ""
        let key = "\(s.activeLook ?? "")@\(viewfinderExposure)@\(grade)"
        var corrected = look
        corrected.exposure += viewfinderExposure * 50     // recipe exposure: 50 = 1 stop
        if viewfinderReady == key { return corrected }
        if viewfinderWarming != key {
            viewfinderWarming = key
            DispatchQueue.global(qos: .userInitiated).async {
                FilmPipeline.prewarmViewfinder(corrected)
                DispatchQueue.main.async {
                    guard self.viewfinderWarming == key else { return }
                    self.viewfinderWarming = nil
                    self.viewfinderReady = key
                    self.pushRendererConfig()
                }
            }
        }
        return look
    }

    /// Moves the viewfinder's correction to the scene's light, in steps (from the meter).
    private func updateViewfinderMatch(_ m: MeterSample) {
        guard let ev = ViewfinderMatch.meteredEV100(aperture: Double(m.aperture), seconds: m.duration,
                                                    iso: Double(m.iso), targetOffset: Double(m.offset),
                                                    targetBias: Double(m.bias)) else { return }
        let next = ViewfinderMatch.stepped(ViewfinderMatch.correction(ev100: ev), current: viewfinderExposure)
        guard next != viewfinderExposure else { return }
        viewfinderExposure = next
        if settings.viewfinderLookRecipe?.film != nil {
            Diag.log(.capture, String(format: "viewfinder match %+.2f EV (scene EV100 %.1f)", next, ev))
            pushRendererConfig()
        }
    }

    // MARK: - Lens discovery

    private func discoverLenses() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .unspecified)
        var result: [Lens] = []
        let back = discovery.devices.filter { $0.position == .back }
        for device in back.sorted(by: { Self.focalLength(for: $0) < Self.focalLength(for: $1) }) {
            let f = Self.focalLength(for: device)
            result.append(Lens(device: device, zoom: 1, focalLength: f))
            // The 48 MP main sensor gives a near-optical 2× crop.
            if device.deviceType == .builtInWideAngleCamera && Self.hasHighResSensor(device) {
                result.append(Lens(device: device, zoom: 2, focalLength: f * 2))
            }
        }
        if let front = discovery.devices.first(where: { $0.position == .front }) {
            result.append(Lens(device: front, zoom: 1, focalLength: Self.focalLength(for: front)))
        }
        result = Self.withRelativeZoom(result)
        DispatchQueue.main.async { self.lenses = result }
        lensesCache = result

        // The back cameras as one device, for All lenses at once: the one with most lenses.
        let virtual = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera],
            mediaType: .video, position: .back).devices.max { $0.constituentDevices.count < $1.constituentDevices.count }
        if let virtual {
            let switchOvers = virtual.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }
            let hasUltraWide = virtual.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
            let main = result.first { $0.position == .back && $0.zoom == 1 && $0.device.deviceType == .builtInWideAngleCamera }
            // Run at the widest view, so the wider lenses' photos aren't cropped to the main
            // camera's frame (`AllLenses.viewZoom`).
            let widest = result.filter { $0.position == .back && $0.zoom == 1 }.map(\.relativeZoom).min() ?? 1
            virtualLens = Lens(device: virtual, zoom: hasUltraWide ? AllLenses.viewZoom : AllLenses.mainZoom(hasUltraWide: false, switchOvers: switchOvers),
                               focalLength: main?.focalLength ?? 26, relativeZoom: hasUltraWide ? widest : 1)
            Diag.log(.session, "all lenses: \(virtual.localizedName) = \(virtual.constituentDevices.map(\.localizedName).joined(separator: " + ")), "
                     + "switch-overs \(switchOvers.map { LensZoom.label($0) }.joined(separator: ", "))")
        } else {
            virtualLens = nil
            Diag.log(.session, "all lenses: no multi-camera device")
        }
        let available = virtual != nil
        DispatchQueue.main.async { self.allLensesAvailable = available }
    }

    /// The lens a reconfigure should open: the virtual device for the back camera while All
    /// lenses at once is on, never the virtual device once it's off.
    private func resolvedLens(_ lens: Lens?, for s: CameraSettings) -> Lens? {
        var target = lens ?? initialLens(for: s)
        if target?.device.isVirtualDevice == true && !s.allLenses { target = initialLens(for: s) }
        if s.allLenses, target?.position == .back, let virtualLens { target = virtualLens }
        return target
    }

    /// Each back camera's zoom relative to the main lens, by device type (for labelling).
    private func constituentZooms() -> [AVCaptureDevice.DeviceType: CGFloat] {
        var out: [AVCaptureDevice.DeviceType: CGFloat] = [:]
        for lens in lensesCache where lens.position == .back && lens.zoom == 1 {
            out[lens.device.deviceType] = lens.relativeZoom
        }
        return out
    }

    @ObservationIgnored private var lensesCache: [Lens] = []

    private func initialLens(for s: CameraSettings) -> Lens? {
        if let id = s.lastLensID, let remembered = lensesCache.first(where: { $0.id == id }) {
            // A cropped "lens" (e.g. 48 mm = main at 2×) is a zoom: not while zoom is locked.
            if s.zoomLocked, remembered.zoom != 1, let base = baseLens(of: remembered) { return base }
            return remembered
        }
        return lensesCache.first { $0.position == .back && $0.device.deviceType == .builtInWideAngleCamera && $0.zoom == 1 }
            ?? lensesCache.first
    }

    /// The 1× entry for the same physical camera as `lens`.
    private func baseLens(of lens: Lens) -> Lens? {
        lensesCache.first { $0.device == lens.device && $0.zoom == 1 }
    }

    /// Labels each lens by its zoom relative to the main (wide) camera on its side.
    static func withRelativeZoom(_ lenses: [Lens]) -> [Lens] {
        lenses.map { lens in
            let main = lenses.first { $0.position == lens.position && $0.zoom == 1
                && $0.device.deviceType == .builtInWideAngleCamera }
            var labelled = lens
            labelled.relativeZoom = LensZoom.relative(focalLength: lens.focalLength,
                                                      mainFocalLength: main?.focalLength ?? lens.focalLength)
            return labelled
        }
    }

    static func focalLength(for device: AVCaptureDevice) -> Int {
        let fov = device.formats.map(\.videoFieldOfView).max() ?? device.activeFormat.videoFieldOfView
        let half = Double(fov) * .pi / 360
        guard half > 0 else { return 26 }
        // 35 mm diagonal / 2 = 21.63; 4:3 sensor diagonal is 1.25 × its width.
        let eq = 21.633 / (tan(half) * 1.25)
        let marketing = [13, 24, 26, 28, 48, 52, 65, 77, 100, 120]
        if let k = marketing.min(by: { abs(Double($0) - eq) < abs(Double($1) - eq) }),
           abs(Double(k) - eq) / eq < 0.12 {
            return k
        }
        return Int(eq.rounded())
    }

    static func hasHighResSensor(_ device: AVCaptureDevice) -> Bool {
        device.formats.contains { f in f.supportedMaxPhotoDimensions.contains { $0.width >= 8000 } }
    }

    // MARK: - Session configuration (sessionQueue)

    /// `zoom`: the new lens's zoom factor when a pinch carried on past its number (else its own).
    private func reconfigure(_ s: CameraSettings, lens: Lens?, zoom: CGFloat? = nil) {
        DispatchQueue.main.async { self.isSwitchingLens = true }
        renderer.update { $0.transitionBlur = true }
        let exposureState = (exposureMode, iso, shutter, exposureBias)
        let wb = whiteBalance
        let focus = (focusMode, lensPosition)

        sessionQueue.async {
            guard let lens = self.resolvedLens(lens, for: s) else {
                self.endTransition()
                return
            }
            self.allLensesFailed = []
            self.session.beginConfiguration()
            self.session.automaticallyConfiguresCaptureDeviceForWideColor = false

            // Input
            if self.device != lens.device || self.videoInput == nil {
                if let input = self.videoInput { self.session.removeInput(input) }
                do {
                    let input = try AVCaptureDeviceInput(device: lens.device)
                    if self.session.canAddInput(input) {
                        self.session.addInput(input)
                        self.videoInput = input
                        self.device = lens.device
                    }
                } catch {
                    self.post("Couldn't open camera: \(error.localizedDescription)")
                }
                if let observer = self.subjectAreaObserver { NotificationCenter.default.removeObserver(observer) }
                self.subjectAreaObserver = NotificationCenter.default.addObserver(
                    forName: AVCaptureDevice.subjectAreaDidChangeNotification, object: lens.device, queue: nil
                ) { [weak self] _ in self?.subjectAreaChanged() }
                self.rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: lens.device, previewLayer: nil)
            }
            guard let device = self.device else {
                self.session.commitConfiguration()
                self.endTransition()
                return
            }

            // Outputs
            if !self.session.outputs.contains(self.videoDataOutput), self.session.canAddOutput(self.videoDataOutput) {
                self.session.addOutput(self.videoDataOutput)
                self.videoDataOutput.setSampleBufferDelegate(self, queue: self.dataQueue)
            }
            if !self.session.outputs.contains(self.photoOutput), self.session.canAddOutput(self.photoOutput) {
                self.session.addOutput(self.photoOutput)
            }
            if self.session.canSetSessionPreset(.photo) { self.session.sessionPreset = .photo }
            self.configureDeviceForPhoto(device)
            self.configurePhotoOutput(device: device, settings: s)

            // Data output pixel format & connection (the viewfinder's frames)
            self.configureVideoDataOutput()

            // Attach iPhone 16+ Camera Controls inside the same session configuration pass
            // so switching lenses never triggers a second hardware commit.
            self.installCameraControls(device: device, zoom: !s.zoomLocked && !device.isVirtualDevice,
                                       wrapInConfiguration: false)

            self.session.commitConfiguration()

            // Restore the photographer's exposure/focus/WB choices on the new lens.
            var appliedZoom = zoom ?? lens.zoom
            self.withLockedDevice { d in
                appliedZoom = max(d.minAvailableVideoZoomFactor, min(appliedZoom, d.maxAvailableVideoZoomFactor))
                d.videoZoomFactor = appliedZoom
                d.isSubjectAreaChangeMonitoringEnabled = true
                if d.isSmoothAutoFocusSupported { d.isSmoothAutoFocusEnabled = false }
                if d.isLowLightBoostSupported { d.automaticallyEnablesLowLightBoostWhenAvailable = false }
            }
            // A new format resets global tone mapping, so set it again.
            self.applyPlainLiveView(s)
            self.applyExposure(mode: exposureState.0, iso: exposureState.1, shutter: exposureState.2, bias: exposureState.3)
            self.applyWhiteBalance(wb)
            self.applyFocus(mode: focus.0, lensPosition: focus.1)

            let caps = self.readCapabilities(device: device)
            // The main camera says whether this phone has ProRAW at all (an iPhone Pro).
            let isMainCamera = lens.position == .back && lens.device.deviceType == .builtInWideAngleCamera
            let finalZoom = appliedZoom
            DispatchQueue.main.async {
                self.currentLens = lens
                if !isMainCamera || lens.device.isVirtualDevice { self.closeFocusAvoidedZoom = nil }
                // The virtual device is a mode, not a lens to come back to.
                if !lens.device.isVirtualDevice, self.settings.lastLensID != lens.id {
                    self.settings.lastLensID = lens.id
                    self.settings.save()
                }
                self.zoomFactor = finalZoom
                self.apply(capabilities: caps)
                self.pushRendererConfig()
                if isMainCamera { self.learnProRAWSupport(caps.proRAW) }
            }
            // Let a frame or two of the new configuration through before un-blurring.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                self.renderer.update { $0.transitionBlur = false }
                self.isSwitchingLens = false
                // The pinch carried on while the lens switched.
                if let pending = self.pendingRelativeZoom {
                    self.pendingRelativeZoom = nil
                    self.setRelativeZoom(pending)
                }
            }
        }
    }

    /// Un-blur the viewfinder even when a reconfigure bails out early.
    private func endTransition() {
        DispatchQueue.main.async {
            self.renderer.update { $0.transitionBlur = false }
            self.isSwitchingLens = false
            self.pendingRelativeZoom = nil
        }
    }

    private func configureDeviceForPhoto(_ device: AVCaptureDevice) {
        withLockedDevice { d in
            if d.activeFormat.supportedColorSpaces.contains(.P3_D65) {
                d.activeColorSpace = .P3_D65
            } else {
                d.activeColorSpace = .sRGB
            }
        }
    }

    private func configurePhotoOutput(device: AVCaptureDevice, settings s: CameraSettings) {
        photoOutput.maxPhotoQualityPrioritization = .quality
        let dims = device.activeFormat.supportedMaxPhotoDimensions
        if let largest = dims.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
            photoOutput.maxPhotoDimensions = largest
        }
        // Only turn ProRAW on when it's wanted — it changes how the output allocates buffers.
        if photoOutput.isAppleProRAWSupported {
            photoOutput.isAppleProRAWEnabled = Self.proRAWActive(s)
        }
        // All lenses at once: one photo per constituent camera from a single request.
        if device.isVirtualDevice {
            // ProRAW can rule constituent delivery out (on the owner's 12 Pro the first try
            // shot one 1× ProRAW: "i only see 1 photo and it's 1x proraw"). All lenses wins:
            // ProRAW goes off for this mode, and each lens comes back as HEIF/JPEG instead.
            if s.allLenses, !photoOutput.isVirtualDeviceConstituentPhotoDeliverySupported, photoOutput.isAppleProRAWEnabled {
                photoOutput.isAppleProRAWEnabled = false
                Diag.log(.session, "all lenses: constituent delivery needs ProRAW off: "
                         + (photoOutput.isVirtualDeviceConstituentPhotoDeliverySupported ? "now supported" : "still not supported"))
            }
            if photoOutput.isVirtualDeviceConstituentPhotoDeliverySupported {
                photoOutput.isVirtualDeviceConstituentPhotoDeliveryEnabled = s.allLenses
            }
            let raws = photoOutput.availableRawPhotoPixelFormatTypes
            Diag.log(.session, "all lenses: constituent delivery \(photoOutput.isVirtualDeviceConstituentPhotoDeliverySupported ? "supported" : "NOT supported"), "
                     + "RAW formats \(raws.map(RawExposureCheck.fourCC).joined(separator: ", ")) "
                     + "(ProRAW \(photoOutput.isAppleProRAWSupported ? "yes" : "no"), Bayer \(raws.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) } ? "yes" : "no")), "
                     + "max \(photoOutput.maxPhotoDimensions.width)×\(photoOutput.maxPhotoDimensions.height)")
        } else if photoOutput.isVirtualDeviceConstituentPhotoDeliverySupported {
            photoOutput.isVirtualDeviceConstituentPhotoDeliveryEnabled = false
        }
        if photoOutput.isZeroShutterLagSupported { photoOutput.isZeroShutterLagEnabled = true }
        if photoOutput.isResponsiveCaptureSupported { photoOutput.isResponsiveCaptureEnabled = true }
        if photoOutput.isFastCapturePrioritizationSupported { photoOutput.isFastCapturePrioritizationEnabled = true }
    }

    /// The viewfinder's frames: full-range 8-bit, never queued (a late frame is dropped, so
    /// the preview never lags), no stabilization (it would crop and delay the live view).
    private func configureVideoDataOutput() {
        let available = videoDataOutput.availableVideoPixelFormatTypes
        let preferred: [OSType] = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        if let format = preferred.first(where: available.contains) {
            videoDataOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
        }
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        if let connection = videoDataOutput.connection(with: .video), connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .off
        }
    }

    private struct Capabilities {
        var bayer = false, proRAW = false, flash = false, manualFocus = false, customWB = false, customExposure = false
        var silentShutter = false
        var maxRes = false
        var isoRange: ClosedRange<Float> = 25...3200
        var shutterRange: ClosedRange<Double> = (1.0 / 8000)...1
    }

    private func readCapabilities(device: AVCaptureDevice) -> Capabilities {
        var c = Capabilities()
        c.bayer = photoOutput.availableRawPhotoPixelFormatTypes.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
        c.proRAW = photoOutput.isAppleProRAWSupported
        c.maxRes = Self.hasHighResSensor(device)
        if #available(iOS 18.0, *) { c.silentShutter = photoOutput.isShutterSoundSuppressionSupported }
        c.flash = device.hasFlash
        c.manualFocus = device.isLockingFocusWithCustomLensPositionSupported
        c.customWB = device.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        c.customExposure = device.isExposureModeSupported(.custom)
        let f = device.activeFormat
        c.isoRange = f.minISO...f.maxISO
        c.shutterRange = f.minExposureDuration.seconds...min(f.maxExposureDuration.seconds, 1.0)
        // What multi-frame capture this lens offers (Stacked RAW uses brackets).
        // With ProRAW on in the output (ProRAW mode, or Stacked RAW's comparison) the bracket
        // limit and the RAW formats may differ: log both, so the device tells us.
        let rawFormats = photoOutput.availableRawPhotoPixelFormatTypes.map(RawExposureCheck.fourCC).joined(separator: ", ")
        let semanticMattes = photoOutput.availableSemanticSegmentationMatteTypes.map(\.rawValue).joined(separator: ", ")
        Diag.log(.session, "brackets on \(device.localizedName): up to \(photoOutput.maxBracketedCapturePhotoCount) frames, "
                 + "lens stabilization \(photoOutput.isLensStabilizationDuringBracketedCaptureSupported ? "yes" : "no"), "
                 + "Bayer RAW \(c.bayer ? "yes" : "no"), ProRAW on output \(photoOutput.isAppleProRAWEnabled ? "yes" : "no"), "
                 + "RAW formats [\(rawFormats)], "
                 + "depth \(photoOutput.isDepthDataDeliverySupported ? "yes" : "no"), "
                 + "portrait matte \(photoOutput.isPortraitEffectsMatteDeliverySupported ? "yes" : "no"), "
                 + "semantic mattes [\(semanticMattes)]")
        let nearest = device.minimumFocusDistance >= 0 ? "\(device.minimumFocusDistance) mm" : "fixed"
        Diag.log(.session, "focus on \(device.localizedName): nearest \(nearest), "
                 + "manual focus \(c.manualFocus ? "yes" : "no")")
        return c
    }

    /// Saves whether the phone has ProRAW, from the main camera's photo output. Without it,
    /// photos are Bayer RAW and the pickers say why, instead of every shot falling back
    /// with a toast. Changing it reconfigures the session (ProRAW off in the output).
    private func learnProRAWSupport(_ supported: Bool) {
        guard settings.proRAWAvailable != supported else { return }
        Diag.log(.session, "ProRAW \(supported ? "available" : "not available on this iPhone: photos are Bayer RAW")")
        update { $0.proRAWAvailable = supported }
    }

    private func apply(capabilities c: Capabilities) {
        supportsBayerRAW = c.bayer
        supportsProRAW = c.proRAW
        supportsFlash = c.flash
        supportsManualFocus = c.manualFocus
        supportsCustomWB = c.customWB
        supportsCustomExposure = c.customExposure
        canSilenceShutter = c.silentShutter
        supportsMaxResolution = c.maxRes
        isoRange = c.isoRange
        shutterRange = c.shutterRange
    }

    /// The live view is Apple's processed video, never the RAW. Where the photo comes from
    /// the RAW alone, a plainer feed (video HDR off, global instead of local tone mapping)
    /// lets the film's un-render track it more closely. Elsewhere Apple's defaults return.
    /// `announce`: the switch was just flipped, so say on screen when this lens's format
    /// can't do the main part (global tone mapping) and the view barely changes.
    /// sessionQueue only.
    private func applyPlainLiveView(_ s: CameraSettings, announce: Bool = false) {
        let plain = s.wantsPlainLiveView
        withLockedDevice { d in
            let format = d.activeFormat
            if d.automaticallyAdjustsVideoHDREnabled == plain { d.automaticallyAdjustsVideoHDREnabled = !plain }
            if plain, format.isVideoHDRSupported, d.isVideoHDREnabled { d.isVideoHDREnabled = false }
            let global = plain && format.isGlobalToneMappingSupported
            if d.isGlobalToneMappingEnabled != global { d.isGlobalToneMappingEnabled = global }
            if plain || announce {
                Diag.log(.session, "plain live view \(plain ? "on" : "off"): look in viewfinder \(plain ? "off" : "on"), video HDR "
                         + "\(format.isVideoHDRSupported ? (d.isVideoHDREnabled ? "on" : "off") : "unsupported"), "
                         + "global tone mapping \(format.isGlobalToneMappingSupported ? (d.isGlobalToneMappingEnabled ? "on" : "off") : "unsupported")")
            }
        }
    }

    private func withLockedDevice(_ body: (AVCaptureDevice) -> Void) {
        guard let device else { return }
        do {
            try device.lockForConfiguration()
            body(device)
            device.unlockForConfiguration()
        } catch {
            post("Camera busy: \(error.localizedDescription)")
        }
    }

    private func post(_ message: String) {
        Diag.log(.session, message)
        DispatchQueue.main.async { self.toast = message }
    }

    // MARK: - Camera Control button (iPhone 16+)

    /// `zoom: false` leaves out the zoom slider (zoom is locked while shooting Bayer RAW).
    private func installCameraControls(device: AVCaptureDevice, zoom: Bool, wrapInConfiguration: Bool = true) {
        guard #available(iOS 18.0, *), session.supportsControls else { return }
        if wrapInConfiguration { session.beginConfiguration() }
        for control in session.controls { session.removeControl(control) }
        var controls: [AVCaptureControl] = [AVCaptureSystemExposureBiasSlider(device: device)]
        if zoom { controls.insert(AVCaptureSystemZoomSlider(device: device), at: 0) }
        for control in controls where session.canAddControl(control) {
            session.addControl(control)
        }
        session.setControlsDelegate(self, queue: sessionQueue)
        if wrapInConfiguration { session.commitConfiguration() }
    }

    // MARK: - Reset

    /// Puts one control back on automatic (the dial's "A", or double-tapping its cell).
    func resetToAuto(_ kind: DialKind) {
        switch kind {
        case .focus: setFocusAuto()
        case .wb: setWhiteBalance(.auto)
        case .iso: if exposureMode == .manual { setExposureMode(.shutterPriority) }
        case .shutter: setExposureMode(.auto)
        case .ev: setExposureBias(0)
        case .look: setCaptureLook(nil)
        }
    }

    // MARK: - Capture look

    /// ProRAW is switched on in the photo output while it's what we'll capture, and while
    /// Stacked RAW also takes a ProRAW to compare (`CameraSettings.proRAWOnOutput`: why
    /// the second is safe). It's never off while `shootsProRAW`.
    static func proRAWActive(_ s: CameraSettings) -> Bool {
        s.proRAWOnOutput
    }

    /// The look new shots start with. Every shot keeps its RAW, so the look stays editable.
    func setCaptureLook(_ id: String?) {
        update { $0.captureLook = (id == nil || id == "none") ? nil : id }
    }

    /// Tapping the top-bar GPS icon toggles geotagging on or off.
    func toggleLocation() {
        haptic(.light)
        let turningOn = !settings.saveLocation
        update { $0.saveLocation = turningOn }
        toast = Self.locationToggleToast(turningOn: turningOn, fix: location.fix)
    }

    static func locationToggleToast(turningOn: Bool, fix: LocationTagger.Fix) -> String {
        guard turningOn else { return "GPS off" }
        if case .denied = fix {
            return "Location access is off — enable it in Settings to geotag"
        }
        return "GPS on"
    }

    // MARK: - Lens & zoom

    func select(lens: Lens) {
        closeFocusAvoidedZoom = nil
        guard lens != currentLens else {
            // Tapping the chosen chip while pinched (1.5×) goes back to its own zoom (1×),
            // like the Camera app.
            guard LensZoom.tapResets(zoomFactor: zoomFactor, lensZoom: lens.zoom), !allLensesActive else { return }
            haptic(.light)
            rampZoom(to: lens.zoom)
            return
        }
        haptic(.light)
        if let current = currentLens, current.device == lens.device {
            // Same glass, different crop — ramp the zoom so it glides.
            currentLens = lens
            rampZoom(to: lens.zoom)
            return
        }
        // Manual focus position doesn't translate across lenses.
        if focusMode != .auto { focusMode = .auto }
        aeafLocked = false
        reconfigure(settings, lens: lens)
    }

    /// Glides the current device's zoom to `zoom` (a lens chip), rather than jumping.
    private func rampZoom(to zoom: CGFloat) {
        zoomFactor = zoom
        sessionQueue.async {
            self.withLockedDevice { d in
                d.ramp(toVideoZoomFactor: max(d.minAvailableVideoZoomFactor, min(zoom, d.maxAvailableVideoZoomFactor)), withRate: 12)
            }
        }
    }

    func flipCamera() {
        let wantFront = currentLens?.position != .front
        let target = wantFront
            ? lenses.first { $0.position == .front }
            : lenses.first { $0.position == .back && $0.device.deviceType == .builtInWideAngleCamera && $0.zoom == 1 }
        if let target { select(lens: target) }
    }

    /// The zoom the chosen chip shows, relative to the main lens (1.4 on the 1× lens, 2.5 on the 2).
    var relativeZoom: CGFloat {
        guard let lens = currentLens else { return 1 }
        return lens.relativeZoom / lens.zoom * zoomFactor
    }

    /// A pinch asked for while the last one was switching lenses, applied once it's done.
    @ObservationIgnored private var pendingRelativeZoom: CGFloat?

    /// Pinch zoom, relative to the main lens, like the Camera app: pinching past a lens's number
    /// moves to that lens (1× → 2 at 2×, back to 1× below 2, to 0.5 below 1) instead of only
    /// cropping the one you're on, so 2× is the real telephoto. Switching glass blurs for a
    /// moment like tapping its chip; Apple's own app hides that by running every lens at once,
    /// which costs the per-lens manual controls and Bayer RAW (see CLAUDE.md).
    func setRelativeZoom(_ requested: CGFloat) {
        guard !settings.zoomLocked, !allLensesActive, let current = currentLens else { return }
        let glass = lenses.filter { $0.position == current.position && !$0.device.isVirtualDevice }
            .sorted { $0.relativeZoom < $1.relativeZoom }
        guard let currentIndex = glass.firstIndex(of: current) else { return }
        let zooms = glass.map(\.relativeZoom)
        let z = LensZoom.clampPinch(requested, lensZooms: zooms)
        if isSwitchingLens {
            pendingRelativeZoom = z
            return
        }
        let maxSwitch = closeFocusAvoidedZoom.map { $0 - 0.001 }
        let target = glass[LensZoom.lensIndex(for: z, lensZooms: zooms, current: currentIndex, maxSwitchZoom: maxSwitch)]
        let factor = z / target.relativeZoom * target.zoom
        if target == current {
            setDeviceZoom(factor)
        } else if target.device == current.device {
            // The main lens's 2× crop: same glass, so only the chip changes.
            currentLens = target
            setDeviceZoom(factor)
        } else {
            haptic(.light)
            if focusMode != .auto { focusMode = .auto }
            aeafLocked = false
            Diag.log(.session, String(format: "pinch to %.1f× switches to the %@ lens", z, LensZoom.label(target.relativeZoom)))
            reconfigure(settings, lens: target, zoom: factor)
        }
    }

    private func setDeviceZoom(_ factor: CGFloat) {
        zoomFactor = factor
        sessionQueue.async {
            self.withLockedDevice { d in
                d.videoZoomFactor = max(d.minAvailableVideoZoomFactor, min(factor, min(d.maxAvailableVideoZoomFactor, 15)))
            }
        }
    }

    /// The back camera is running as all lenses at once.
    var allLensesActive: Bool { currentLens?.device.isVirtualDevice == true }

    /// Back to 1× when Bayer RAW turns on.
    private func enforceZoomLock() {
        // The virtual device's 1.0 is the ultra wide: its zoom stays on the main camera.
        guard !allLensesActive else { return }
        if let lens = currentLens, lens.zoom != 1, let base = baseLens(of: lens) {
            select(lens: base)   // same glass: ramps the crop back to 1×
            return
        }
        guard abs(zoomFactor - 1) > 0.001 else { return }
        zoomFactor = 1
        sessionQueue.async {
            self.withLockedDevice { d in d.ramp(toVideoZoomFactor: max(d.minAvailableVideoZoomFactor, 1), withRate: 16) }
        }
    }

    // MARK: - Exposure

    func setExposureMode(_ mode: ExposureMode, shutter forcedShutter: Double? = nil) {
        exposureMode = mode
        if let forcedShutter { shutter = forcedShutter }
        let (i, s, b) = (iso, shutter, exposureBias)
        sessionQueue.async { self.applyExposure(mode: mode, iso: i, shutter: s, bias: b) }
        pushRendererConfig()
    }

    func setISO(_ value: Float) {
        iso = value
        if exposureMode == .auto { exposureMode = .manual }
        if exposureMode == .shutterPriority { exposureMode = .manual }
        let (m, s, b) = (exposureMode, shutter, exposureBias)
        sessionQueue.async { self.applyExposure(mode: m, iso: value, shutter: s, bias: b) }
    }

    func setShutter(_ seconds: Double) {
        shutter = seconds
        if exposureMode == .auto { exposureMode = .shutterPriority }
        let (m, i, b) = (exposureMode, iso, exposureBias)
        sessionQueue.async { self.applyExposure(mode: m, iso: i, shutter: seconds, bias: b) }
    }

    func setExposureBias(_ ev: Float) {
        exposureBias = ev
        let (m, i, s) = (exposureMode, iso, shutter)
        sessionQueue.async { self.applyExposure(mode: m, iso: i, shutter: s, bias: ev) }
    }

    private func applyExposure(mode: ExposureMode, iso: Float, shutter: Double, bias: Float) {
        withLockedDevice { d in
            let f = d.activeFormat
            switch mode {
            case .auto:
                if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                d.setExposureTargetBias(max(d.minExposureTargetBias, min(bias, d.maxExposureTargetBias)), completionHandler: nil)
            case .shutterPriority, .manual:
                guard d.isExposureModeSupported(.custom) else { return }
                _ = f
                let (duration, clampedISO) = Self.safeExposure(d, seconds: shutter, iso: iso)
                d.setExposureModeCustom(duration: duration, iso: clampedISO, completionHandler: nil)
            }
        }
    }

    /// Clamps to the *current* format's limits, comparing in CMTime. AVFoundation raises
    /// (crashes) for out-of-range values, and both the UI's cached ranges and a rounded
    /// CMTime can land just outside them right after a lens or format change.
    static func safeExposure(_ d: AVCaptureDevice, seconds: Double, iso: Float) -> (CMTime, Float) {
        let f = d.activeFormat
        var duration = CMTime(seconds: seconds, preferredTimescale: 1_000_000_000)
        duration = CMTimeMaximum(duration, f.minExposureDuration)
        duration = CMTimeMinimum(duration, f.maxExposureDuration)
        let clampedISO = max(f.minISO, min(iso, f.maxISO))
        return (duration, clampedISO)
    }

    /// Shutter priority: hold the shutter, float ISO against the meter.
    private func shutterPriorityStep(offset: Float) {
        let error = offset - exposureBias
        guard abs(error) > 0.08, Date().timeIntervalSince(lastISOAdjust) > 0.09 else { return }
        lastISOAdjust = Date()
        let target = iso * powf(2, -error * 0.6)
        let clamped = max(isoRange.lowerBound, min(target, isoRange.upperBound))
        guard abs(clamped - iso) / iso > 0.02 else { return }
        iso = clamped
        let s = shutter
        sessionQueue.async {
            self.withLockedDevice { d in
                guard d.exposureMode == .custom else { return }
                let (duration, safeISO) = Self.safeExposure(d, seconds: s, iso: clamped)
                d.setExposureModeCustom(duration: duration, iso: safeISO, completionHandler: nil)
            }
        }
    }

    // MARK: - Focus

    func setFocusAuto() {
        focusMode = .auto
        aeafLocked = false
        sessionQueue.async { self.applyFocus(mode: .auto, lensPosition: 0) }
        pushRendererConfig()
    }

    func setManualFocus(_ position: Float) {
        focusMode = .manual
        aeafLocked = false
        lensPosition = position
        sessionQueue.async { self.applyFocus(mode: .manual, lensPosition: position) }
        pushRendererConfig()
    }

    private func applyFocus(mode: FocusMode, lensPosition: Float) {
        withLockedDevice { d in
            switch mode {
            case .auto:
                if d.isFocusModeSupported(.continuousAutoFocus) {
                    if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                    d.focusMode = .continuousAutoFocus
                }
                if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) }
            case .manual:
                if d.isLockingFocusWithCustomLensPositionSupported {
                    d.setFocusModeLocked(lensPosition: max(0, min(lensPosition, 1)), completionHandler: nil)
                }
            case .locked:
                if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
            }
        }
    }

    /// Tap: focus + meter at a point. `devicePoint` is in sensor coordinates (0–1, landscape).
    func focus(at devicePoint: CGPoint, lock: Bool) {
        if focusMode == .manual && !lock { return }
        focusMode = lock ? .locked : .auto
        aeafLocked = lock
        haptic(lock ? .medium : .light)
        let mode = exposureMode
        Diag.log(.capture, "tap focus\(lock ? " + lock" : "") at (\(String(format: "%.2f, %.2f", devicePoint.x, devicePoint.y))), "
                 + "zoom \(String(format: "%.2f", zoomFactor)), lens position \(String(format: "%.2f", lensPosition))")
        sessionQueue.async {
            self.withLockedDevice { d in
                if d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.autoFocus) {
                    d.focusPointOfInterest = devicePoint
                    d.focusMode = .autoFocus
                }
                if mode == .auto, d.isExposurePointOfInterestSupported, d.isExposureModeSupported(.autoExpose) {
                    d.exposurePointOfInterest = devicePoint
                    d.exposureMode = lock ? .autoExpose : .continuousAutoExposure
                }
                d.isSubjectAreaChangeMonitoringEnabled = !lock
            }
        }
    }

    private func subjectAreaChanged() {
        DispatchQueue.main.async {
            guard !self.aeafLocked, self.focusMode == .auto else { return }
            self.sessionQueue.async { self.applyFocus(mode: .auto, lensPosition: 0) }
        }
    }

    // MARK: - White balance

    func setWhiteBalance(_ mode: WhiteBalanceMode) {
        whiteBalance = mode
        sessionQueue.async { self.applyWhiteBalance(mode) }
    }

    private func applyWhiteBalance(_ mode: WhiteBalanceMode) {
        withLockedDevice { d in
            switch mode {
            case .auto:
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            case .kelvin, .picked:
                guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
                var tint: Float = 0
                if case .picked(_, let t) = mode { tint = t }
                let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: mode.kelvin ?? 5500, tint: tint)
                var g = d.deviceWhiteBalanceGains(for: tt)
                let maxGain = d.maxWhiteBalanceGain
                g.redGain = max(1, min(g.redGain, maxGain))
                g.greenGain = max(1, min(g.greenGain, maxGain))
                g.blueGain = max(1, min(g.blueGain, maxGain))
                d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
            }
        }
    }

    /// The eyedropper: makes what's under `point` (a share of the viewfinder, 0…1 from the
    /// top left) neutral by correcting today's gains (`WhiteBalancePick`), then checks the
    /// live frame once it has settled and refines up to twice.
    func pickWhiteBalance(at point: CGPoint) {
        pickingWhiteBalance = false
        guard settings.wbEyedropper else { return }
        guard supportsCustomWB else { toast = "This lens can't set white balance"; return }
        refineWhiteBalance(at: point, pass: 0)
    }

    private func refineWhiteBalance(at point: CGPoint, pass: Int) {
        renderer.sampleClean(at: point) { [weak self] rgb in
            guard let self else { return }
            guard let rgb else {
                DispatchQueue.main.async { self.toast = "No picture to pick from" }
                return
            }
            let (r, g, b) = (rgb.x, rgb.y, rgb.z)
            if pass == 0, let problem = WhiteBalancePick.problem(r: r, g: g, b: b) {
                DispatchQueue.main.async {
                    self.toast = problem == .blown ? "That's too bright — pick a lit grey or white, not a highlight"
                                                   : "That's too dark — pick a lit grey or white"
                    self.haptic(.rigid)
                }
                return
            }
            let residual = WhiteBalancePick.residual(r: r, g: g, b: b)
            Diag.log(.capture, String(format: "white balance pick pass %d: sample r %.4f g %.4f b %.4f, off neutral %.1f%%",
                                      pass, r, g, b, residual * 100))
            if pass > 0 && residual < WhiteBalancePick.tolerance { return }
            self.sessionQueue.async {
                self.withLockedDevice { d in
                    guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return }
                    let now = d.deviceWhiteBalanceGains
                    let c = WhiteBalancePick.corrected(.init(red: now.redGain, green: now.greenGain, blue: now.blueGain),
                                                       r: r, g: g, b: b, maxGain: d.maxWhiteBalanceGain)
                    let gains = AVCaptureDevice.WhiteBalanceGains(redGain: c.red, greenGain: c.green, blueGain: c.blue)
                    let tt = d.temperatureAndTintValues(for: gains)
                    d.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                    let kelvin = (min(max(tt.temperature, 2000), 12000) / 50).rounded() * 50
                    Diag.log(.capture, String(format: "white balance picked: %.0f K, tint %+.1f (gains R %.3f G %.3f B %.3f)",
                                              tt.temperature, tt.tint, c.red, c.green, c.blue))
                    DispatchQueue.main.async {
                        self.whiteBalance = .picked(kelvin: kelvin, tint: tt.tint)
                        self.measuredKelvin = kelvin
                        if pass == 0 {
                            self.haptic(.medium)
                            self.toast = String(format: "White balance %.0f K, tint %+.0f", kelvin, tt.tint)
                        }
                    }
                }
                // Let the gains reach the video, then check the same spot again.
                if pass < 2 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        guard case .picked = self.whiteBalance else { return }
                        self.refineWhiteBalance(at: point, pass: pass + 1)
                    }
                }
            }
        }
    }

    // MARK: - Metering readouts

    private func startMetering() {
        meterTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in self?.meterTick() }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private struct MeterSample {
        var offset: Float
        var iso: Float
        var duration: Double
        var lensPosition: Float
        var kelvin: Float?
        var zoom: CGFloat
        var aperture: Float
        var bias: Float
    }

    /// 15×/s readouts. The device is sampled on `sessionQueue`: AVCaptureDevice getters take
    /// locks that `commitConfiguration()` holds, so reading them on main froze touches for
    /// as long as a reconfigure took.
    private func meterTick() {
        guard !meterSampling else { return }   // previous sample still waiting on a busy queue
        meterSampling = true
        let wantsKelvin = whiteBalance == .auto
        sessionQueue.async {
            guard let d = self.device else {
                DispatchQueue.main.async { self.meterSampling = false }
                return
            }
            var kelvin: Float?
            if wantsKelvin, d.whiteBalanceMode != .locked {
                let gains = d.deviceWhiteBalanceGains
                let maxGain = d.maxWhiteBalanceGain
                if gains.redGain >= 1, gains.greenGain >= 1, gains.blueGain >= 1,
                   gains.redGain <= maxGain, gains.greenGain <= maxGain, gains.blueGain <= maxGain {
                    kelvin = d.temperatureAndTintValues(for: gains).temperature
                }
            }
            let sample = MeterSample(
                offset: d.exposureTargetOffset,
                iso: d.iso,
                duration: d.exposureDuration.seconds,
                lensPosition: d.lensPosition,
                kelvin: kelvin,
                zoom: d.videoZoomFactor,
                aperture: d.lensAperture,
                bias: d.exposureTargetBias)
            DispatchQueue.main.async {
                self.meterSampling = false
                self.apply(meter: sample)
            }
        }
    }

    private func apply(meter m: MeterSample) {
        if abs(m.offset - meterOffset) > 0.03 { meterOffset = m.offset }
        switch exposureMode {
        case .auto:
            if abs(m.iso - iso) > 0.5 { iso = m.iso }
            if m.duration.isFinite, abs(m.duration - shutter) / max(shutter, 1e-6) > 0.01 { shutter = m.duration }
        case .shutterPriority:
            shutterPriorityStep(offset: m.offset)
        case .manual:
            break
        }
        if focusMode != .manual, abs(m.lensPosition - lensPosition) > 0.005 { lensPosition = m.lensPosition }
        noteNearestFocus(m)
        if whiteBalance == .auto, let k = m.kelvin, abs(k - measuredKelvin) > 25 { measuredKelvin = k }
        if !isSwitchingLens, abs(m.zoom - zoomFactor) > 0.01 { zoomFactor = m.zoom }
        if !isSwitchingLens { updateViewfinderMatch(m) }
    }

    /// Lens position 0 is the nearest this lens focuses. Autofocus resting there means the
    /// subject is closer than the lens can focus: on a telephoto (whose limit is far longer
    /// than the main camera's) that offers the main lens instead.
    private func noteNearestFocus(_ m: MeterSample) {
        let watching = focusMode != .manual && !isSwitchingLens && currentLens != nil
        switch nearFocus.update(lensPosition: watching ? m.lensPosition : nil, now: Date()) {
        case .reachedNearest:
            let lens = currentLens.map { "\(LensZoom.label($0.relativeZoom))× lens" } ?? "lens"
            Diag.log(.capture, "autofocus at its nearest on the \(lens) (zoom \(String(format: "%.2f", m.zoom))): "
                     + "the subject may be too close for it")
        case .tooClose:
            if let lens = currentLens, lens.device.deviceType == .builtInTelephotoCamera { tooCloseLens = lens }
        case .cleared:
            tooCloseLens = nil
        case nil:
            break
        }
    }

    /// The telephoto can't focus this close: the main lens, cropped to the same framing.
    /// Apple's Camera does this by itself; here it's a tap, since the crop has less detail.
    /// Tapping the telephoto's chip goes back to it.
    func useMainLensForCloseFocus() {
        guard let tele = tooCloseLens, tele == currentLens, !settings.zoomLocked,
              let main = lenses.first(where: {
                  $0.position == tele.position && $0.device.deviceType == .builtInWideAngleCamera && $0.zoom == 1
              }) else { return }
        let zoom = min(relativeZoom, 15 * main.relativeZoom / main.zoom)
        let factor = zoom / main.relativeZoom * main.zoom
        tooCloseLens = nil
        closeFocusAvoidedZoom = tele.relativeZoom
        haptic(.light)
        if focusMode != .auto { focusMode = .auto }
        aeafLocked = false
        Diag.log(.session, String(format: "too close for the %@ lens: the 1× lens cropped to %.1f×",
                                  LensZoom.label(tele.relativeZoom), zoom))
        reconfigure(settings, lens: main, zoom: factor)
    }

    // MARK: - Heat

    private func thermalChanged() {
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        guard hot != isHot else { return }
        isHot = hot
        pushRendererConfig()
        toast = hot ? "Phone is hot — peaking, zebras & histogram paused" : "Cooled down — assists back on"
    }

    // MARK: - Photo capture

    func shutterPressed() {
        if countdown != nil {
            countdownTask?.cancel()
            countdown = nil
            return
        }
        if settings.selfTimer != .off {
            let seconds = settings.selfTimer.rawValue
            countdownTask = Task { @MainActor in
                for remaining in stride(from: seconds, to: 0, by: -1) {
                    self.countdown = remaining
                    self.haptic(.light)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled { return }
                }
                self.countdown = nil
                self.capturePhoto()
            }
        } else {
            capturePhoto()
        }
    }

    // MARK: - Burst

    /// Hold the shutter: fires processed (non-RAW), fast-prioritized frames as quickly as
    /// the pipeline keeps up, without ever queueing a backlog.
    func startBurst() {
        // Every photo is a RAW now; RAW can't burst. Holding the shutter does nothing.
        guard Self.burstEnabled else { return }
        guard countdown == nil else { return }
        burstTimer?.invalidate()
        burstCount = 0
        fireBurstShot()
        let timer = Timer(timeInterval: 0.11, repeats: true) { [weak self] _ in self?.fireBurstShot() }
        RunLoop.main.add(timer, forMode: .common)
        burstTimer = timer
    }

    func stopBurst() {
        burstTimer?.invalidate()
        burstTimer = nil
        if burstCount > 1 { toast = "Burst: \(burstCount) shots" }
        burstCount = 0
    }

    static let burstEnabled = false

    private func fireBurstShot() {
        guard burstCount < 60 else { stopBurst(); return }
        guard capturesInFlight < 4 else { return }
        burstCount += 1
        capturePhoto(burst: true)
    }

    /// The photo's rotation angle. The rotation coordinator follows iOS's device orientation,
    /// which stays portrait with Rotation Lock on (the owner: "horizontal/vertical switching
    /// still doesn't work"), so a landscape shot came out portrait while the icons, which
    /// read gravity, showed landscape. When the two disagree, gravity wins: on the back camera
    /// rotated counter-clockwise (+90, top to the left) the sensor is upright at 0°, clockwise
    /// at 180°; the front camera's sensor faces the other way, so those swap.
    static func captureRotation(coordinator: CGFloat?, held: Double, front: Bool) -> CGFloat {
        let fromGravity: CGFloat
        switch held {
        case 90: fromGravity = front ? 180 : 0
        case -90: fromGravity = front ? 0 : 180
        default: fromGravity = 90
        }
        guard let coordinator else { return fromGravity }
        let coordinatorLandscape = abs(coordinator - 90) > 45 && abs(coordinator - 270) > 45
        let heldLandscape = held != 0
        return coordinatorLandscape == heldLandscape ? coordinator : fromGravity
    }

    private func capturePhoto(burst: Bool = false) {
        let s = settings
        // One stack at a time: each holds a few hundred MB until it's merged.
        let stacking = s.rawStack && !burst
        if stacking {
            guard !stackBusy else {
                toast = "Still merging the last stack"
                return
            }
            stackBusy = true
        }
        capturesInFlight += 1
        haptic(burst ? .soft : .medium)
        let held = heldOrientation
        let isFront = currentLens?.position == .front
        let place = s.saveLocation ? location.snapshot() : nil
        if s.exposureWarnings {
            Diag.log(.capture, String(format: "live exposure at the shutter: %.1f%% blown, %.0f%% crushed (video)",
                                      liveExposure.clipped * 100, liveExposure.crushed * 100))
        }
        let look = s.startingGrade
        let lookID = s.activeLook
        let saveHandler = resolvedSaveHandler()
        // Protect highlights: the stops this stack goes under (Auto reads the live view).
        let protect = stacking ? HighlightProtect.stops(setting: s.rawStackProtect, blown: liveExposure.clipped) : 0
        if stacking {
            Diag.log(.capture, String(format: "protect highlights: %@ → %d stops (live view %.2f%% blown)",
                                      HighlightProtect.label(s.rawStackProtect), protect, liveExposure.clipped * 100))
        }
        sessionQueue.async {
            guard let device = self.device, self.session.outputs.contains(self.photoOutput) else {
                DispatchQueue.main.async {
                    if stacking { self.stackBusy = false }
                    self.captureFinished()
                }
                return
            }
            let coordinator = self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
            let rotation = Self.captureRotation(coordinator: coordinator, held: held, front: isFront)
            Diag.log(.capture, "orientation at the shutter: capture rotation \(Int(rotation))° (90 = portrait, 0/180 = landscape); "
                     + "coordinator \(coordinator.map { "\(Int($0))°" } ?? "none"), held \(MotionManager.name(held))")
            if let connection = self.photoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(rotation) {
                connection.videoRotationAngle = rotation
            }
            if !burst, s.allLenses, device.isVirtualDevice, self.photoOutput.isVirtualDeviceConstituentPhotoDeliveryEnabled {
                var plan = PhotoPlan()
                plan.location = place
                plan.look = look
                if self.captureAllLenses(plan: plan, settings: s, device: device, stacking: stacking) { return }
            } else if !burst, s.allLenses, device.isVirtualDevice {
                // Say so instead of quietly taking one photo.
                Diag.error(.capture, "all lenses: constituent delivery is off (supported "
                           + "\(self.photoOutput.isVirtualDeviceConstituentPhotoDeliverySupported), ProRAW "
                           + "\(self.photoOutput.isAppleProRAWEnabled)); one ordinary photo")
                DispatchQueue.main.async { self.toast = "This iPhone can't shoot all lenses at once here: one photo" }
            }
            var (avSettings, plan) = self.makePhotoSettings(s, device: device, burst: burst, protect: protect)
            plan.location = place
            plan.look = look
            plan.captureLookID = lookID
            if plan.stackFrames > 0 {
                // The ProRAW to compare, built first so a refused stack can still save it.
                let comparison = plan.compareProRAW ? self.makeComparisonSettings(s, device: device) : nil
                if plan.compareProRAW && comparison == nil {
                    Diag.error(.capture, "stack compare: no ProRAW format on the output; stacking without it")
                }
                if self.captureStack(plan: plan, settings: s, device: device, template: avSettings,
                                     comparison: comparison) { return }
                plan.stackFrames = 0
                plan.compareProRAW = false
                if let comparison {
                    // The brackets were refused with ProRAW on in the output: the ProRAW is
                    // still the moment, so it's the shot.
                    Diag.error(.capture, "stack: couldn't run with ProRAW on in the output; saving the ProRAW only")
                    avSettings = comparison
                    plan.rawKind = .proRAW
                    plan.fallbackNote = "Stacking couldn't run with ProRAW on: saved the ProRAW only"
                } else {
                    // The brackets were refused: one ordinary frame instead (already planned).
                    plan.fallbackNote = "Couldn't stack on this lens: one frame"
                }
            }
            let id = avSettings.uniqueID
            let processor = PhotoCaptureProcessor(
                plan: plan,
                savePhoto: saveHandler,
                willCapture: { [weak self] in self?.shutterBlink += 1 },
                thumbnail: { [weak self] image in
                    self?.lastThumbnail = image
                    self?.lastThumbnailDate = Date()
                },
                completion: { [weak self] message, shotID in
                    if let shotID {
                        Diag.log(.save, "saved \(shotID.uuidString.prefix(8))\(message.map { " · " + $0 } ?? "")")
                    } else {
                        Diag.error(.save, "not saved: \(message ?? "no reason")")
                    }
                    guard let self else { return }
                    self.sessionQueue.async { self.inFlight[id] = nil }
                    DispatchQueue.main.async {
                        if let shotID {
                            self.lastSavedShotID = shotID
                            #if !APP_EXTENSION
                            if s.autoExport {
                                Task { @MainActor in
                                    await ShotExporter.autoExport(shotID, store: ShotStore.shared, options: .init(s))
                                }
                            }
                            #endif
                        } else {
                            // Nothing was saved: don't keep showing a thumbnail of it, and
                            // let a viewer waiting on "Saving…" stop waiting.
                            self.lastThumbnail = nil
                            self.lastSavedShotID = nil
                        }
                        if stacking { self.stackBusy = false }
                        self.captureFinished()
                        if let message { self.toast = message }
                    }
                })
            self.inFlight[id] = processor
            self.photoOutput.capturePhoto(with: avSettings, delegate: processor)
        }
    }

    // MARK: - All lenses at once

    /// One request, one photo from each back camera (constituent photo delivery), in the
    /// best format that hasn't failed since the last reconfigure: ProRAW, then HEIF/JPEG.
    /// Returns false, having fired nothing, if every format is refused, so the caller takes
    /// an ordinary shot on the virtual device. Session queue.
    private func captureAllLenses(plan: PhotoPlan, settings s: CameraSettings, device: AVCaptureDevice,
                                  stacking: Bool) -> Bool {
        let proRAWType = photoOutput.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let hevc = photoOutput.availablePhotoCodecTypes.contains(.hevc)
        let formats = AllLenses.formats(proRAW: proRAWType != nil && photoOutput.isAppleProRAWEnabled, hevc: hevc,
                                        failed: allLensesFailed)
        let constituents = device.constituentDevices
        let zooms = constituentZooms()
        Diag.log(.capture, Self.exposureReport(device))
        for format in formats {
            let photoSettings: AVCapturePhotoSettings
            switch format {
            case .proRAW:
                guard let proRAWType else { continue }
                photoSettings = AVCapturePhotoSettings(rawPixelFormatType: proRAWType)
            case .heif:
                photoSettings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            case .jpeg:
                photoSettings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            }
            let processor = AllLensesCaptureProcessor(
                plan: plan, format: format, zooms: zooms,
                willCapture: { [weak self] in self?.shutterBlink += 1 },
                thumbnail: { [weak self] image in
                    self?.lastThumbnail = image
                    self?.lastThumbnailDate = Date()
                },
                completion: { [weak self] message, ids, mainID, formatFailed in
                    guard let self else { return }
                    let id = photoSettings.uniqueID
                    self.sessionQueue.async {
                        self.inFlightAllLenses[id] = nil
                        if formatFailed { self.allLensesFailed.insert(format) }
                    }
                    Diag.log(.save, "all lenses: saved \(ids.count)\(message.map { " · " + $0 } ?? "")")
                    DispatchQueue.main.async {
                        if let mainID {
                            // The main lens's shot is the one the thumbnail opens.
                            self.lastSavedShotID = mainID
                            #if !APP_EXTENSION
                            if s.autoExport {
                                Task { @MainActor in
                                    for id in ids { await ShotExporter.autoExport(id, store: ShotStore.shared, options: .init(s)) }
                                }
                            }
                            #endif
                        } else {
                            self.lastThumbnail = nil
                            self.lastSavedShotID = nil
                        }
                        if stacking { self.stackBusy = false }
                        self.captureFinished()
                        if let message { self.toast = formatFailed ? message + "; next shot tries another format" : message }
                    }
                })
            let refused = PSCatchException {
                photoSettings.virtualDeviceConstituentPhotoDeliveryEnabledDevices = constituents
                let wanted = AVCapturePhotoOutput.QualityPrioritization.balanced
                let most = self.photoOutput.maxPhotoQualityPrioritization
                photoSettings.photoQualityPrioritization = wanted.rawValue <= most.rawValue ? wanted : most
                if #available(iOS 18.0, *), self.photoOutput.isShutterSoundSuppressionSupported {
                    photoSettings.isShutterSoundSuppressionEnabled = !s.shutterSound
                }
                if let preview = photoSettings.availablePreviewPhotoPixelFormatTypes.first {
                    photoSettings.previewPhotoFormat = [
                        kCVPixelBufferPixelFormatTypeKey as String: preview,
                        kCVPixelBufferWidthKey as String: 1440,
                        kCVPixelBufferHeightKey as String: 1440,
                    ]
                }
                self.inFlightAllLenses[photoSettings.uniqueID] = processor
                self.photoOutput.capturePhoto(with: photoSettings, delegate: processor)
            }
            if let refused {
                inFlightAllLenses[photoSettings.uniqueID] = nil
                allLensesFailed.insert(format)
                Diag.error(.capture, "all lenses: \(format.label) refused (\(refused.name.rawValue): \(refused.reason ?? "no reason"))")
                continue
            }
            Diag.log(.capture, "all lenses: \(constituents.count) lenses as \(format.label)")
            return true
        }
        Diag.error(.capture, "all lenses: every format refused; one ordinary photo")
        return false
    }

    // MARK: - Stacked RAW

    /// Fires a stacked capture: `plan.stackFrames` Bayer RAW frames at the exposure the
    /// camera has right now, in manual-exposure brackets fired back to back, merged into one
    /// DNG (`StackCaptureProcessor`). Returns false, having fired nothing, if AVFoundation
    /// refuses the brackets (an Objective-C exception, caught), so the caller can take an
    /// ordinary shot. Session queue.
    ///
    /// With `comparison` (Stacked RAW's "Also shoot ProRAW to compare"), one ordinary ProRAW
    /// is queued right behind the last bracket, so the stack's frames stay back to back and
    /// the ProRAW follows as closely as the camera allows. If AVFoundation refuses it there,
    /// or the stack ends early, it's fired once the stack's frames are in. It's saved as its
    /// own shot (`Shot.compareOf` = the stack's id), never the thumbnail's.
    private func captureStack(plan: PhotoPlan, settings s: CameraSettings, device: AVCaptureDevice,
                              template: AVCapturePhotoSettings, comparison: AVCapturePhotoSettings? = nil) -> Bool {
        let limit = photoOutput.maxBracketedCapturePhotoCount
        let sizes = RawStackFrames.brackets(frames: plan.stackFrames, max: limit)
        guard let rawType = photoOutput.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }),
              !sizes.isEmpty else { return false }
        // Every frame at the same exposure: what the camera (auto or manual) has now, less
        // Protect highlights' stops (shutter first, then ISO; the DNG's baseline pays it back).
        var plan = plan
        let meteredSeconds = device.exposureDuration.seconds
        let meteredISO = Double(device.iso)
        let format = device.activeFormat
        let shot = HighlightProtect.split(duration: meteredSeconds, iso: meteredISO, stops: Double(plan.protectStops),
                                          minDuration: format.minExposureDuration.seconds, minISO: Double(format.minISO))
        plan.underexposure = shot.achieved
        let duration = plan.protectStops > 0
            ? CMTime(seconds: shot.duration, preferredTimescale: 1_000_000_000) : device.exposureDuration
        let iso = plan.protectStops > 0 ? Float(shot.iso) : device.iso
        if plan.protectStops > 0 {
            Diag.log(.capture, String(format: "stack: protect highlights %d stops: metered 1/%.0f s ISO %.0f → shot 1/%.0f s ISO %.0f (−%.2f EV)",
                                      plan.protectStops, meteredSeconds > 0 ? 1 / meteredSeconds : 0, meteredISO,
                                      shot.duration > 0 ? 1 / shot.duration : 0, shot.iso, shot.achieved))
        }
        Diag.log(.capture, String(format: "stack: %d frames in brackets %@ (limit %d) at 1/%.0f s, ISO %.0f; ProRAW on output %@, compare %@",
                                  plan.stackFrames, sizes.map(String.init).joined(separator: "+"), limit,
                                  duration.seconds > 0 ? 1 / duration.seconds : 0, iso,
                                  photoOutput.isAppleProRAWEnabled ? "yes" : "no", comparison == nil ? "no" : "yes"))
        var requests: [AVCapturePhotoSettings] = []
        let built = PSCatchException {
            for (k, n) in sizes.enumerated() {
                let frames = (0..<n).map { _ in
                    AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(exposureDuration: duration, iso: iso)
                }
                let b = AVCapturePhotoBracketSettings(rawPixelFormatType: rawType, processedFormat: nil, bracketedSettings: frames)
                b.photoQualityPrioritization = .speed
                b.maxPhotoDimensions = template.maxPhotoDimensions
                if self.photoOutput.isLensStabilizationDuringBracketedCaptureSupported { b.isLensStabilizationEnabled = true }
                if #available(iOS 18.0, *), self.photoOutput.isShutterSoundSuppressionSupported {
                    b.isShutterSoundSuppressionEnabled = template.isShutterSoundSuppressionEnabled
                }
                // The first bracket's first frame carries the quick preview (thumbnail).
                if k == 0, let preview = template.previewPhotoFormat { b.previewPhotoFormat = preview }
                requests.append(b)
            }
        }
        if let built {
            Diag.error(.capture, "stack: brackets refused (\(built.name.rawValue): \(built.reason ?? "no reason"))")
            return false
        }

        var firstFired = false
        var refusedFirst = false
        // The comparison ProRAW (session queue): fired once, at most two tries.
        var comparisonFired = false
        var comparisonTries = 0
        let clock = StackCompareClock()
        let fireComparison: (_ when: String) -> Bool = { [weak self] when in
            guard let self, let comparison else { return true }
            if comparisonFired { return true }
            // A settings object is used once: a retry gets a fresh copy.
            comparisonTries += 1
            let request = comparisonTries == 1 ? comparison : AVCapturePhotoSettings(from: comparison)
            var cplan = plan
            cplan.rawKind = .proRAW
            cplan.stackFrames = 0
            cplan.compareProRAW = false
            cplan.fallbackNote = nil
            cplan.shotID = UUID()
            cplan.compareOf = plan.shotID
            // Older than the stack (stored once merged), so the stack is the newest shot and
            // the comparison sits right before it in the viewer.
            cplan.captured = Date()
            let id = request.uniqueID
            let stackID = plan.shotID
            let processor = PhotoCaptureProcessor(
                plan: cplan,
                savePhoto: self.resolvedSaveHandler(),
                willCapture: {},
                thumbnail: { _ in },
                completion: { [weak self] message, shotID in
                    if let shotID {
                        Diag.log(.save, "saved ProRAW \(shotID.uuidString.prefix(8)) to compare with stack \(stackID.uuidString.prefix(8))")
                    } else {
                        Diag.error(.save, "ProRAW to compare not saved: \(message ?? "no reason")")
                    }
                    guard let self else { return }
                    self.sessionQueue.async { self.inFlight[id] = nil }
                    DispatchQueue.main.async {
                        #if !APP_EXTENSION
                        if let shotID, s.autoExport {
                            Task { @MainActor in
                                await ShotExporter.autoExport(shotID, store: ShotStore.shared, options: .init(s))
                            }
                        }
                        #endif
                        self.captureFinished()
                        if shotID == nil, let message { self.toast = "ProRAW to compare: \(message)" }
                    }
                })
            processor.onPhoto = { photo in Diag.log(.capture, clock.comparison(photo.timestamp)) }
            self.inFlight[id] = processor
            if let e = PSCatchException({ self.photoOutput.capturePhoto(with: request, delegate: processor) }) {
                self.inFlight[id] = nil
                Diag.error(.capture, "stack compare: ProRAW refused \(when) (\(e.name.rawValue): \(e.reason ?? "no reason"))")
                return false
            }
            comparisonFired = true
            Diag.log(.capture, "stack compare: ProRAW queued \(when)")
            return true
        }
        let processor = StackCaptureProcessor(
            plan: plan, frames: plan.stackFrames, requests: requests,
            fire: { [weak self] request, last, processor in
                guard let self else { return }
                // On the session queue already for the first; the rest come from the delegate.
                let shoot = {
                    if let e = PSCatchException({ self.photoOutput.capturePhoto(with: request, delegate: processor) }) {
                        Diag.error(.capture, "stack: bracket refused (\(e.name.rawValue): \(e.reason ?? "no reason"))")
                        if !firstFired { refusedFirst = true } else { processor.bracketRefused() }
                    } else if last {
                        // Right behind the last bracket; if refused, retried once the frames are in.
                        _ = fireComparison("behind the last bracket")
                    }
                    firstFired = true
                }
                if firstFired { self.sessionQueue.async(execute: shoot) } else { shoot() }
            },
            willCapture: { [weak self] in self?.shutterBlink += 1 },
            thumbnail: { [weak self] image in
                self?.lastThumbnail = image
                self?.lastThumbnailDate = Date()
            },
            framesDone: { [weak self] received in
                Diag.log(.capture, "stack: camera free after \(received) frames; merging")
                guard let self, comparison != nil else { return }
                self.sessionQueue.async {
                    // Not queued yet (refused behind the brackets, or the stack ended early).
                    if fireComparison("after the stack's frames") { return }
                    DispatchQueue.main.async {
                        self.captureFinished()
                        self.toast = "Couldn't take the ProRAW to compare"
                    }
                }
            },
            completion: { [weak self] message, shotID in
                guard let self else { return }
                if let shotID {
                    Diag.log(.save, "saved stack \(shotID.uuidString.prefix(8))\(message.map { " · " + $0 } ?? "")")
                } else {
                    Diag.error(.save, "stack not saved: \(message ?? "no reason")")
                }
                DispatchQueue.main.async {
                    self.stackBusy = false
                    if let shotID {
                        self.lastSavedShotID = shotID
                        #if !APP_EXTENSION
                        if s.autoExport {
                            Task { @MainActor in
                                await ShotExporter.autoExport(shotID, store: ShotStore.shared, options: .init(s))
                            }
                        }
                        #endif
                    } else {
                        self.lastThumbnail = nil
                        self.lastSavedShotID = nil
                    }
                    self.captureFinished()
                    if let message { self.toast = message }
                }
            })
        processor.onRelease = { [weak self] p in
            self?.sessionQueue.async { self?.stacksInFlight[ObjectIdentifier(p)] = nil }
        }
        processor.onFrame = { photo in clock.frame(photo.timestamp) }
        stacksInFlight[ObjectIdentifier(processor)] = processor
        processor.start()
        if refusedFirst {
            stacksInFlight[ObjectIdentifier(processor)] = nil
            return false
        }
        // The comparison is part of this press: the session waits for it too.
        if comparison != nil { DispatchQueue.main.async { self.capturesInFlight += 1 } }
        DispatchQueue.main.async {
            let protect = plan.underexposure > 0 ? ", " + HighlightProtect.badge(plan.underexposure) : ""
            self.toast = "Hold still: \(plan.stackFrames) frames\(protect)\(comparison != nil ? " + ProRAW" : "")"
        }
        return true
    }

    /// The camera's exposure at the shutter, for brightness reports: what it was set to,
    /// how far from its own meter (offset) and the EV compensation (bias), the scene light
    /// that adds up to, and the two settings Plain live view changes (they move how iOS
    /// exposes, so they move the RAW).
    static func exposureReport(_ d: AVCaptureDevice) -> String {
        let t = d.exposureDuration.seconds
        let ev = ViewfinderMatch.meteredEV100(aperture: Double(d.lensAperture), seconds: t, iso: Double(d.iso),
                                              targetOffset: Double(d.exposureTargetOffset),
                                              targetBias: Double(d.exposureTargetBias))
        let format = d.activeFormat
        return String(format: "exposure: ISO %.0f, 1/%.0f s, f/%.1f, offset %+.2f, bias %+.2f, scene EV100 %@, ",
                      d.iso, t > 0 ? 1 / t : 0, d.lensAperture, d.exposureTargetOffset, d.exposureTargetBias,
                      ev.map { String(format: "%.1f", $0) } ?? "?")
            + "video HDR \(format.isVideoHDRSupported ? (d.isVideoHDREnabled ? "on" : "off") : "unsupported"), "
            + "global tone mapping \(format.isGlobalToneMappingSupported ? (d.isGlobalToneMappingEnabled ? "on" : "off") : "unsupported")"
    }

    private func makePhotoSettings(_ s: CameraSettings, device: AVCaptureDevice,
                                   burst: Bool = false, protect: Int = 0) -> (AVCapturePhotoSettings, PhotoPlan) {
        // The decisions live in PhotoPlanner (pure, unit-tested); this applies them.
        let rawTypes = photoOutput.availableRawPhotoPixelFormatTypes
        let bayerType = rawTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
        let proRAWType = rawTypes.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let caps = PhotoPlanner.Capabilities(
            bayerRAW: bayerType != nil,
            proRAW: proRAWType != nil,
            hevc: photoOutput.availablePhotoCodecTypes.contains(.hevc),
            flash: device.hasFlash && photoOutput.supportedFlashModes.contains(s.flash.avMode),
            zoomed: device.videoZoomFactor > 1.001,
            bracketMax: photoOutput.maxBracketedCapturePhotoCount)
        let d = PhotoPlanner.decide(s, burst: burst, caps: caps, protect: protect)
        Diag.log(.capture, Self.exposureReport(device))
        Diag.log(.capture, "shot: look \(s.activeLook ?? "-") raw \(d.raw)\(d.stackFrames > 0 ? " stack \(d.stackFrames)" : "") burst \(burst) zoomed \(caps.zoomed) lens \(device.localizedName)\(d.fallbackNote.map { " · " + $0 } ?? "")")

        let processedFormat: [String: Any] = [AVVideoCodecKey: d.heif ? AVVideoCodecType.hevc : .jpeg]
        let rawType: OSType? = switch d.raw {
        case .none: nil
        case .bayer: bayerType
        case .proRAW: proRAWType
        }

        var plan = PhotoPlan()
        plan.fallbackNote = d.fallbackNote
        plan.stackFrames = d.stackFrames
        plan.compareProRAW = d.compareProRAW
        plan.protectStops = d.protectStops
        plan.heif = d.heif
        let photoSettings: AVCapturePhotoSettings
        if let rawType {
            // RAW only: the app develops it (`ShotStore`), nothing processed is kept.
            plan.rawKind = d.raw == .proRAW ? .proRAW : .bayerRAW
            photoSettings = AVCapturePhotoSettings(rawPixelFormatType: rawType)
        } else {
            plan.rawKind = nil
            photoSettings = AVCapturePhotoSettings(format: processedFormat)
        }
        apply(d, to: photoSettings, settings: s, device: device)
        return (photoSettings, plan)
    }

    /// Stacked RAW's comparison: an ordinary ProRAW request (`PhotoPlanner.comparison`), or
    /// nil if the output offers no ProRAW format right now. Session queue.
    private func makeComparisonSettings(_ s: CameraSettings, device: AVCaptureDevice) -> AVCapturePhotoSettings? {
        guard let proRAWType = photoOutput.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) })
        else { return nil }
        var caps = PhotoPlanner.Capabilities()
        caps.hevc = photoOutput.availablePhotoCodecTypes.contains(.hevc)
        let d = PhotoPlanner.comparison(s, caps: caps)
        let photoSettings = AVCapturePhotoSettings(rawPixelFormatType: proRAWType)
        apply(d, to: photoSettings, settings: s, device: device)
        return photoSettings
    }

    /// The planner's decision on one request: prioritization, shutter sound, flash,
    /// dimensions and the quick preview.
    private func apply(_ d: PhotoDecision, to photoSettings: AVCapturePhotoSettings,
                       settings s: CameraSettings, device: AVCaptureDevice) {
        let wanted = d.prioritization
        photoSettings.photoQualityPrioritization =
            wanted.rawValue <= photoOutput.maxPhotoQualityPrioritization.rawValue ? wanted : photoOutput.maxPhotoQualityPrioritization

        // Silent unless the user turned the shutter sound on (where iOS allows muting it).
        if #available(iOS 18.0, *), photoOutput.isShutterSoundSuppressionSupported {
            photoSettings.isShutterSoundSuppressionEnabled = !s.shutterSound
        }

        if d.flash {
            photoSettings.flashMode = s.flash.avMode
        }

        let all = device.activeFormat.supportedMaxPhotoDimensions.sorted { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
        let standard = all.last { Int($0.width) * Int($0.height) <= 13_000_000 } ?? all.first
        let maxDims = photoOutput.maxPhotoDimensions
        if d.standardDimensions, let standard {
            photoSettings.maxPhotoDimensions = standard
        } else {
            photoSettings.maxPhotoDimensions = maxDims
        }

        if let previewType = photoSettings.availablePreviewPhotoPixelFormatTypes.first {
            photoSettings.previewPhotoFormat = [
                kCVPixelBufferPixelFormatTypeKey as String: previewType,
                // Shown instantly, and the stand-in for the RAW until it's developed.
                kCVPixelBufferWidthKey as String: 1440,
                kCVPixelBufferHeightKey as String: 1440,
            ]
        }
    }

    // MARK: - Tap conversion

    /// Converts a point in the preview view into sensor coordinates for focus/exposure POI.
    func devicePoint(fromViewPoint p: CGPoint, viewSize: CGSize) -> CGPoint {
        let img = renderer.orientedImageSize
        guard img.width > 0, img.height > 0, viewSize.width > 0 else {
            return CGPoint(x: p.y / max(viewSize.height, 1), y: 1 - p.x / max(viewSize.width, 1))
        }
        let scale = max(viewSize.width / img.width, viewSize.height / img.height)
        let shown = CGSize(width: img.width * scale, height: img.height * scale)
        let origin = CGPoint(x: (viewSize.width - shown.width) / 2, y: (viewSize.height - shown.height) / 2)
        let u = min(max((p.x - origin.x) / shown.width, 0), 1)
        let v = min(max((p.y - origin.y) / shown.height, 0), 1)
        return currentLens?.position == .front ? CGPoint(x: v, y: u) : CGPoint(x: v, y: 1 - u)
    }

    private func resolvedSaveHandler() -> @Sendable (CapturedPhoto) async throws -> UUID {
        if let custom = onSavePhoto { return custom }
        #if !APP_EXTENSION
        return { photo in
            let shot = try await ShotStore.shared.add(
                original: photo.original, fileExtension: photo.fileExtension, kind: photo.kind,
                capturePreview: photo.capturePreview, recipe: photo.recipe,
                captured: photo.captured, id: photo.id,
                exposureCheck: photo.exposureCheck, compareOf: photo.compareOf)
            return shot.id
        }
        #else
        return { _ in throw NSError(domain: "PointAndShoot", code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "No save destination configured"]) }
        #endif
    }

    // MARK: - Haptics

    func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard settings.haptics else { return }
        Haptics.impact(style)
    }
}

// MARK: - Frames

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            renderer.enqueue(pixelBuffer)
        }
    }
}

// MARK: - Camera Control delegate

@available(iOS 18.0, *)
extension CameraController: AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}
