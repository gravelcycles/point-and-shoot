import CoreImage
import MetalKit
import SwiftUI

/// Draws a CIImage graph with Metal, aspect-fit. Re-renders only when the image (or the
/// zoom) changes, so dragging an adjustment costs exactly one GPU pass per frame.
///
/// With `zoomable`, it zooms like Photos: pinch (anchored under the fingers) and two-finger
/// pan at the same time, rubber-banding past the limits, double-tap fit ↔ 2.5×. Zoom is a
/// transform in the renderer, so Core Image only renders the visible region, at screen
/// resolution, from whatever source it's given (the editor hands it a sharper one when
/// zoomed in). One-finger drags are left alone: they're the editor's Snapseed adjust
/// gesture, unless `oneFingerPan` (tools without sliders).
///
/// Zooming and panning never re-run the edit: once the image has stopped changing for a
/// moment, it's rendered once into a bitmap (`raster`), and zoom/pan frames just draw that
/// bitmap moved and scaled. Re-running the RAW develop and the film look for every pinch
/// frame made zoom lag on device. `contentKey` says when the edit itself changed (the
/// bitmap is then dropped at once); a new image with the same key (the sharper source
/// arriving when zoomed in) keeps the old bitmap on screen until its own is ready.
struct MetalImageView: UIViewRepresentable {
    let image: CIImage?
    /// Changes whenever what the image shows changes (the edit, compare, crop).
    var contentKey = 0
    /// Changes when a sharper source arrives for the same edit (e.g. zoomed-in 4096 px RAW).
    var sourceKey = 0
    var zoomable = false
    var oneFingerPan = false
    /// Native pixel size of the photo, for the maximum zoom.
    var pixelSize: CGSize = .zero
    /// Reports the zoom scale as it changes (1 = fit).
    var onZoom: (CGFloat) -> Void = { _ in }
    /// Reports the live zoom state (scale + offset in view points) so canvas overlays align.
    var onZoomState: (ZoomState) -> Void = { _ in }
    /// A two-finger gesture started or ended (the editor ignores its own drag meanwhile).
    var onPinch: (Bool) -> Void = { _ in }
    /// Optional single-finger brush drawing hook (Mask Refine mode): receives phase, point
    /// in view coordinates, and view bounds size. Cancels cleanly if a two-finger pinch begins.
    var onBrush: ((MaskBrushPhase, CGPoint, CGSize) -> Void)? = nil
    /// Press and hold on the photo (true while held, false on lift): the editor shows the
    /// untouched original meanwhile. nil = off (Crop).
    var onHold: ((Bool) -> Void)? = nil
    /// The crop tool places the photo itself (turned, scaled, moved; `CropController`):
    /// when set, its placement replaces the fit-and-zoom, and frames follow it without
    /// SwiftUI updates.
    var placement: CanvasPlacement? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: EditPipeline.device)
        view.delegate = context.coordinator
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.autoResizeDrawable = true
        view.backgroundColor = .black
        view.isOpaque = true
        view.accessibilityIdentifier = "editor.canvas"
        view.isAccessibilityElement = true
        (view.layer as? CAMetalLayer)?.colorspace = EditPipeline.displayColorSpace
        context.coordinator.install(on: view)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        let c = context.coordinator
        let keyChanged = c.contentKey != contentKey
        let sourceChanged = c.sourceKey != sourceKey
        let presenceChanged = (c.image == nil) != (image == nil)
        let changed = keyChanged || sourceChanged || presenceChanged
        c.image = image
        c.contentKey = contentKey
        c.sourceKey = sourceKey
        c.placement = placement
        placement?.view = view
        if changed { c.scheduleRaster() }
        // The crop tool swaps its placement in the same frame as the new image (a turn or a
        // flip that animated on the old one).
        if keyChanged { placement?.contentChanged?(contentKey) }
        c.zoomable = zoomable
        c.oneFingerPan = oneFingerPan
        c.pixelSize = pixelSize
        c.onZoom = onZoom
        c.onZoomState = onZoomState
        c.onPinch = onPinch
        c.onBrush = onBrush
        c.onHold = onHold
        // Zoom off (Crop, still loading): back to fit, so the crop handles line up.
        if !zoomable { c.reset() }
        c.updateGestures()
        if changed { view.setNeedsDisplay() }
    }

    final class Coordinator: NSObject, MTKViewDelegate, UIGestureRecognizerDelegate {
        var image: CIImage?
        var contentKey = 0
        var sourceKey = 0
        var zoomable = false
        var oneFingerPan = false
        var placement: CanvasPlacement?

        /// The edit rendered once to a bitmap, for zoom and pan frames. It lives in a Metal
        /// texture on the GPU: as a CGImage it was read back to the CPU after rendering, and
        /// a 12 MP CGImage drawn every pinch/pan frame can be re-uploaded each time (zoomed
        /// in "laggy in general", on device).
        private var raster: CIImage?
        private var rasterKey: Int?
        private var rasterJob: DispatchWorkItem?
        private var rasterGeneration = 0
        /// Set when a source upgrade/downgrade arrives during an active pinch/pan or settle
        /// animation so the 12 MP `renderToTexture` waits until fingers lift instead of
        /// blocking `draw(in:)` on `EditPipeline.context` (which crushed pinch to 10–11 fps).
        private var pendingRasterAfterGesture = false
        private static let rasterQueue = DispatchQueue(label: "editor.raster", qos: .userInitiated)
        /// The editor's sources are at most 4096 px; anything bigger isn't worth a bitmap.
        private static let rasterMaxSide: CGFloat = 4600
        var pixelSize: CGSize = .zero
        var onZoom: (CGFloat) -> Void = { _ in }
        var onZoomState: (ZoomState) -> Void = { _ in }
        var onPinch: (Bool) -> Void = { _ in }
        var onBrush: ((MaskBrushPhase, CGPoint, CGSize) -> Void)? = nil
        var onHold: ((Bool) -> Void)?

        private(set) var zoom = ZoomState.identity
        private weak var view: MTKView?
        private let pinch = UIPinchGestureRecognizer()
        private let twoFingerPan = UIPanGestureRecognizer()
        private let oneFingerPanRecognizer = UIPanGestureRecognizer()
        private let brushPan = UIPanGestureRecognizer()
        private let brushTap = UITapGestureRecognizer()
        private let doubleTap = UITapGestureRecognizer()
        private let hold = UILongPressGestureRecognizer()
        private var brushActive = false
        private var activeGestures = 0
        /// Bounds in-flight Metal frames so heavy edits drop/coalesce instead of stalling the
        /// main thread inside `view.currentDrawable`.
        private var inFlightFrames = 0
        private var needsRedrawAfterFrame = false
        /// The pinch's scale before rubber-banding.
        private var rawScale: CGFloat = 1
        private var lastReportedScale: CGFloat = 1

        // Settle animation.
        private var link: CADisplayLink?
        private var animFrom = ZoomState.identity
        private var animTo = ZoomState.identity
        private var animStart: CFTimeInterval = 0
        private let animDuration: CFTimeInterval = 0.32

        func install(on view: MTKView) {
            self.view = view
            pinch.addTarget(self, action: #selector(handlePinch(_:)))
            twoFingerPan.addTarget(self, action: #selector(handlePan(_:)))
            twoFingerPan.minimumNumberOfTouches = 2
            twoFingerPan.maximumNumberOfTouches = 2
            oneFingerPanRecognizer.addTarget(self, action: #selector(handlePan(_:)))
            oneFingerPanRecognizer.maximumNumberOfTouches = 1
            brushPan.addTarget(self, action: #selector(handleBrushPan(_:)))
            brushPan.minimumNumberOfTouches = 1
            brushPan.maximumNumberOfTouches = 1
            brushTap.addTarget(self, action: #selector(handleBrushTap(_:)))
            brushTap.numberOfTapsRequired = 1
            brushTap.numberOfTouchesRequired = 1
            doubleTap.addTarget(self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            brushTap.require(toFail: doubleTap)
            hold.addTarget(self, action: #selector(handleHold(_:)))
            hold.minimumPressDuration = 0.3
            hold.allowableMovement = 12
            for g in [pinch, twoFingerPan, oneFingerPanRecognizer, brushPan, brushTap, doubleTap, hold] as [UIGestureRecognizer] {
                g.delegate = self
                // Never swallow touches the SwiftUI gestures (the adjust drag) also need.
                g.cancelsTouchesInView = false
                view.addGestureRecognizer(g)
            }
            updateGestures()
        }

        func updateGestures() {
            let brushing = onBrush != nil
            pinch.isEnabled = zoomable
            twoFingerPan.isEnabled = zoomable
            doubleTap.isEnabled = zoomable && !brushing
            oneFingerPanRecognizer.isEnabled = zoomable && oneFingerPan && zoom.isZoomed && !brushing
            brushPan.isEnabled = brushing
            brushTap.isEnabled = brushing
            hold.isEnabled = onHold != nil && !brushing
        }

        @objc private func handleBrushPan(_ g: UIPanGestureRecognizer) {
            guard let view, let onBrush else { return }
            let pt = g.location(in: view)
            let size = view.bounds.size
            switch g.state {
            case .began:
                guard activeGestures == 0 else { return }
                brushActive = true
                // Start at the finger's initial touchdown before pan threshold.
                let t = g.translation(in: view)
                let start = CGPoint(x: pt.x - t.x, y: pt.y - t.y)
                onBrush(.began, start, size)
                onBrush(.changed, pt, size)
            case .changed:
                guard brushActive, activeGestures == 0 else { return }
                onBrush(.changed, pt, size)
            case .ended:
                guard brushActive else { return }
                brushActive = false
                onBrush(.ended, pt, size)
            case .cancelled, .failed:
                guard brushActive else { return }
                brushActive = false
                onBrush(.cancelled, pt, size)
            default:
                break
            }
        }

        @objc private func handleBrushTap(_ g: UITapGestureRecognizer) {
            guard let view, let onBrush, activeGestures == 0, g.state == .ended else { return }
            let pt = g.location(in: view)
            let size = view.bounds.size
            onBrush(.began, pt, size)
            onBrush(.ended, pt, size)
        }

        @objc private func handleHold(_ g: UILongPressGestureRecognizer) {
            switch g.state {
            case .began: onHold?(true)
            case .ended, .cancelled, .failed: onHold?(false)
            default: break
            }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            // Pinch and two-finger pan together (zoom and move at once); and alongside SwiftUI's.
            true
        }

        // MARK: Geometry

        private var viewSize: CGSize { view?.bounds.size ?? .zero }

        private var fittedSize: CGSize {
            guard let e = image?.extent, e.width > 0, e.height > 0, !e.isInfinite else { return viewSize }
            return aspectFitRect(e.size, in: viewSize).size
        }

        private var maxScale: CGFloat {
            let px = pixelSize.width > 0 ? pixelSize : (image?.extent.size ?? .zero)
            return ZoomMath.maxScale(pixelSize: px, fittedSize: fittedSize,
                                     screenScale: view?.traitCollection.displayScale ?? 3)
        }

        private func centred(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x - viewSize.width / 2, y: p.y - viewSize.height / 2)
        }

        private func set(_ z: ZoomState) {
            zoom = z
            view?.setNeedsDisplay()
            let reportState = onZoomState
            DispatchQueue.main.async { reportState(z) }
            if abs(z.scale - lastReportedScale) > 0.01 || (z.scale == 1 && lastReportedScale != 1) {
                lastReportedScale = z.scale
                // Async: this can run inside a SwiftUI update (reset), which mustn't change state.
                let report = onZoom, scale = z.scale
                DispatchQueue.main.async { report(scale) }
            }
            oneFingerPanRecognizer.isEnabled = zoomable && oneFingerPan && z.isZoomed && onBrush == nil
        }

        // MARK: Gestures

        private func began() {
            stopAnimation()
            if brushActive {
                brushActive = false
                if let view { onBrush?(.cancelled, .zero, view.bounds.size) }
            }
            activeGestures += 1
            if activeGestures == 1 {
                // Keep a queued source-upgrade raster from firing mid-pinch and blocking Metal.
                if raster != nil && rasterKey == contentKey, let job = rasterJob {
                    job.cancel()
                    rasterJob = nil
                    pendingRasterAfterGesture = true
                }
                let f = onPinch; DispatchQueue.main.async { f(true) }
                stats.begin()
            }
        }

        private func ended() {
            activeGestures = max(0, activeGestures - 1)
            guard activeGestures == 0 else { return }
            let f = onPinch
            DispatchQueue.main.async { f(false) }
            stats.end(zoom: zoom.scale)
            animate(to: ZoomMath.settled(zoom, maxScale: maxScale, fitted: fittedSize, view: viewSize))
            flushPendingRasterIfIdle()
        }

        /// Frame timing for one pinch/pan gesture, logged when it ends (never per frame):
        /// how many frames, how many drew the full edit live instead of the bitmap, and the
        /// GPU time per frame. Zoom lag shows up here in Diagnostics.
        private let stats = GestureStats()

        @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began:
                began()
                rawScale = zoom.scale
            case .changed:
                // Incremental: each step zooms about the fingers' current centroid, so moving
                // them pans at the same time.
                rawScale *= g.scale
                g.scale = 1
                // Past 1× or the maximum, rubber-band (in log space: symmetric in and out).
                let banded = exp(ZoomMath.rubberBand(log(rawScale), in: 0...log(maxScale), limit: log(1.6)))
                set(ZoomMath.zoom(zoom, to: banded, anchor: centred(g.location(in: view))))
            case .ended, .cancelled, .failed:
                ended()
            default:
                break
            }
        }

        @objc private func handlePan(_ g: UIPanGestureRecognizer) {
            switch g.state {
            case .began:
                began()
            case .changed:
                let t = g.translation(in: view)
                g.setTranslation(.zero, in: view)
                var z = zoom
                let m = ZoomMath.maxOffset(scale: z.scale, fitted: fittedSize, view: viewSize)
                // Past an edge, the image follows the finger at a third of the speed.
                let dx = abs(z.offset.width) > m.width && (z.offset.width > 0) == (t.x > 0) ? t.x * 0.35 : t.x
                let dy = abs(z.offset.height) > m.height && (z.offset.height > 0) == (t.y > 0) ? t.y * 0.35 : t.y
                z.offset.width += dx
                z.offset.height += dy
                set(z)
            case .ended, .cancelled, .failed:
                ended()
            default:
                break
            }
        }

        @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
            guard activeGestures == 0 else { return }
            animate(to: ZoomMath.doubleTap(zoom, at: centred(g.location(in: view)), maxScale: maxScale,
                                           fitted: fittedSize, view: viewSize))
        }

        func reset() {
            guard zoom != .identity || link != nil else { return }
            stopAnimation()
            set(.identity)
        }

        // MARK: Animation

        private func animate(to target: ZoomState) {
            guard target != zoom else { return }
            stopAnimation()
            animFrom = zoom
            animTo = target
            animStart = CACurrentMediaTime()
            let link = CADisplayLink(target: self, selector: #selector(step))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        private func stopAnimation() {
            link?.invalidate()
            link = nil
        }

        @objc private func step() {
            let t = min(1, (CACurrentMediaTime() - animStart) / animDuration)
            let e = CGFloat(1 - pow(1 - t, 3))   // ease-out cubic
            let s = animFrom.scale + (animTo.scale - animFrom.scale) * e
            let o = CGSize(width: animFrom.offset.width + (animTo.offset.width - animFrom.offset.width) * e,
                           height: animFrom.offset.height + (animTo.offset.height - animFrom.offset.height) * e)
            set(ZoomState(scale: s, offset: o))
            if t >= 1 {
                stopAnimation()
                set(animTo)
                flushPendingRasterIfIdle()
            }
        }

        private func flushPendingRasterIfIdle() {
            guard pendingRasterAfterGesture, activeGestures == 0, link == nil else { return }
            pendingRasterAfterGesture = false
            scheduleRaster()
        }

        /// Whether a background bitmap upgrade should wait until the current pinch/pan or
        /// settle animation finishes (pure helper, unit-tested).
        static func shouldDeferRaster(sourceUpgrade: Bool, activeGestures: Int, isAnimating: Bool) -> Bool {
            sourceUpgrade && (activeGestures > 0 || isAnimating)
        }

        // MARK: Bitmap

        /// This canvas's newest bitmap job, readable from the render queue.
        private let latestRaster = LatestGeneration()

        /// The image changed: render it to a bitmap once it settles (slider drags change it
        /// every frame, and those frames render the graph directly, as before).
        func scheduleRaster() {
            // A different edit: the old bitmap is wrong now. The same edit from a sharper
            // source: keep showing the old one until the new one is ready.
            if rasterKey != contentKey {
                raster = nil
                rasterKey = nil
                pendingRasterAfterGesture = false
            }
            // The crop tool's base image only changes with its key (it has no sharper source):
            // a re-render of the editor that hands over an equal image keeps the bitmap, and
            // never starts another full-photo render under a crop animation.
            if placement != nil, raster != nil, rasterKey == contentKey { return }
            let sourceUpgrade = rasterKey == contentKey      // same edit, sharper/fit source
            if Self.shouldDeferRaster(sourceUpgrade: sourceUpgrade, activeGestures: activeGestures,
                                      isAnimating: link != nil) {
                rasterJob?.cancel()
                rasterJob = nil
                pendingRasterAfterGesture = true
                return
            }
            pendingRasterAfterGesture = false
            rasterJob?.cancel()
            rasterGeneration += 1
            latestRaster.set(rasterGeneration)
            guard let image else { return }
            let e = image.extent
            guard !e.isInfinite, e.width >= 1, e.height >= 1,
                  max(e.width, e.height) <= Self.rasterMaxSide else { return }
            let generation = rasterGeneration
            let key = contentKey
            let latest = latestRaster
            let job = DispatchWorkItem { [weak self] in
                Self.rasterQueue.async {
                    // A newer image arrived while this waited: skip it. Each render is the
                    // whole photo (4096 px from the RAW when zoomed in), and once started it
                    // can't be stopped, so stale ones queued behind each other and stalled
                    // the GPU during slider drags.
                    guard latest.get() == generation else { return }
                    let start = CACurrentMediaTime()
                    guard let bitmap = Self.renderToTexture(image, extent: e) else {
                        Diag.error(.editor, "canvas bitmap \(Int(e.width))×\(Int(e.height)) couldn't render")
                        return
                    }
                    let ms = Int((CACurrentMediaTime() - start) * 1000)
                    DispatchQueue.main.async {
                        guard let self, self.rasterGeneration == generation else { return }
                        self.raster = bitmap
                        self.rasterKey = key
                        self.view?.setNeedsDisplay()
                        self.placement?.rasterReady?()
                        Diag.log(.editor, "canvas bitmap \(Int(e.width))×\(Int(e.height)) in \(ms) ms")
                    }
                }
            }
            rasterJob = job
            // Soon when the sharper source arrives while zoomed in (same edit); otherwise
            // only after the edit pauses, zoomed in or not, so a slider drag doesn't queue
            // a full-photo render per step (it lagged badly zoomed in, on device).
            // The crop tool's image doesn't change during a drag (the crop is a placement),
            // so its bitmap is wanted at once: its gestures and animations draw from it.
            let soon = (sourceUpgrade && zoom.isZoomed) || placement != nil
            DispatchQueue.main.asyncAfter(deadline: .now() + (soon ? 0.02 : 0.3), execute: job)
        }

        /// Renders `image` once into a GPU texture and returns it as an image with the same
        /// extent (Display P3, 8 bits, as the CGImage was). Blocks the raster queue, not main.
        static func renderToTexture(_ image: CIImage, extent e: CGRect) -> CIImage? {
            let w = Int(e.width.rounded()), h = Int(e.height.rounded())
            guard w > 0, h > 0 else { return nil }
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
            desc.storageMode = .private
            guard let texture = EditPipeline.device.makeTexture(descriptor: desc),
                  let commandBuffer = EditPipeline.queue.makeCommandBuffer() else { return nil }
            let origin = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            EditPipeline.context.render(origin, to: texture, commandBuffer: commandBuffer,
                                        bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                        colorSpace: EditPipeline.displayColorSpace)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            guard commandBuffer.status == .completed,
                  let read = CIImage(mtlTexture: texture, options: [.colorSpace: EditPipeline.displayColorSpace])
            else { return nil }
            // Rendering into the texture and reading it back are both Core Image's, so the
            // rows come back upright (CanvasBitmapTests checks): only the origin moves back.
            return read.transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
        }

        /// What to draw: the bitmap when it shows the current edit, else the live graph.
        private var shownImage: CIImage? {
            if let raster, rasterKey == contentKey { return raster }
            return image
        }

        /// Core Image pixels of an image with extent `e` → drawable pixels, for a crop-tool
        /// placement (view points, y down) on a drawable `drawableHeight` pixels tall.
        static func transform(placing e: CGRect, with p: CropPlacement, pointsToPixels px: CGFloat,
                              drawableHeight: CGFloat) -> CGAffineTransform {
            let aspect = e.width / e.height
            // Never singular (a flip passes through zero width).
            let minScale = max(abs(p.sy), 1) * 0.004
            let sx = abs(p.sx) < minScale ? (p.sx < 0 ? -minScale : minScale) : p.sx
            // Pixels (y up) → base-normalized (0…1, y down).
            let toNormalized = CGAffineTransform(a: 1 / e.width, b: 0, c: 0, d: -1 / e.height,
                                                 tx: -e.minX / e.width, ty: 1 + e.minY / e.height)
            let toView = CGAffineTransform(translationX: -0.5, y: -0.5)
                .concatenating(CGAffineTransform(scaleX: aspect * sx, y: p.sy))
                .concatenating(CGAffineTransform(rotationAngle: CGFloat(p.angle)))
                .concatenating(CGAffineTransform(translationX: p.center.x, y: p.center.y))
            // Points (y down) → drawable pixels (y up).
            let toDrawable = CGAffineTransform(a: px, b: 0, c: 0, d: -px, tx: 0, ty: drawableHeight)
            return toNormalized.concatenating(toView).concatenating(toDrawable)
        }

        /// Composites `image` over a pure-black canvas of `drawableSize`, using either the
        /// crop tool's `placement` or the canvas's fit-and-zoom transform.
        static func composed(_ image: CIImage?, drawableSize size: CGSize, viewSize: CGSize,
                             zoom: ZoomState, placement: CropPlacement?) -> CIImage {
            let bounds = CGRect(origin: .zero, size: size)
            var output = CIImage(color: .black).cropped(to: bounds)
            guard let image, image.extent.width > 0, image.extent.height > 0, !image.extent.isInfinite else {
                return output
            }
            let px = viewSize.width > 0 ? size.width / viewSize.width : 1
            let e = image.extent
            let clipped = EditPipeline.clipToBounds(image, e)
            if let p = placement {
                output = clipped.transformed(by: Self.transform(placing: e, with: p, pointsToPixels: px,
                                                                drawableHeight: size.height))
                    .cropped(to: bounds).composited(over: output)
            } else {
                let fit = min(size.width / e.width, size.height / e.height)
                let scale = fit * zoom.scale
                // Centre the image, then move it by the pan (Core Image's y axis points up).
                let tx = size.width / 2 + zoom.offset.width * px - e.width * scale / 2
                let ty = size.height / 2 - zoom.offset.height * px - e.height * scale / 2
                let placed = clipped
                    .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                    .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    .transformed(by: CGAffineTransform(translationX: tx, y: ty))
                // Cropping to the screen means Core Image only renders what's visible.
                output = placed.cropped(to: bounds).composited(over: output)
            }
            return output
        }

        // MARK: Drawing

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            view.setNeedsDisplay()
        }

        func draw(in view: MTKView) {
            if inFlightFrames >= 2 {
                needsRedrawAfterFrame = true
                return
            }
            guard let drawable = view.currentDrawable,
                  let commandBuffer = EditPipeline.queue.makeCommandBuffer() else { return }
            inFlightFrames += 1
            needsRedrawAfterFrame = false
            let size = view.drawableSize
            let bounds = CGRect(origin: .zero, size: size)
            let fromBitmap = raster != nil && rasterKey == contentKey
            let output = Self.composed(shownImage, drawableSize: size, viewSize: view.bounds.size,
                                       zoom: zoom, placement: placement?.placement)
            EditPipeline.context.render(output, to: drawable.texture, commandBuffer: commandBuffer,
                                        bounds: bounds, colorSpace: EditPipeline.displayColorSpace)
            let trackStats = activeGestures > 0
            let stats = self.stats
            commandBuffer.addCompletedHandler { [weak self] cb in
                if trackStats {
                    stats.frame(gpuMs: (cb.gpuEndTime - cb.gpuStartTime) * 1000, fromBitmap: fromBitmap)
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.inFlightFrames = max(0, self.inFlightFrames - 1)
                    if self.needsRedrawAfterFrame {
                        self.needsRedrawAfterFrame = false
                        self.view?.setNeedsDisplay()
                    }
                }
            }
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}

/// The crop tool's hold on the editor canvas: where to draw the photo (nil = the canvas's own
/// fit and zoom), and hooks for when a new image or its bitmap arrives. Main thread only.
final class CanvasPlacement {
    private(set) var placement: CropPlacement?
    weak var view: UIView?
    /// The canvas's content key changed (a new image is about to draw).
    var contentChanged: ((Int) -> Void)?
    /// The bitmap of the current image is ready (gestures and animations draw from it).
    var rasterReady: (() -> Void)?

    func set(_ p: CropPlacement?) {
        guard p != placement else { return }
        placement = p
        view?.setNeedsDisplay()
    }
}

/// A generation counter shared between the main thread and a background queue.
final class LatestGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func set(_ v: Int) { lock.lock(); value = v; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

/// One gesture's frame timing (`MetalImageView`), filled from Metal's completion handlers
/// and logged once when the gesture ends.
final class GestureStats: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0, live = 0, total = 0.0, worst = 0.0, started = 0.0

    func begin() {
        lock.lock(); frames = 0; live = 0; total = 0; worst = 0; started = CACurrentMediaTime(); lock.unlock()
    }

    func frame(gpuMs: Double, fromBitmap: Bool) {
        lock.lock(); frames += 1; if !fromBitmap { live += 1 }; total += gpuMs; worst = max(worst, gpuMs); lock.unlock()
    }

    func end(zoom: CGFloat) {
        lock.lock()
        let line = String(format: "zoom gesture: %.1f s, %d frames (%.0f fps), %d drawn live (no bitmap yet), GPU %.1f ms avg / %.1f ms worst, at %.1f×",
                          CACurrentMediaTime() - started, frames, Double(frames) / max(CACurrentMediaTime() - started, 0.001),
                          live, frames > 0 ? total / Double(frames) : 0, worst, zoom)
        lock.unlock()
        Diag.log(.editor, line)
    }
}
