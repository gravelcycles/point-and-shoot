import AVFoundation
import UIKit

/// All lenses at once (experimental): one press, one photo from every back camera at the
/// same instant, through the virtual multi-camera device's constituent photo delivery.
///
/// Apple only offers Bayer RAW on single cameras, so these come as ProRAW where the phone
/// allows it with constituent delivery (unknown until tried on a device), else as processed
/// HEIF (or JPEG). `AllLenses` holds the pure decisions; the processor saves each lens's
/// photo as its own shot, grouped (`Shot.groupID`, `Shot.groupZoom`).
enum AllLenses {
    enum Format: String, CaseIterable {
        case proRAW, heif, jpeg

        var label: String {
            switch self {
            case .proRAW: "ProRAW"
            case .heif: "HEIF"
            case .jpeg: "JPEG"
            }
        }
    }

    /// The formats to try, best first, skipping any that already failed with this setup.
    static func formats(proRAW: Bool, hevc: Bool, failed: Set<Format>) -> [Format] {
        var out: [Format] = []
        if proRAW { out.append(.proRAW) }
        out.append(hevc ? .heif : .jpeg)
        return out.filter { !failed.contains($0) }
    }

    /// The zoom the main camera's frame sits at on a virtual device: 1 unless it has an
    /// ultra wide, which owns 1.0 (then the main camera starts at the first switch-over).
    static func mainZoom(hasUltraWide: Bool, switchOvers: [CGFloat]) -> CGFloat {
        hasUltraWide ? (switchOvers.first ?? 2) : 1
    }

    /// The zoom All lenses runs the virtual device at: its widest (1.0 = the ultra wide's whole
    /// frame). Constituent photos from cameras wider than the current zoom come back cropped to
    /// it: at the main camera's view the 0.5 photo was only the 1× frame (the owner: ".5 only
    /// shows what appeared in the 1 viewfinder"). At the widest, every lens shoots its own
    /// full frame, and the viewfinder shows the whole 0.5 picture.
    static let viewZoom: CGFloat = 1

    /// Where each narrower lens's photo sits in the widest lens's frame, as a centred share of
    /// its width and height (0.5 → 1×: 0.5, 2×: 0.25), for the viewfinder's guides. Widest
    /// first, the widest itself left out.
    static func guides(relativeZooms: [CGFloat]) -> [(zoom: CGFloat, fraction: CGFloat)] {
        let zooms = Array(Set(relativeZooms.filter { $0 > 0 })).sorted()
        guard let widest = zooms.first else { return [] }
        return zooms.dropFirst().map { ($0, widest / $0) }
    }

    /// Capture times for a group, widest first, a millisecond apart, so the library (which
    /// orders by time) keeps them together and in lens order.
    static func captureDates(base: Date, zooms: [CGFloat]) -> [CGFloat: Date] {
        var out: [CGFloat: Date] = [:]
        for (k, z) in zooms.sorted().enumerated() { out[z] = base.addingTimeInterval(Double(k) * 0.001) }
        return out
    }
}

