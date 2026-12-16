import AVFoundation
import ImageIO
import LockedCameraCapture
import Observation
import SwiftUI
import UIKit

/// Runs from the Lock Screen, Control Center or Action Button without unlocking.
/// Reuses the app's `CameraController`, `CameraView`, `TopBar`, `ControlStrip` and Metal
/// viewfinder so orientation, lenses/zoom, ProRAW vs Bayer RAW, manual controls and live
/// Looks behave identically to the main app. Editing and Settings hand off to the full app.
@main
struct PointAndShootLockedCapture: LockedCameraCaptureExtension {
    var body: some LockedCameraCaptureExtensionScene {
        LockedCameraCaptureUIScene { session in
            LockedCaptureView(session: session)
        }
    }
}

struct LockedCaptureView: View {
    let session: LockedCameraCaptureSession
    @State private var camera: CameraController
    @State private var lockedStore: LockedShotStore
    @State private var showViewer = false

    init(session: LockedCameraCaptureSession) {
        self.session = session
        let controller = CameraController()
        let store = LockedShotStore(spilloverURL: session.sessionContentURL)
        controller.onSavePhoto = { [weak store, weak controller] photo in
            guard let store else {
                throw NSError(domain: "PointAndShoot", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "Capture session ended"])
            }
            let renderer = controller?.renderer
            let id = try await store.save(photo, renderer: renderer)
            if let c = controller {
                await MainActor.run { c.releaseCaptureThumbnail() }
            }
            return id
        }
        _camera = State(initialValue: controller)
        _lockedStore = State(initialValue: store)
    }

    var body: some View {
        CameraView(
            camera: camera,
            lockedThumbnail: lockedStore.newest?.thumbnail,
            lockedShotCount: lockedStore.shots.count,
            showLockedViewer: $showViewer,
            onOpenSettings: { openApp(.settings) }
        )
        .fullScreenCover(isPresented: $showViewer) {
            LockedSessionViewer(store: lockedStore, camera: camera) { dest, fileName in
                openApp(dest, fileName: fileName)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            FilmPipeline.clearCaches()
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
    }

    private func openApp(_ destination: LockedCaptureHandoff.Destination, fileName: String? = nil) {
        Task { @MainActor in
            // Wait briefly if a shot is still writing to sessionContentURL before handing off.
            let deadline = ContinuousClock.now + .seconds(3)
            while camera.capturesInFlight > 0 && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            let activity = NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture)
            var info: [AnyHashable: Any] = [LockedCaptureHandoff.destinationKey: destination.rawValue]
            if let fileName { info[LockedCaptureHandoff.fileNameKey] = fileName }
            activity.userInfo = info
            try? await session.openApplication(for: activity)
        }
    }
}

// MARK: - Session-only photo store

/// One photo taken during this locked session (parked in `session.sessionContentURL` for
/// the main app's `LockedCaptureImporter` to import on next open).
struct LockedShot: Identifiable, Hashable {
    let id: UUID
    let fileURL: URL
    let metaURL: URL
    let previewURL: URL
    let captured: Date
    let kind: Shot.Kind
    let lookID: String?
    let recipe: EditRecipe
    let thumbnail: UIImage?
    let pixelSize: CGSize
    let exposureLine: String

    var fileName: String { fileURL.lastPathComponent }

    var kindLabel: String {
        switch kind {
        case .proRAW: "ProRAW"
        case .bayerRAW, .imported: "RAW"
        case .processed: "HEIF"
        }
    }

    static func == (lhs: LockedShot, rhs: LockedShot) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Holds only metadata and small thumbnails for shots taken during THIS locked session.
/// Full-size RAW data is written straight to `spilloverURL` and never retained in RAM.
@MainActor
@Observable
final class LockedShotStore {
    let spilloverURL: URL
    /// Oldest first, newest last (matches `PhotoViewer`'s horizontal pager).
    private(set) var shots: [LockedShot] = []

    var newest: LockedShot? { shots.last }

    init(spilloverURL: URL) {
        self.spilloverURL = spilloverURL
    }

    func shot(_ id: UUID) -> LockedShot? {
        shots.first { $0.id == id }
    }

