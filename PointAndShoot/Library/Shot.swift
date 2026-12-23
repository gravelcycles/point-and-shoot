import CoreGraphics
import Foundation
import ImageIO

/// One photo in the app's own library: the original file the camera produced (a DNG, or a
/// processed photo only where the lens has no RAW), its grade (`recipe.json`, an
/// `EditRecipe`), and renders of that grade (`preview.jpg`, `thumb.jpg`).
///
/// Nothing reaches the iOS photo library until the photo is exported (Chromagraph's model).
/// Visible originals live in `Documents/{Permanent,Temporary,Recently Deleted}/PS_YYYYMMDD_HHMMSS.dng`,
/// while each shot's private sidecars live in `Application Support/Shots/<id>/`:
///   shot.json      this struct
///   recipe.json    the grade
///   capture.jpg    the camera's quick preview: shown instantly, and the stand-in for the
///                  RAW where it can't be decoded (the simulator)
///   preview.jpg    the graded render the viewer shows (long side `ShotRenderer.previewSide`)
///   thumb.jpg      the graded render the grid and filmstrip show
struct Shot: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        /// Single-frame sensor data.
        case bayerRAW
        /// Apple ProRAW (multi-frame, linear DNG).
        case proRAW
        /// A HEIF/JPEG, where the lens offered no RAW (some front cameras).
        case processed
        /// A RAW brought in from the photo library.
        case imported
    }

    var id: UUID
    var captured: Date
    var kind: Kind
    /// Storage folder inside `Documents/` (`On My iPhone → Point & Shoot`) matching Chromagraph's
    /// visible Files-app organization.
    enum StorageBucket: String, CaseIterable {
        case permanent = "Permanent"
        case temporary = "Temporary"
        case recentlyDeleted = "Recently Deleted"
    }

    /// File name of the original (e.g. `PS_20261218_204512.DNG` in `Documents/<bucket>/`,
    /// or legacy `original.dng` inside the shot's sidecar folder).
    var original: String
    /// Relative path inside the visible Files-app `Documents/` root (e.g. `"Temporary/PS_20261218_204512.DNG"`).
    /// nil for legacy shots whose original still sits inside `Application Support/Shots/<id>/`.
    var storedPath: String?
    /// Tagged to keep: stored in `Permanent/` and never moved to `Recently Deleted/` automatically.
    var keep = false
    /// Hearted: in the Favorites album (`Album.favoritesID`). Hearting also keeps it.
    var favorite = false
    var trashedAt: Date?
    var exportedAt: Date?
    /// When it entered this library (an import of an older RAW is new here).
    var added: Date?
    /// When it was last put back from the Trash.
    var restoredAt: Date?
    /// Bumped whenever the grade changes, so image caches refresh.
    var revision = 0

    // Shown in the viewer's info line.
    var pixelWidth: Int?
    var pixelHeight: Int?
    var lens: String?
    var focalLength35: Int?
    var exposureTime: Double?
    var fNumber: Double?
    var iso: Int?
    var kelvin: Int?
    var latitude: Double?
    var longitude: Double?
    /// What the RAW recorded (`RawExposureCheck`, measured at capture): the share of the
    /// frame clipped at the sensor, and the picture's middle in stops below clipping.
    var rawClipped: Double?
    var rawStopsUnder: Double?
    /// Bayer frames merged into this RAW (Stacked RAW, `BayerStack`); nil = one frame.
    var stackFrames: Int?
    /// The stacked shot this ProRAW was taken next to, to compare (Stacked RAW's "Also shoot
    /// ProRAW to compare"); nil for every other shot. The stack may since be deleted.
    var compareOf: UUID?
    /// Stops a Protect-highlights stack was shot under (`HighlightProtect`); its DNG's
    /// baseline exposure carries them back. nil = shot at the metered exposure.
    var stackUnderexposure: Double?
    /// Stops the RAW's samples sit below a normal exposure of the scene, that the develop
    /// takes out of Core Image's shadow bias (`EditPipeline.readDefaults`): a protected
    /// stack's frames were shot k stops under and its baseline brings them back, but
    /// CIRAWFilter's black offset (`shadowBias`) is in sensor units, so without this it
    /// crushes k stops more of the shadows (blue first: darker, more saturated, warmer).
    /// Set on stacks saved from 2026-12-10; nil = the camera's own shadow bias, so older
    /// stacks keep the look they were made with.
    var shadowBiasStops: Double?
    /// All lenses at once: the shots from one press share a group, each with its lens's
    /// zoom relative to the main lens (0.5, 1, 2…).
    var groupID: UUID?
    var groupZoom: Double?

    init(id: UUID = UUID(), captured: Date = Date(), kind: Kind, original: String) {
        self.id = id
        self.captured = captured
        self.kind = kind
        self.original = original
    }

    var isRAW: Bool { kind != .processed }
    /// Which visible Files-app folder this shot belongs in based on its current Keep / Trash state.
    var targetBucket: StorageBucket {
        if trashedAt != nil { return .recentlyDeleted }
        return keep ? .permanent : .temporary
    }

    /// Clean human-readable filename for the Files app (e.g. `PS_20261218_204512.dng`).
    static func visibleFilename(captured: Date, fileExtension: String, suffix: String = "") -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return "PS_\(f.string(from: captured))\(suffix).\(ext.isEmpty ? "dng" : ext)"
    }
    /// The viewer's format badge: "PRORAW (COMPARE)" for a stack's comparison ProRAW,
    /// "RAW ×8" for a stack, else "PRORAW", "RAW" or "HEIF".
    /// A protected stack adds its stops: "RAW ×16 · −2 EV".
    var badge: String {
        if kind == .proRAW { return compareOf == nil ? "PRORAW" : "PRORAW (COMPARE)" }
        let base = stackFrames.map { "RAW ×\($0)" } ?? (isRAW ? "RAW" : "HEIF")
        if let k = stackUnderexposure, k > 0 { return base + " · " + HighlightProtect.badge(k) }
        return base
    }
    /// The scene's light from the photo's own saved exposure: EV at ISO 100,
    /// log2(N²/t) − log2(ISO/100). nil without exposure metadata.
    var ev100: Double? {
        guard let t = exposureTime, let n = fNumber, let iso, t > 0, n > 0, iso > 0 else { return nil }
        return log2(n * n / t) - log2(Double(iso) / 100)
    }
    /// The scene's light as metered: `ev100` less a protected stack's underexposure (its
    /// EXIF holds the shorter shutter or lower ISO, which reads k stops brighter). What the
    /// film develop exposure (`filmRAWExposure`) is set from.
    var sceneEV100: Double? {
        ev100.map { $0 - (stackUnderexposure ?? 0) }
    }

    /// When its 30 days started: taken, added to the library (imports of older RAWs) or put
    /// back from the Trash, whichever is latest.
    var retentionStart: Date {
        max(captured, added ?? captured, restoredAt ?? .distantPast)
    }

    /// "1/121 s · f/1.6 · ISO 40 · 6080 K", whatever is known.
    var exposureLine: String {
        var parts: [String] = []
        if let t = exposureTime, t > 0 {
            parts.append(t >= 1 ? String(format: "%.1f s", t) : "1/\(Int((1 / t).rounded())) s")
        }
        if let f = fNumber { parts.append(String(format: "f/%.1f", f)) }
        if let iso { parts.append("ISO \(iso)") }
        if let kelvin { parts.append("\(kelvin) K") }
        return parts.joined(separator: " · ")
    }

    // Tolerant decoding: a shot.json written by any version of the app loads.
    private enum CodingKeys: String, CodingKey {
        case id, captured, kind, original, storedPath, keep, trashedAt, exportedAt, revision, added, restoredAt
        case pixelWidth, pixelHeight, lens, focalLength35, exposureTime, fNumber, iso, kelvin, latitude, longitude
        case rawClipped, rawStopsUnder, stackFrames, groupID, groupZoom, compareOf, stackUnderexposure
        case shadowBiasStops, favorite
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        captured = try c.decodeIfPresent(Date.self, forKey: .captured) ?? Date()
        kind = (try? c.decodeIfPresent(Kind.self, forKey: .kind)) ?? .bayerRAW
        original = try c.decodeIfPresent(String.self, forKey: .original) ?? "original.dng"
        storedPath = try c.decodeIfPresent(String.self, forKey: .storedPath)
        keep = try c.decodeIfPresent(Bool.self, forKey: .keep) ?? false
        favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        trashedAt = try c.decodeIfPresent(Date.self, forKey: .trashedAt)
        exportedAt = try c.decodeIfPresent(Date.self, forKey: .exportedAt)
        added = try c.decodeIfPresent(Date.self, forKey: .added)
        restoredAt = try c.decodeIfPresent(Date.self, forKey: .restoredAt)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        pixelWidth = try c.decodeIfPresent(Int.self, forKey: .pixelWidth)
        pixelHeight = try c.decodeIfPresent(Int.self, forKey: .pixelHeight)
        lens = try c.decodeIfPresent(String.self, forKey: .lens)
        focalLength35 = try c.decodeIfPresent(Int.self, forKey: .focalLength35)
        exposureTime = try c.decodeIfPresent(Double.self, forKey: .exposureTime)
        fNumber = try c.decodeIfPresent(Double.self, forKey: .fNumber)
        iso = try c.decodeIfPresent(Int.self, forKey: .iso)
        kelvin = try c.decodeIfPresent(Int.self, forKey: .kelvin)
        latitude = try c.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try c.decodeIfPresent(Double.self, forKey: .longitude)
        rawClipped = try c.decodeIfPresent(Double.self, forKey: .rawClipped)
        rawStopsUnder = try c.decodeIfPresent(Double.self, forKey: .rawStopsUnder)
        stackFrames = try c.decodeIfPresent(Int.self, forKey: .stackFrames)
        compareOf = try? c.decodeIfPresent(UUID.self, forKey: .compareOf)
        stackUnderexposure = try? c.decodeIfPresent(Double.self, forKey: .stackUnderexposure)
        shadowBiasStops = try? c.decodeIfPresent(Double.self, forKey: .shadowBiasStops)
        groupID = try c.decodeIfPresent(UUID.self, forKey: .groupID)
        groupZoom = try c.decodeIfPresent(Double.self, forKey: .groupZoom)
    }

    /// The viewer's exposure note from the RAW check, when it found something.
    var exposureNote: (clipped: String?, dark: Bool) {
        let clipped = rawClipped.flatMap { $0 >= RawExposureCheck.clippedFlag ? $0 : nil }
            .map { $0 >= 0.095 ? "\(Int(($0 * 100).rounded()))% clipped" : String(format: "%.1f%% clipped", $0 * 100) }
        return (clipped, (rawStopsUnder ?? 0) >= RawExposureCheck.darkFlag)
    }

    /// Fills the info fields from the original file's metadata.
    mutating func readMetadata(from data: Data) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else { return }
        if let w = props[kCGImagePropertyPixelWidth as String] as? Int,
           let h = props[kCGImagePropertyPixelHeight as String] as? Int {
            // Report upright dimensions.
            let o = props[kCGImagePropertyOrientation as String] as? Int ?? 1
            (pixelWidth, pixelHeight) = (5...8).contains(o) ? (h, w) : (w, h)
        }
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        exposureTime = exif[kCGImagePropertyExifExposureTime as String] as? Double
        fNumber = exif[kCGImagePropertyExifFNumber as String] as? Double
        iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first
        focalLength35 = exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Int
        lens = exif[kCGImagePropertyExifLensModel as String] as? String
        if let gps = props[kCGImagePropertyGPSDictionary as String] as? [String: Any],
           var lat = gps[kCGImagePropertyGPSLatitude as String] as? Double,
           var lon = gps[kCGImagePropertyGPSLongitude as String] as? Double {
            if (gps[kCGImagePropertyGPSLatitudeRef as String] as? String) == "S" { lat = -lat }
            if (gps[kCGImagePropertyGPSLongitudeRef as String] as? String) == "W" { lon = -lon }
            latitude = lat
            longitude = lon
        }
    }
}

