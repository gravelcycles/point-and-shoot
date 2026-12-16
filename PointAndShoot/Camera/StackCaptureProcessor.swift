import AVFoundation
import CoreImage
import CoreVideo
import UIKit

/// Captures a burst of identical Bayer RAW frames (a few manual-exposure brackets, fired one
/// after another) and merges them into one DNG (`BayerStack`, `DNGPatcher`): the first
/// frame's DNG keeps all its metadata and gets the merged mosaic.
///
/// Each frame's sensor buffer is copied off the camera at once (its buffers belong to a
/// pool) and merged on a serial queue while the next frames arrive, so memory stays about
/// one accumulator plus the frames waiting. If anything doesn't line up (the buffer and the
/// DNG disagree on size, or fewer than two frames arrive) the first frame is kept as an
/// ordinary Bayer RAW and the log says why.
final class StackCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private let plan: PhotoPlan
    private let frames: Int
    private var pending: [AVCapturePhotoSettings]
    /// Fires the next bracket (on the session queue); `last` is the stack's final bracket.
    private let fire: (_ request: AVCapturePhotoSettings, _ last: Bool, StackCaptureProcessor) -> Void
    private let willCapture: () -> Void
    private let thumbnail: (UIImage) -> Void
    /// All frames are in: the photographer can move.
    private let framesDone: (_ received: Int) -> Void
    private let completion: (_ message: String?, _ shotID: UUID?) -> Void

    private let mergeQueue = DispatchQueue(label: "stack.merge", qos: .userInitiated)
    private var stack: BayerStack?
    private var referenceDNG: Data?
    private var previewJPEG: Data?
    private var exposureCheck: RawExposureCheck?
    private var received = 0
    private var failures = 0
    private var firstFrameAt: CFAbsoluteTime = 0
    private var lastFrameAt: CFAbsoluteTime = 0
    private var bufferSize: (w: Int, h: Int)?
    private var levels: (black: Double, white: Double) = (0, 16_383)
    /// The buffer is in finer units than the DNG (a shift), if they disagree.
    private var unitShift: Float = 1
    private var stackUnusable: String?
    private var started = CFAbsoluteTimeGetCurrent()

    /// Called once the shot is stored (or failed), so the controller lets go of it.
    var onRelease: ((StackCaptureProcessor) -> Void)?
    /// Each frame as it arrives (the comparison ProRAW's timing is measured from the first).
    var onFrame: ((AVCapturePhoto) -> Void)?

    init(plan: PhotoPlan, frames: Int, requests: [AVCapturePhotoSettings],
         fire: @escaping (_ request: AVCapturePhotoSettings, _ last: Bool, StackCaptureProcessor) -> Void,
         willCapture: @escaping () -> Void,
         thumbnail: @escaping (UIImage) -> Void,
         framesDone: @escaping (Int) -> Void,
         completion: @escaping (_ message: String?, _ shotID: UUID?) -> Void) {
        self.plan = plan
        self.frames = frames
        self.pending = requests
        self.fire = fire
        self.willCapture = willCapture
        self.thumbnail = thumbnail
        self.framesDone = framesDone
        self.completion = completion
    }

    /// Fires the first bracket; the rest follow as each one finishes.
    func start() {
        started = CFAbsoluteTimeGetCurrent()
        fireNext()
    }

    private func fireNext() {
        guard !pending.isEmpty else { return }
        let request = pending.removeFirst()
        fire(request, pending.isEmpty, self)
    }

    /// A later bracket was refused when fired: finish with the frames already in.
    func bracketRefused() {
        pending.removeAll()
        wrapUp()
    }

    // MARK: - Delegate

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        if received == 0 && failures == 0 { DispatchQueue.main.async { self.willCapture() } }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            failures += 1
            Diag.error(.capture, "stack frame failed", error)
            return
        }
        guard photo.isRawPhoto, let buffer = photo.pixelBuffer else {
            failures += 1
            Diag.error(.capture, "stack frame had no RAW buffer")
            return
        }
        onFrame?(photo)
        let now = CFAbsoluteTimeGetCurrent()
        if received == 0 {
            firstFrameAt = now
            firstFrame(photo, buffer: buffer)
        } else {
            Diag.log(.capture, String(format: "stack frame %d after %.0f ms", received + 1, (now - lastFrameAt) * 1000))
            if stackUnusable == nil, let (samples, stride) = copySamples(buffer) {
                let shift = unitShift
                mergeQueue.async { [weak self] in
                    guard let self, let stack = self.stack else { return }
                    let t = CFAbsoluteTimeGetCurrent()
                    let input = shift == 1 ? samples : samples.map { UInt16(Float($0) / shift) }
                    let report = input.withUnsafeBufferPointer { stack.add($0, rowStride: stride) }
                    Diag.log(.capture, String(format: "stack merged frame %d in %.0f ms: median shift %.0f px, weight %.2f",
                                              stack.frameCount, (CFAbsoluteTimeGetCurrent() - t) * 1000,
                                              report?.medianShift ?? -1, report?.meanWeight ?? -1))
                }
            }
        }
        lastFrameAt = now
        received += 1
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { Diag.error(.capture, "stack bracket failed", error) }
        if !pending.isEmpty && error == nil {
            fireNext()
            return
        }
        pending.removeAll()
        wrapUp()
    }

    private var wrappedUp = false

    /// The last bracket is in (or one failed): the camera is free; merge and save.
    private func wrapUp() {
        guard !wrappedUp else { return }
        wrappedUp = true
        Diag.log(.capture, String(format: "stack: %d of %d frames in %.2f s (%d failed)",
                                  received, frames, lastFrameAt - firstFrameAt, failures))
        let got = received
        DispatchQueue.main.async { self.framesDone(got) }
        mergeQueue.async { self.finish() }
    }

    // MARK: - Frames

    private func firstFrame(_ photo: AVCapturePhoto, buffer: CVPixelBuffer) {
        let customizer = plan.location.map { GPSCustomizer($0) }
        let data = customizer.map { photo.fileDataRepresentation(with: $0) } ?? photo.fileDataRepresentation()
        referenceDNG = data
        if var cg = photo.previewCGImageRepresentation() {
            let raw = (photo.metadata[kCGImagePropertyOrientation as String] as? UInt32) ?? 1
            let o = CGImagePropertyOrientation(rawValue: raw) ?? .up
            // Protect highlights: the frames are k stops dark; the stand-in shouldn't be.
            if plan.underexposure > 0, let bright = Self.brightened(cg, stops: plan.underexposure) { cg = bright }
            previewJPEG = Shot.jpegData(of: cg, orientation: o)
            let image = UIImage(cgImage: cg, scale: 1, orientation: UIImage.Orientation(o))
            DispatchQueue.main.async { self.thumbnail(image) }
        }
        if plan.checkExposure {
            exposureCheck = RawExposureCheck.measure(photo, fileData: data)
            if let exposureCheck { Diag.log(.capture, exposureCheck.logLine + " (stack frame 1)") }
        }
        if let data, let l = DNGPatcher.levels(in: data) ?? RawExposureCheck.dngLevels(data) { levels = l }

        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard AVCapturePhotoOutput.isBayerRAWPixelFormat(format), CVPixelBufferGetPlaneCount(buffer) == 0 else {
            stackUnusable = "buffer \(RawExposureCheck.fourCC(format)) isn't a Bayer mosaic"
            return
        }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        bufferSize = (w, h)
        if let data {
            do {
                let raw = try DNGPatcher.rawImage(in: data)
                if raw.width != w || raw.height != h {
                    stackUnusable = "buffer \(w)×\(h) vs DNG \(raw.width)×\(raw.height)"
                } else {
                    Diag.log(.capture, "stack reference: \(w)×\(h) \(RawExposureCheck.fourCC(format)), DNG \(raw.bitsPerSample)-bit, "
                             + "compression \(raw.compression), \(raw.tiled ? "tiles \(raw.tileWidth)×\(raw.tileHeight)" : "strips"), "
                             + "black \(Int(levels.black)), white \(Int(levels.white))")
                }
            } catch {
                stackUnusable = "DNG not readable: \(error)"
            }
        } else {
            stackUnusable = "no DNG"
        }
        guard stackUnusable == nil, let (samples, stride) = copySamples(buffer) else { return }
        // A buffer brighter than the DNG's white level is in finer units (say 14-bit samples
        // under a 12-bit white level): bring it to the DNG's.
        let brightest = Double(samples.max() ?? 0)
        if brightest > levels.white * 1.05 {
            var shift: Float = 1
            while Double(shift) < 16 && brightest / Double(shift) > levels.white * 1.05 { shift *= 2 }
            unitShift = shift
            Diag.log(.capture, "stack: buffer peaks at \(Int(brightest)) over white \(Int(levels.white)); dividing by \(Int(shift))")
        }
        let shift = unitShift
        let black = Float(levels.black), white = Float(levels.white)
        mergeQueue.async { [weak self] in
            let input = shift == 1 ? samples : samples.map { UInt16(Float($0) / shift) }
            self?.stack = input.withUnsafeBufferPointer {
                BayerStack(reference: $0, width: w, height: h, rowStride: stride, black: black, white: white)
            }
            if self?.stack == nil { self?.stackUnusable = "reference not stackable" }
        }
    }

    /// The merged DNG, checked against the camera's own frame 1 (`StackCheck`): developed
    /// plainly, the two must be equally bright. A merge off by a power of two (the buffer in
    /// other units than the DNG) is rescaled; with a LinearizationTable, the identity table is
    /// tried too. The best match is kept, and every try is logged. If nothing develops (the
    /// simulator), the first build is kept as before.
    private func checkedMerge(_ stack: BayerStack, reference: Data, samples: [UInt16], scale: Int) throws -> Data {
        let noise = Self.effectiveFrames(stack.reports)
        func build(_ samples: [UInt16], identity: Bool) throws -> Data {
            try DNGPatcher.replacingRaw(in: reference, samples: samples, width: stack.width, height: stack.height,
                                        scale: scale, noiseDivisor: noise, identityLinearization: identity)
        }
        let first = try build(samples, identity: false)
        let t = CFAbsoluteTimeGetCurrent()
        guard let ref = StackCheck.luminance(of: reference) else {
            Diag.log(.capture, "stack check: frame 1 didn't develop; kept the merge unchecked")
            return first
        }
        func measure(_ dng: Data) -> StackCheck.Fit? {
            StackCheck.luminance(of: dng).flatMap { StackCheck.fit(reference: ref, candidate: $0) }
        }
        let table = DNGPatcher.linearizationCount(in: reference)
        var best: (data: Data, fit: StackCheck.Fit, name: String)?
        func consider(_ data: Data, _ name: String) -> StackCheck.Fit? {
            guard let fit = measure(data) else {
                Diag.log(.capture, "stack check: \(name) didn't develop")
                return nil
            }
            Diag.log(.capture, "stack check: \(name): \(fit.line)")
            if best == nil || fit.error < best!.fit.error { best = (data, fit, name) }
            return fit
        }
        var tries: [(identity: Bool, name: String)] = [(false, table > 0 ? "merge (camera's table)" : "merge")]
        if table > 0 { tries.append((true, "merge (identity table)")) }
        for (k, attempt) in tries.enumerated() {
            let data = k == 0 ? first : try build(samples, identity: attempt.identity)
            guard let fit = consider(data, attempt.name) else { continue }
            if fit.isMatch { break }
            // Off by a power of two: the buffer's units. Rescale and measure again.
            let factor = StackCheck.unitFactor(slope: fit.slope)
            if factor != 1 {
                let rescaled = stack.result16(scale: Float(Double(scale) / factor))
                let name = attempt.name + String(format: " ÷%g", factor)
                if let again = consider(try build(rescaled, identity: attempt.identity), name), again.isMatch { break }
            }
        }
        Diag.log(.capture, String(format: "stack check: frame 1 %@%@; kept %@ in %.0f ms",
                                  table > 0 ? "has a \(table)-entry linearization table" : "has no linearization table",
                                  best.map { $0.fit.isMatch ? "" : " (no match: \($0.fit.line))" } ?? "",
                                  best?.name ?? "the unchecked merge", (CFAbsoluteTimeGetCurrent() - t) * 1000))
        return best?.data ?? first
    }

    /// The buffer's samples, copied (row stride in samples).
    private func copySamples(_ buffer: CVPixelBuffer) -> ([UInt16], Int)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let h = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard rowBytes % 2 == 0 else { return nil }
        let count = rowBytes / 2 * h
        let samples = [UInt16](UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt16.self), count: count))
        return (samples, rowBytes / 2)
    }

    // MARK: - Finish (merge queue)

    private func finish() {
        guard let reference = referenceDNG else {
            DispatchQueue.main.async {
                self.completion("Capture failed: no frames", nil)
                self.onRelease?(self)
            }
            return
        }
        var original = reference
        var stacked = 1
        var note: String?
        var check = exposureCheck
        if let stack, stackUnusable == nil, stack.frameCount >= 2 {
            let t = CFAbsoluteTimeGetCurrent()
            let scale = DNGPatcher.usableScale(in: reference, white: levels.white)
            let samples = stack.result16(scale: Float(scale))
            // What the merged RAW recorded, to set against frame 1's (and a plain shot's).
            if plan.checkExposure {
                let s = Double(scale)
                let merged: RawExposureCheck? = samples.withUnsafeBytes { buf in
                    buf.baseAddress.flatMap {
                        RawExposureCheck.measureBayer($0, width: stack.width, height: stack.height, rowBytes: stack.width * 2,
                                                      black: levels.black * s, white: levels.white * s)
                    }
                }
                if let merged {
                    Diag.log(.capture, merged.logLine + String(format: " (merged stack, %d frames)", stack.frameCount))
                    check = merged
                }
            }
            do {
                original = try checkedMerge(stack, reference: reference, samples: samples, scale: scale)
                stacked = stack.frameCount
                Diag.log(.capture, String(format: "stack: wrote %d frames (×%d precision, %.1f effective) in %.0f ms; %d KB → %d KB; total %.1f s",
                                          stacked, scale, Self.effectiveFrames(stack.reports),
                                          (CFAbsoluteTimeGetCurrent() - t) * 1000, reference.count / 1024, original.count / 1024,
                                          CFAbsoluteTimeGetCurrent() - started))
            } catch {
                Diag.error(.capture, "stack: couldn't write the merged DNG (\(error)); keeping the first frame")
                note = "Couldn't stack: kept one frame"
            }
        } else {
            let why = stackUnusable ?? (received < 2 ? "only \(received) frame" : "no stack")
            Diag.log(.capture, "stack: kept the first frame (\(why))")
            note = "Couldn't stack: kept one frame"
        }
        self.stack = nil
        // Protect highlights: the frames went k stops under; the baseline brings the photo
        // back in every develop. Without it the photo would just be dark, so say so.
        var underexposure: Double?
        if plan.underexposure > 0 {
            do {
                original = try DNGPatcher.withBaselineExposure(adding: plan.underexposure, to: original)
                underexposure = plan.underexposure
                Diag.log(.capture, String(format: "stack: protect highlights −%.2f EV; DNG baseline now %+.2f",
                                          plan.underexposure, (try? DNGPatcher.baselineExposure(in: original)) ?? .nan))
            } catch {
                Diag.error(.capture, "stack: couldn't raise the DNG's baseline exposure (\(error)); the photo is \(plan.underexposure) EV dark")
                note = note ?? "Couldn't brighten the protected stack: it's dark"
            }
            // The viewer's "dark" note is about mistakes, not a deliberate underexposure.
            check?.medianStopsUnder -= underexposure ?? 0
        }
        let preview = previewJPEG
        let look = plan.look ?? EditRecipe()
        let frames = stacked
        Task { @MainActor in
            do {
                #if !APP_EXTENSION
                let shot = try await ShotStore.shared.add(original: original, fileExtension: "dng", kind: .bayerRAW,
                                                          capturePreview: preview, recipe: look, id: self.plan.shotID,
                                                          exposureCheck: check, stackFrames: frames > 1 ? frames : nil,
                                                          stackUnderexposure: underexposure,
                                                          // The develop's shadow bias follows the frames
                                                          // down, so the shadows aren't crushed k stops.
                                                          shadowBiasStops: underexposure)
                self.completion(note, shot.id)
                #else
                throw NSError(domain: "PointAndShoot", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "Stacked RAW isn't available from the Lock Screen"])
                #endif
            } catch {
                Diag.error(.save, "couldn't store the stacked shot", error)
                self.completion("Couldn't save: \(error.localizedDescription)", nil)
            }
            self.onRelease?(self)
        }
    }

    /// The quick preview `stops` brighter (a protected stack's frames are dark).
    static func brightened(_ cg: CGImage, stops: Double) -> CGImage? {
        let image = CIImage(cgImage: cg).applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
        return EditPipeline.context.createCGImage(image, from: image.extent)
    }

    /// How many frames' worth of noise the merge averaged: 1 + the mean weight of each.
    static func effectiveFrames(_ reports: [BayerStack.FrameReport]) -> Double {
        1 + reports.reduce(0) { $0 + $1.meanWeight }
    }
}

