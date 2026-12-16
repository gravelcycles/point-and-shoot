import AppIntents
import Foundation

/// Data the app and its Lock Screen capture extension hand each other via `CameraCaptureIntent`
/// (system-enforced 4 KB limit — keep strictly lightweight scalars, never frozen LUTs).
struct LockedCaptureContext: Codable, Sendable, Equatable {
    var mode: String = "photo"
    var updatedAt: Date?

    // Capture format & photo controls
    var rawMode: String?
    var proRAWAvailable: Bool?
    var resolution: String?
    var flash: String?
    var selfTimer: Int?
    var captureLook: String?
    /// True whenever `captureLook` was explicitly captured in this context (distinguishes
    /// "explicitly Original / nil" from an older context that didn't carry look fields).
    var hasCaptureLook: Bool?
    var lookSet: String?
    var hasLookSet: Bool?
    var plainLiveView: Bool?
    var lastLensID: String?

    // Viewfinder assists & camera behavior
    var showGrid: Bool?
    var showLevel: Bool?
    var showHistogram: Bool?
    var focusPeaking: Bool?
    var peakingColor: String?
    var zebras: Bool?
    var zebraThreshold: Double?
    var frameLines: String?
    var volumeShutter: Bool?
    var saveLocation: Bool?
    var haptics: Bool?
    var shutterSound: Bool?
}

/// Keys carried in `NSUserActivity.userInfo` when the Lock Screen extension hands off to
/// the main app via `LockedCameraCaptureSession.openApplication(for:)`.
enum LockedCaptureHandoff {
    static let destinationKey = "lockedCapture.destination"
    static let fileNameKey = "lockedCapture.fileName"

    enum Destination: String {
        case camera
        case settings
        case library
        case viewer
        case edit
    }
}

/// Lightweight sidecar written next to a parked Lock Screen capture (`<stem>.meta.json`) so
/// the main app's importer preserves ProRAW vs Bayer RAW and the look picked on the Lock Screen.
/// Uses `.meta.json` and `.preview` extensions so the importer never treats sidecars as photos.
struct LockedShotSidecar: Codable, Sendable, Equatable {
    var kindRaw: String
    var captureLook: String?
    var hasCaptureLook: Bool = true
    var captured: Date?

    static func metaURL(for mediaURL: URL) -> URL {
        mediaURL.deletingPathExtension().appendingPathExtension("meta.json")
    }

    static func previewURL(for mediaURL: URL) -> URL {
        mediaURL.deletingPathExtension().appendingPathExtension("preview")
    }
}

/// The one intent the Lock Screen, Control Center and the Action button use to open the
/// camera. Compiled into the app, the Control widget and the capture extension.
/// Locked: the system runs the capture extension (no unlock needed).
/// Unlocked: the system opens the app.
@available(iOS 18.0, *)
struct PointAndShootCaptureIntent: CameraCaptureIntent {
    typealias AppContext = LockedCaptureContext

    static let title: LocalizedStringResource = "Point & Shoot"
    static let description = IntentDescription("Open the camera straight from the Lock Screen, Control Center or the Action button.")

    @MainActor
    func perform() async throws -> some IntentResult {
        .result()
    }
}