/// Retention rules (pure, unit-tested): what the 30-day sweep trashes and purges.
enum ShotRetention {
    static let keepDays = 30
    static let trashDays = 30

    /// Shots to move to the trash now: older than 30 days and not tagged Keep. Store New
    /// Photos Forever works through Keep (`ShotStore.keepsNewPhotos` tags each new photo), so
    /// photos taken before it was turned on keep their countdown (the owner: turning it on
    /// made existing photos stop showing "this will be auto deleted in N days").
    static func dueForTrash(_ shots: [Shot], now: Date) -> [UUID] {
        let cutoff = now.addingTimeInterval(-Double(keepDays) * 86_400)
        return shots.filter { $0.trashedAt == nil && !$0.keep && $0.retentionStart < cutoff }.map(\.id)
    }

    /// Trashed shots to delete for good: in the trash for 30 days.
    static func dueForPurge(_ shots: [Shot], now: Date) -> [UUID] {
        let cutoff = now.addingTimeInterval(-Double(trashDays) * 86_400)
        return shots.filter { ($0.trashedAt ?? .distantFuture) < cutoff }.map(\.id)
    }

    /// Days left before an unkept shot goes to the trash (nil when it never will).
    static func daysLeft(_ shot: Shot, now: Date) -> Int? {
        guard !shot.keep, shot.trashedAt == nil else { return nil }
        let due = shot.retentionStart.addingTimeInterval(Double(keepDays) * 86_400)
        return max(0, Int(ceil(due.timeIntervalSince(now) / 86_400)))
    }
}

extension EditRecipe {
    /// `withFilmDevelopExposure` for this shot: its RAW type and its scene light.
    /// A protected stack's film grade also keeps the develop's highlight headroom
    /// (`rawHeadroom`), so the SDR develop doesn't clip what the stack protected.
    func withFilmDevelopExposure(for shot: Shot) -> EditRecipe {
        var r = withFilmDevelopExposure(hasRAW: shot.isRAW, bayer: shot.kind == .bayerRAW, ev100: shot.sceneEV100)
        if shot.isRAW, r.useRAW, r.film != nil, (shot.stackUnderexposure ?? 0) > 0, r.rawHeadroom != true {
            r.rawHeadroom = true
        }
        return r
    }
}

enum ShotExportFormat: String, Codable, CaseIterable, Identifiable {
    case heif, jpeg
    var id: String { rawValue }
    var label: String { self == .heif ? "HEIF" : "JPEG" }
    var fileExtension: String { self == .heif ? "heic" : "jpg" }
}

extension Shot {
    /// JPEG of the camera's quick preview, upright via its orientation tag.
    static func jpegData(of cg: CGImage, orientation: CGImagePropertyOrientation, quality: Double = 0.85) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyOrientation: orientation.rawValue,
        ] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}
