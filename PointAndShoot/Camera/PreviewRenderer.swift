import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import QuartzCore
import UIKit

/// Renders camera frames straight to a CAMetalLayer with Core Image on the GPU.
///
/// Rendering our own preview (instead of AVCaptureVideoPreviewLayer) is what lets us draw
/// focus peaking, zebras, a live histogram and the capture look on the camera's own
/// frames. Frames are dropped — never queued — if the GPU is busy, so the
/// preview never lags behind reality.
final class PreviewRenderer {
    struct Config {
        var peaking = false
        var peakingColor: (CGFloat, CGFloat, CGFloat) = (1, 0.15, 0.1)
        var zebras = false
        var zebraThreshold: Double = 0.95
        var mirrored = false
        var transitionBlur = false
        var computeHistogram = true
        /// Measure the live frame for the EV readout's over/under badge (`onExposure`).
        var exposureWarnings = false
        /// Flash what's blown (red) and crushed (blue) while the EV readout is held.
        var blink = false
        /// Capture look, previewed live.
        var look: EditRecipe?
    }

    let device: MTLDevice
    var onHistogram: ((Histogram) -> Void)?
    var onExposure: ((LiveExposureStats) -> Void)?

    private let commandQueue: MTLCommandQueue
    private let context: CIContext
    private let analysisContext: CIContext
    private let renderQueue = DispatchQueue(label: "preview.render", qos: .userInteractive)
    private let analysisQueue = DispatchQueue(label: "preview.analysis", qos: .utility)
    private let displayColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private let lock = NSLock()
    private var config = Config()
    private var drawableSize: CGSize = .zero
    private var orientedSize: CGSize = .zero
    private var metalLayer: CAMetalLayer?
    private var rendering = false
    private var analyzing = false
    private var frameIndex = 0
    private var lastBase: CIImage?
    /// Latest frame before any look, for the look picker's live thumbnails.
    private var lastClean: CIImage?
    /// Look thumbnails render here, off the viewfinder's queue (`filterThumbnails`), with
    /// their own context on their own Metal command queue.
    private let thumbnailQueue = DispatchQueue(label: "preview.thumbnails", qos: .utility)
    private let thumbnailContext: CIContext
    /// A thumbnail refresh is running, and the one asked for meanwhile (renderQueue only).
    private var thumbnailsBusy = false
    private var pendingThumbnails: (() -> Void)?

    private lazy var stripes: CIImage? = {
        let f = CIFilter(name: "CIStripesGenerator", parameters: [
            "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 0.9),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
            "inputWidth": 5.0,
            "inputSharpness": 1.0,
        ])
        return f?.outputImage?.transformed(by: CGAffineTransform(rotationAngle: .pi / 4))
    }()