/// Collects the photos one constituent-delivery request returns (one per lens) and stores
/// each as a shot once the request finishes.
final class AllLensesCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private let plan: PhotoPlan
    private let format: AllLenses.Format
    /// Each constituent camera's zoom relative to the main lens (0.5, 1, 2…).
    private let zooms: [AVCaptureDevice.DeviceType: CGFloat]
    private let willCapture: () -> Void
    private let thumbnail: (UIImage) -> Void
    /// `formatFailed`: no photo at all came back, so the next press should try another format.
    /// `mainID`: the main lens's shot (the one the camera's thumbnail opens).
    private let completion: (_ message: String?, _ shotIDs: [UUID], _ mainID: UUID?, _ formatFailed: Bool) -> Void

    private struct Frame {
        var zoom: CGFloat
        var data: Data
        var raw: Bool
        var preview: Data?
        var check: RawExposureCheck?
    }

    private var frames: [Frame] = []
    private var errors = 0
    private var sentThumbnail = false
    private let started = Date()

    init(plan: PhotoPlan, format: AllLenses.Format, zooms: [AVCaptureDevice.DeviceType: CGFloat],
         willCapture: @escaping () -> Void, thumbnail: @escaping (UIImage) -> Void,
         completion: @escaping (_ message: String?, _ shotIDs: [UUID], _ mainID: UUID?, _ formatFailed: Bool) -> Void) {
        self.plan = plan
        self.format = format
        self.zooms = zooms
        self.willCapture = willCapture
        self.thumbnail = thumbnail
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        DispatchQueue.main.async { self.willCapture() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let source = photo.sourceDeviceType
        let zoom = source.flatMap { zooms[$0] } ?? 1
        if let error {
            errors += 1
            Diag.error(.capture, "all lenses: \(source?.rawValue ?? "?") failed", error)
            return
        }
        let customizer = plan.location.map { GPSCustomizer($0) }
        guard let data = customizer.map({ photo.fileDataRepresentation(with: $0) }) ?? photo.fileDataRepresentation() else {
            errors += 1
            Diag.error(.capture, "all lenses: \(source?.rawValue ?? "?") had no file data")
            return
        }
        var preview: Data?
        if let cg = photo.previewCGImageRepresentation() {
            let raw = (photo.metadata[kCGImagePropertyOrientation as String] as? UInt32) ?? 1
            let o = CGImagePropertyOrientation(rawValue: raw) ?? .up
            preview = Shot.jpegData(of: cg, orientation: o)
            // The main lens's view is the thumbnail (it's what the viewfinder showed).
            if !sentThumbnail && zoom == 1 {
                sentThumbnail = true
                let image = UIImage(cgImage: cg, scale: 1, orientation: UIImage.Orientation(o))
                DispatchQueue.main.async { self.thumbnail(image) }
            }
        }
        let check = photo.isRawPhoto && plan.checkExposure ? RawExposureCheck.measure(photo, fileData: data) : nil
        let dims = photo.resolvedSettings.photoDimensions
        Diag.log(.capture, "all lenses: \(LensZoom.label(zoom))× (\(source?.rawValue ?? "?")) \(photo.isRawPhoto ? "RAW" : "processed") "
                 + "\(dims.width)×\(dims.height), \(data.count / 1024) KB")
        frames.append(Frame(zoom: zoom, data: data, raw: photo.isRawPhoto, preview: preview, check: check))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { Diag.error(.capture, "all lenses: capture failed", error) }
        Diag.log(.capture, String(format: "all lenses: %d photos (%d failed) as %@ in %.2f s",
                                  frames.count, errors, format.label, Date().timeIntervalSince(started)))
        guard !frames.isEmpty else {
            completion("Couldn't shoot all lenses as \(format.label)", [], nil, true)
            return
        }
        let group = UUID()
        let base = Date()
        let dates = AllLenses.captureDates(base: base, zooms: frames.map(\.zoom))
        let frames = self.frames.sorted { $0.zoom < $1.zoom }
        let look = plan.look ?? EditRecipe()
        let heif = format != .jpeg
        let note = errors > 0 ? "\(frames.count) of \(frames.count + errors) lenses saved" : nil
        Task { @MainActor in
            var ids: [UUID] = []
            var mainID: UUID?
            var failure: String?
            for f in frames {
                do {
                    #if !APP_EXTENSION
                    let shot = try await ShotStore.shared.add(
                        original: f.data, fileExtension: f.raw ? "dng" : (heif ? "heic" : "jpg"),
                        kind: f.raw ? .proRAW : .processed, capturePreview: f.preview, recipe: look,
                        captured: dates[f.zoom] ?? base, exposureCheck: f.check,
                        group: (id: group, zoom: Double(f.zoom)))
                    ids.append(shot.id)
                    if f.zoom == 1 || mainID == nil { mainID = shot.id }
                    #else
                    throw NSError(domain: "PointAndShoot", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "All lenses isn't available from the Lock Screen"])
                    #endif
                } catch {
                    Diag.error(.save, "all lenses: couldn't store the \(LensZoom.label(f.zoom))× photo", error)
                    failure = "Couldn't save: \(error.localizedDescription)"
                }
            }
            self.completion(failure ?? note, ids, mainID, false)
        }
    }
}