/// When Stacked RAW's frames and its comparison ProRAW were captured
/// (`AVCapturePhoto.timestamp`, the host clock), from whichever delegate queue each arrives
/// on, so the log can say how far apart the two pictures of "the same moment" are.
final class StackCompareClock {
    private let lock = NSLock()
    private var first: Double?
    private var last: Double?

    /// A stack frame arrived.
    func frame(_ time: CMTime) {
        guard time.isNumeric else { return }
        lock.lock()
        if first == nil { first = time.seconds }
        last = time.seconds
        lock.unlock()
    }

    /// The comparison ProRAW arrived: the log line with its gap.
    func comparison(_ time: CMTime) -> String {
        lock.lock()
        let (first, last) = (self.first, self.last)
        lock.unlock()
        return Self.gapLine(first: first, last: last, comparison: time.isNumeric ? time.seconds : nil)
    }

    /// "stack compare: ProRAW captured 412 ms after the stack's first frame (95 ms after its
    /// last)", in seconds on one clock; says so when a time is missing.
    static func gapLine(first: Double?, last: Double?, comparison: Double?) -> String {
        guard let comparison, let first else {
            return "stack compare: ProRAW captured (\(comparison == nil ? "no capture time" : "the stack's first frame time is unknown"))"
        }
        var line = String(format: "stack compare: ProRAW captured %.0f ms after the stack's first frame", (comparison - first) * 1000)
        if let last, last > first { line += String(format: " (%.0f ms after its last)", (comparison - last) * 1000) }
        return line
    }
}