    init() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            fatalError("Metal is required")
        }
        self.device = device
        self.commandQueue = queue
        self.context = CIContext(mtlCommandQueue: queue, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .cacheIntermediates: false,
            .name: "preview",
        ])
        // Look thumbnails get their own GPU command queue, so a refresh's ~20 renders never
        // sit in front of a viewfinder frame on the preview's queue.
        self.thumbnailContext = CIContext(mtlCommandQueue: device.makeCommandQueue() ?? queue, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .cacheIntermediates: false,
            .name: "thumbnails",
        ])
        // Exposure stats & live histogram get their own GPU command queue so 6–12 Hz
        // synchronous readbacks never contend with `.userInteractive` viewfinder frames.
        self.analysisContext = CIContext(mtlCommandQueue: device.makeCommandQueue() ?? queue, options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .cacheIntermediates: false,
            .name: "analysis",
        ])
    }

    /// Drops retained camera pixel buffers when the session stops (browsing/editing/background).
    func releaseFrameBuffers() {
        renderQueue.async {
            self.lastClean = nil
            self.lastBase = nil
        }
    }

    // MARK: - Configuration

    func update(_ body: (inout Config) -> Void) {
        lock.lock()
        let wasBlurred = config.transitionBlur
        body(&config)
        let nowBlurred = config.transitionBlur
        lock.unlock()
        if nowBlurred && !wasBlurred { renderTransitionFrame() }
    }

    func attach(layer: CAMetalLayer) {
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.colorspace = displayColorSpace
        layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true
        lock.lock()
        metalLayer = layer
        lock.unlock()
    }

    func setDrawableSize(_ size: CGSize) {
        lock.lock()
        drawableSize = size
        lock.unlock()
    }

    /// Size of the most recent frame after orientation (portrait), used for tap → sensor mapping.
    var orientedImageSize: CGSize {
        lock.lock()
        defer { lock.unlock() }
        return orientedSize
    }

    /// The mean linear RGB of the live frame (before any look) in a small square around a
    /// point given as a share of the viewfinder (0…1, top-left origin). nil without a frame.
    func sampleClean(at point: CGPoint, radius: CGFloat = 0.03, completion: @escaping (SIMD3<Double>?) -> Void) {
        renderQueue.async {
            guard let clean = self.lastClean, clean.extent.width > 0 else { return completion(nil) }
            let e = clean.extent
            let side = max(4, radius * 2 * min(e.width, e.height))
            let center = CGPoint(x: e.minX + point.x * e.width, y: e.maxY - point.y * e.height)
            let rect = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
                .intersection(e)
            guard !rect.isEmpty else { return completion(nil) }
            let average = CIFilter.areaAverage()
            average.inputImage = clean
            average.extent = rect
            guard let out = average.outputImage else { return completion(nil) }
            var px = [Float](repeating: 0, count: 4)
            self.context.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                format: .RGBAf, colorSpace: nil)
            completion(SIMD3(Double(px[0]), Double(px[1]), Double(px[2])))
        }
    }

    // MARK: - Frames

    func enqueue(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        if rendering || metalLayer == nil || drawableSize.width == 0 {
            lock.unlock()
            return
        }
        rendering = true
        let cfg = config
        let size = drawableSize
        let layer = metalLayer
        lock.unlock()

        renderQueue.async {
            var releasedInGPU = false
            autoreleasepool {
                releasedInGPU = self.render(pixelBuffer, cfg: cfg, size: size, layer: layer)
            }
            if !releasedInGPU {
                self.lock.lock()
                self.rendering = false
                self.lock.unlock()
            }
        }
    }

    /// Returns `true` when `rendering = false` will be released by the GPU command buffer's
    /// completion handler (so frames truly drop under GPU load instead of queueing 3 deep).
    private func render(_ pixelBuffer: CVPixelBuffer, cfg: Config, size: CGSize, layer: CAMetalLayer?) -> Bool {
        guard let layer else { return false }
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        image = image.oriented(cfg.mirrored ? .leftMirrored : .right)

        let extent = image.extent
        lock.lock()
        orientedSize = extent.size
        lock.unlock()

        let bounds = CGRect(origin: .zero, size: size)
        let scale = max(size.width / extent.width, size.height / extent.height)
        image = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let tx = (size.width - extent.width * scale) / 2
        let ty = (size.height - extent.height * scale) / 2
        image = image.transformed(by: CGAffineTransform(translationX: tx, y: ty)).cropped(to: bounds)

        lastClean = image
        if let look = cfg.look {
            image = EditPipeline.apply(look.withoutGrain, to: image, developedFromRAW: false, applyCrop: false, animateGrain: true)
                .cropped(to: bounds)
        }

        lastBase = image

        frameIndex &+= 1
        if (cfg.computeHistogram || cfg.exposureWarnings) && frameIndex % 5 == 0 {
            analyze(cfg.computeHistogram ? image : nil, clean: cfg.exposureWarnings ? lastClean : nil)
        }

        if cfg.blink, let clean = lastClean { image = blinkOverlay(image, clean: clean) }
        if cfg.zebras { image = zebraOverlay(image, threshold: cfg.zebraThreshold) }
        if cfg.peaking { image = peakingOverlay(image, color: cfg.peakingColor) }
        if cfg.transitionBlur { image = blurred(image, bounds: bounds) }

        return present(image, bounds: bounds, layer: layer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.rendering = false
            self.lock.unlock()
        }
    }

    @discardableResult
    private func present(_ image: CIImage, bounds: CGRect, layer: CAMetalLayer,
                         onComplete: (() -> Void)? = nil) -> Bool {
        let final = image.composited(over: CIImage(color: .black).cropped(to: bounds))
        guard let drawable = layer.nextDrawable(), let commandBuffer = commandQueue.makeCommandBuffer() else {
            return false
        }
        context.render(final, to: drawable.texture, commandBuffer: commandBuffer, bounds: bounds, colorSpace: displayColorSpace)
        if let onComplete {
            commandBuffer.addCompletedHandler { _ in onComplete() }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        return onComplete != nil
    }

    private func renderTransitionFrame() {
        renderQueue.async {
            self.lock.lock()
            let layer = self.metalLayer
            let size = self.drawableSize
            self.lock.unlock()
            guard let layer, let base = self.lastBase, size.width > 0 else { return }
            let bounds = CGRect(origin: .zero, size: size)
            self.present(self.blurred(base, bounds: bounds), bounds: bounds, layer: layer)
        }
    }

    private func blurred(_ image: CIImage, bounds: CGRect) -> CIImage {
        image.clampedToExtent()
            .applyingGaussianBlur(sigma: 28)
            .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.6])
            .cropped(to: bounds)
    }

    // MARK: - Look thumbnails

    /// Square previews of what the camera sees right now through every look, like the
    /// filter strip in a social camera. Falls back to a color swatch with no camera frame.
    ///
    /// Only a small copy of the frame is taken on the render queue (one cheap render, and
    /// the camera's buffer is let go at once); the looks render on their own utility queue.
    /// ~20 looks a refresh would otherwise hold the viewfinder's queue, and frames are
    /// dropped while it's busy. One refresh at a time: a request that arrives meanwhile
    /// runs right after (the latest one wins).
    func filterThumbnails(side: CGFloat, looks: [Look] = Look.all, completion: @escaping ([String: UIImage]) -> Void) {
        renderQueue.async {
            guard !self.thumbnailsBusy else {
                self.pendingThumbnails = { self.filterThumbnails(side: side, looks: looks, completion: completion) }
                return
            }
            let source = self.lastClean ?? Self.sampleSwatch
            let e = source.extent
            let edge = min(e.width, e.height)
            guard edge > 0 else { return }
            let square = source
                .cropped(to: CGRect(x: e.midX - edge / 2, y: e.midY - edge / 2, width: edge, height: edge))
                .transformed(by: CGAffineTransform(translationX: -(e.midX - edge / 2), y: -(e.midY - edge / 2)))
                .transformed(by: CGAffineTransform(scaleX: side / edge, y: side / edge))
            let rect = CGRect(x: 0, y: 0, width: side, height: side)
            guard let frame = self.context.createCGImage(square, from: rect, format: .RGBA8,
                                                         colorSpace: self.displayColorSpace) else { return }
            self.thumbnailsBusy = true
            self.thumbnailQueue.async {
                let small = CIImage(cgImage: frame)
                var thumbs: [String: UIImage] = [:]
                for look in looks {
                    if look.id == "none" {
                        thumbs[look.id] = UIImage(cgImage: frame)
                        continue
                    }
                    let img = EditPipeline.apply(look.recipe.withoutGrain, to: small, developedFromRAW: false, applyCrop: false)
                    if let cg = self.thumbnailContext.createCGImage(img, from: rect, format: .RGBA8, colorSpace: self.displayColorSpace) {
                        thumbs[look.id] = UIImage(cgImage: cg)
                    }
                }
                DispatchQueue.main.async { completion(thumbs) }
                self.renderQueue.async {
                    self.thumbnailsBusy = false
                    if let next = self.pendingThumbnails {
                        self.pendingThumbnails = nil
                        next()
                    }
                }
            }
        }
    }

    /// Applies a capture look to a still preview image (e.g. for the Lock Screen session viewer),
    /// reusing the existing GPU `thumbnailContext` without allocating another `CIContext`.
    func renderPreview(_ data: Data, recipe: EditRecipe?) -> UIImage? {
        guard let ci = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        guard let recipe, recipe != EditRecipe() else {
            return UIImage(data: data)
        }
        let graded = EditPipeline.apply(recipe, to: ci, developedFromRAW: false, applyCrop: false)
        guard let cg = thumbnailContext.createCGImage(graded, from: ci.extent, format: .RGBA8, colorSpace: displayColorSpace) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cg)
    }

    /// Sky, skin, foliage, reds, yellows and a grey ramp: enough to see what a look does.
    static let sampleSwatch: CIImage = {
        let size: CGFloat = 300
        let patches: [(CGFloat, CGFloat, CGFloat)] = [
            (0.35, 0.58, 0.92), (0.93, 0.72, 0.60), (0.30, 0.58, 0.24),
            (0.86, 0.18, 0.14), (0.96, 0.80, 0.22), (0.55, 0.40, 0.75),
        ]
        var image = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: size, height: size))
        let w = size / 3, h = size * 0.75 / 2
        for (i, c) in patches.enumerated() {
            let rect = CGRect(x: CGFloat(i % 3) * w, y: size * 0.25 + CGFloat(i / 3) * h, width: w, height: h)
            image = CIImage(color: CIColor(red: c.0, green: c.1, blue: c.2)).cropped(to: rect).composited(over: image)
        }
        let ramp = CIFilter.linearGradient()
        ramp.point0 = CGPoint(x: 0, y: 0)
        ramp.point1 = CGPoint(x: size, y: 0)
        ramp.color0 = CIColor(red: 0.02, green: 0.02, blue: 0.02)
        ramp.color1 = CIColor(red: 0.98, green: 0.98, blue: 0.98)
        if let strip = ramp.outputImage?.cropped(to: CGRect(x: 0, y: 0, width: size, height: size * 0.25)) {
            image = strip.composited(over: image)
        }
        return image
    }()

    // MARK: - Assists

    private func peakingOverlay(_ image: CIImage, color: (CGFloat, CGFloat, CGFloat)) -> CIImage {
        let bounds = image.extent
        let edges = image
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0])
            .clampedToExtent()
            .applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 5.0])
            .cropped(to: bounds)
        let mask = edges.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.2])
        let colored = mask.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: color.0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: color.1, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: color.2, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        ])
        return colored.composited(over: image)
    }

    private func zebraOverlay(_ image: CIImage, threshold: Double) -> CIImage {
        guard let stripes else { return image }
        let bounds = image.extent
        // Threshold is in display (gamma) terms; the working space is linear.
        let linear = pow(threshold, 2.2)
        let mask = image
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0])
            .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": linear])
        let zebra = stripes.cropped(to: bounds).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: mask,
        ])
        return zebra.composited(over: image)
    }

    /// What the live video shows blown (any channel at white: red) and crushed (luma near
    /// black: blue), on and off every ~0.35 s like a camera's review "blinkies". Measured on
    /// the frame before the look, with `LiveExposureStats`' thresholds.
    private func blinkOverlay(_ image: CIImage, clean: CIImage) -> CIImage {
        guard Int(CACurrentMediaTime() / 0.35) % 2 == 0 else { return image }
        let bounds = image.extent
        // Thresholds are sRGB-encoded; the working space is linear.
        let clipLinear = Self.linear(Double(LiveExposureStats.clipLevel) / 255)
        let crushLinear = Self.linear(LiveExposureStats.crushLevel / 255)
        func channel(_ v: CIVector) -> CIImage {
            clean.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": v, "inputGVector": v, "inputBVector": v,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        }
        let maxChannel = channel(CIVector(x: 1, y: 0, z: 0, w: 0))
            .applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: channel(CIVector(x: 0, y: 1, z: 0, w: 0))])
            .applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: channel(CIVector(x: 0, y: 0, z: 1, w: 0))])
        let blown = maxChannel.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": clipLinear - 0.001])
        // Luma at or below the crush level: invert the "above" mask.
        let lit = channel(CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0))
            .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": crushLinear + 0.0001])
        let crushed = lit.applyingFilter("CIColorInvert")
        let red = CIImage(color: CIColor(red: 1, green: 0.1, blue: 0.08)).cropped(to: bounds)
        let blue = CIImage(color: CIColor(red: 0.15, green: 0.45, blue: 1)).cropped(to: bounds)
        let withBlue = blue.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: crushed,
        ])
        return red.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: withBlue, kCIInputMaskImageKey: blown,
        ]).cropped(to: bounds)
    }

    /// sRGB-encoded → linear.
    static func linear(_ v: Double) -> Double {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    // MARK: - Histogram and exposure

    /// `image` (after the look) feeds the histogram; `clean` (the camera's own frame) the
    /// exposure badge. Either may be nil.
    private func analyze(_ image: CIImage?, clean: CIImage?) {
        lock.lock()
        if analyzing { lock.unlock(); return }
        analyzing = true
        lock.unlock()

        analysisQueue.async {
            defer {
                self.lock.lock()
                self.analyzing = false
                self.lock.unlock()
            }
            if let clean { self.measureExposure(clean) }
            guard let image else { return }
            let h = Histogram.compute(from: image, context: self.analysisContext, colorSpace: self.displayColorSpace, bins: 64, maxSide: 144)
            guard !h.isEmpty else { return }
            self.onHistogram?(h)
        }
    }

    /// The live video's blown and crushed shares (`LiveExposureStats`) from a 90×120 copy.
    private func measureExposure(_ clean: CIImage) {
        let extent = clean.extent
        guard extent.width > 0, extent.height > 0 else { return }
        let w = 90, h = max(1, Int((CGFloat(w) * extent.height / extent.width).rounded()))
        let small = clean
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / extent.width, y: CGFloat(h) / extent.height))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        analysisContext.render(small, toBitmap: &bytes, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                               format: .RGBA8, colorSpace: srgbColorSpace)
        let stats = bytes.withUnsafeBufferPointer { LiveExposureStats.measure(rgba: $0, pixels: w * h) }
        onExposure?(stats)
    }
}
