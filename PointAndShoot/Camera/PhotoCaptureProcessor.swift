import AVFoundation
import ImageIO
import UIKit

/// What a single shutter press is expected to produce and how to store it.
struct PhotoPlan {
    /// The RAW requested (nil: a processed photo only, where the lens has no RAW).
    var rawKind: Shot.Kind? = .bayerRAW
    /// Format of a processed-only fallback.
    var heif = true
    var fallbackNote: String?
    var location: TaggedLocation?
    /// The grade the new shot starts with (the active look).
    var look: EditRecipe?
    /// Active look ID at capture time (carried in the Lock Screen sidecar).
    var captureLookID: String?
    /// Count the RAW's clipped and dark share from its sensor buffer (`RawExposureCheck`).
    var checkExposure = true
    /// Stacked RAW: frames to capture and merge (0 = one frame).
    var stackFrames = 0
    /// Stacked RAW's comparison ProRAW: one ordinary ProRAW after the stack's frames.
    var compareProRAW = false
    /// The shot's id, chosen up front (a stack's, so its comparison can name it).
    var shotID = UUID()
    /// This shot is the ProRAW taken to compare with that stacked shot (`Shot.compareOf`).
    var compareOf: UUID?
    /// When the shutter was pressed (nil: when the shot is stored).
    var captured: Date?
    /// Protect highlights: the stops a stack's frames were asked to go under, and what the
    /// device's limits let them (the DNG's baseline gets the second back).
    var protectStops = 0
    var underexposure: Double = 0
}

/// Captured payload handed to either `ShotStore` (main app) or the Lock Screen session folder.
struct CapturedPhoto: Sendable {
    let id: UUID
    let original: Data
    let fileExtension: String
    let kind: Shot.Kind
    let capturePreview: Data?
    let recipe: EditRecipe
    let captureLookID: String?
    let captured: Date
    let exposureCheck: RawExposureCheck?
    let compareOf: UUID?
}

/// Writes GPS (and compass heading) into the photo file's own EXIF.
final class GPSCustomizer: NSObject, AVCapturePhotoFileDataRepresentationCustomizer {
    let location: TaggedLocation
    init(_ location: TaggedLocation) { self.location = location }

    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var metadata = photo.metadata
        metadata[kCGImagePropertyGPSDictionary as String] = location.exifGPS
        return metadata
    }
}

/// Collects one shot's files and stores them in the app's library (`ShotStore`). Nothing
/// goes to the iOS photo library here: that happens on export.
final class PhotoCaptureProcessor: NSObject, AVCapturePhotoCaptureDelegate {
    private let plan: PhotoPlan
    private let savePhoto: @Sendable (CapturedPhoto) async throws -> UUID
    private let willCapture: () -> Void
    private let thumbnail: (UIImage) -> Void
    private let completion: (_ message: String?, _ shotID: UUID?) -> Void

    private var rawData: Data?
    private var processedData: Data?
    private var previewJPEG: Data?
    private var exposureCheck: RawExposureCheck?
    private var sentThumbnail = false
    private var captureError: Error?
    /// Each photo as it arrives (Stacked RAW's comparison logs its capture time).
    var onPhoto: ((AVCapturePhoto) -> Void)?

    init(plan: PhotoPlan,
         savePhoto: @escaping @Sendable (CapturedPhoto) async throws -> UUID,
         willCapture: @escaping () -> Void,
         thumbnail: @escaping (UIImage) -> Void,
         completion: @escaping (_ message: String?, _ shotID: UUID?) -> Void) {
        self.plan = plan
        self.savePhoto = savePhoto
        self.willCapture = willCapture
        self.thumbnail = thumbnail
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        DispatchQueue.main.async { self.willCapture() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            captureError = error
            return
        }
        onPhoto?(photo)
        let data = plan.location.map { photo.fileDataRepresentation(with: GPSCustomizer($0)) }
            ?? photo.fileDataRepresentation()
        if photo.isRawPhoto {
            rawData = data
            if plan.checkExposure, exposureCheck == nil {
                exposureCheck = RawExposureCheck.measure(photo, fileData: data)
                if let exposureCheck { Diag.log(.capture, exposureCheck.logLine) }
            }
        } else {
            processedData = data
        }
        if !sentThumbnail, let cg = photo.previewCGImageRepresentation() {
            sentThumbnail = true
            let raw = (photo.metadata[kCGImagePropertyOrientation as String] as? UInt32) ?? 1
            let cgOrientation = CGImagePropertyOrientation(rawValue: raw) ?? .up
            previewJPEG = Shot.jpegData(of: cg, orientation: cgOrientation)
            let image = UIImage(cgImage: cg, scale: 1, orientation: UIImage.Orientation(cgOrientation))
            DispatchQueue.main.async { self.thumbnail(image) }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error = error ?? captureError {
            Diag.error(.capture, "capture failed", error)
            completion("Capture failed: \(error.localizedDescription)", nil)
            return
        }
        Diag.log(.capture, "captured: raw \(rawData.map { "\($0.count / 1024) KB" } ?? "none"), processed \(processedData.map { "\($0.count / 1024) KB" } ?? "none")")
        let plan = self.plan
        let original: Data
        let ext: String
        let kind: Shot.Kind
        if let rawData {
            original = rawData; ext = "dng"; kind = plan.rawKind ?? .bayerRAW
        } else if let processedData {
            original = processedData; ext = plan.heif ? "heic" : "jpg"; kind = .processed
        } else {
            completion("Nothing was captured", nil)
            return
        }
        let check = rawData != nil ? exposureCheck : nil
        let captured = CapturedPhoto(
            id: plan.shotID,
            original: original,
            fileExtension: ext,
            kind: kind,
            capturePreview: previewJPEG,
            recipe: plan.look ?? EditRecipe(),
            captureLookID: plan.captureLookID,
            captured: plan.captured ?? Date(),
            exposureCheck: check,
            compareOf: plan.compareOf
        )
        let note = plan.fallbackNote
        let savePhoto = self.savePhoto
        Task { @MainActor in
            do {
                let id = try await savePhoto(captured)
                self.completion(note, id)
            } catch {
                Diag.error(.save, "couldn't store the shot", error)
                self.completion("Couldn't save: \(error.localizedDescription)", nil)
            }
        }
    }
}

extension UIImage.Orientation {
    init(_ cg: CGImagePropertyOrientation) {
        switch cg {
        case .up: self = .up
        case .upMirrored: self = .upMirrored
        case .down: self = .down
        case .downMirrored: self = .downMirrored
        case .left: self = .left
        case .leftMirrored: self = .leftMirrored
        case .right: self = .right
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}

/// Runs look bakes strictly one after another, in capture order.
actor BakeQueue {
    static let shared = BakeQueue()
    private var tail: Task<Void, Never>?

    func run(_ operation: @escaping @Sendable () async -> Void) async {
        let previous = tail
        let task = Task {
            await previous?.value
            await operation()
        }
        tail = task
        await task.value
    }
}