    func save(_ photo: CapturedPhoto, renderer: PreviewRenderer?) async throws -> UUID {
        let id = UUID()
        let spillover = self.spilloverURL
        let stamp = Int(photo.captured.timeIntervalSince1970 * 1000)
        let suffix = String(id.uuidString.prefix(6)).lowercased()
        let fileURL = spillover.appendingPathComponent("\(stamp)-\(suffix).\(photo.fileExtension)")
        let metaURL = LockedShotSidecar.metaURL(for: fileURL)
        let previewURL = LockedShotSidecar.previewURL(for: fileURL)

        let shot = try await Task.detached(priority: .userInitiated) { () -> LockedShot in
            try FileManager.default.createDirectory(at: spillover, withIntermediateDirectories: true)
            var metaShot = Shot(id: id, captured: photo.captured, kind: photo.kind, original: fileURL.lastPathComponent)
            metaShot.readMetadata(from: photo.original)
            let pixelSize = CGSize(width: metaShot.pixelWidth ?? 4032, height: metaShot.pixelHeight ?? 3024)

            // Sidecars first, media file last (atomic): if the main app imports right away,
            // it always finds the sidecar and preview alongside the DNG.
            let sidecar = LockedShotSidecar(
                kindRaw: photo.kind.rawValue,
                captureLook: photo.captureLookID,
                hasCaptureLook: true,
                captured: photo.captured
            )
            if let metaData = try? JSONEncoder().encode(sidecar) {
                try? metaData.write(to: metaURL, options: .atomic)
            }

            let previewData = photo.capturePreview ?? Self.embeddedPreview(from: photo.original, maxSide: 1440)
            if let previewData {
                try? previewData.write(to: previewURL, options: .atomic)
            }

            try photo.original.write(to: fileURL, options: .atomic)

            // Tiny thumbnail for the camera button & filmstrip (graded with the capture look).
            let thumbData = previewData.flatMap { Self.downsampledJPEG($0, maxSide: 240) }
            let thumb: UIImage?
            if let thumbData, let renderer {
                thumb = renderer.renderPreview(thumbData, recipe: photo.recipe)
            } else if let previewData {
                thumb = Self.thumbnail(from: previewData, maxSide: 240)
            } else {
                thumb = Self.thumbnail(from: photo.original, maxSide: 240)
            }

            return LockedShot(
                id: id,
                fileURL: fileURL,
                metaURL: metaURL,
                previewURL: previewURL,
                captured: photo.captured,
                kind: photo.kind,
                lookID: photo.captureLookID,
                recipe: photo.recipe,
                thumbnail: thumb,
                pixelSize: pixelSize,
                exposureLine: metaShot.exposureLine
            )
        }.value

        shots.append(shot)
        return id
    }

    func delete(_ shot: LockedShot) {
        try? FileManager.default.removeItem(at: shot.fileURL)
        try? FileManager.default.removeItem(at: shot.metaURL)
        try? FileManager.default.removeItem(at: shot.previewURL)
        shots.removeAll { $0.id == shot.id }
    }

    /// Loads the 1440 px preview on demand (with the capture look applied) for the viewer.
    /// Never cached across pages so memory stays flat regardless of session shot count.
    func loadDisplayImage(for shot: LockedShot, renderer: PreviewRenderer) async -> UIImage? {
        let previewURL = shot.previewURL
        let fileURL = shot.fileURL
        let recipe = shot.recipe
        return await Task.detached(priority: .userInitiated) {
            if let data = try? Data(contentsOf: previewURL) {
                return renderer.renderPreview(data, recipe: recipe)
            }
            if let data = try? Data(contentsOf: fileURL),
               let fallback = Self.embeddedPreview(from: data, maxSide: 1440) {
                return renderer.renderPreview(fallback, recipe: recipe)
            }
            return nil
        }.value
    }

    private nonisolated static func embeddedPreview(from data: Data, maxSide: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
              ] as CFDictionary) else { return nil }
        return Shot.jpegData(of: cg, orientation: .up)
    }

    private nonisolated static func downsampledJPEG(_ data: Data, maxSide: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
              ] as CFDictionary) else { return nil }
        return Shot.jpegData(of: cg, orientation: .up, quality: 0.8)
    }

    private nonisolated static func thumbnail(from data: Data, maxSide: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
