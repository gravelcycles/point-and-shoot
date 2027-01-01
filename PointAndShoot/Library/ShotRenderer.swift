import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Renders a shot's original with its grade: the viewer's preview, the grid thumbnail, the
/// editor's source, and exports. Everything goes through `EditPipeline`, the same graph the
/// editor draws, so what you export is what you saw.
enum ShotRenderer {
    static let previewSide: CGFloat = 2048
    static let thumbSide: CGFloat = 360
    static let detailSide: CGFloat = 4096

    /// Dedicated non-caching GPU context for one-shot renders (saving previews, 4096 px viewer
    /// zoom renders, and full-res exports). Keeps `cacheIntermediates: false` so 12–48 MP RAW
    /// renders never bloat `EditPipeline.context`'s intermediate cache or stall the editor canvas.
    static let renderContext = CIContext(
        mtlCommandQueue: EditPipeline.device.makeCommandQueue() ?? EditPipeline.queue,
        options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
            .cacheIntermediates: false,
            .name: "shotRenderer",
        ])

    /// The original, opened for rendering at most `maxSide` pixels on the long side
    /// (nil = full resolution).
    struct Source {
        var image: CIImage
        /// Developed from the RAW (scene light), rather than a processed image.
        var fromRAW: Bool
        var raw: CIRAWFilter?
        var defaults = RAWDefaults()
        /// The RAW developed with Apple Tone off, while its Amount blends (`EditPipeline.develop`).
        var appleToneOff: CIImage?
        /// The RAW developed without the film look, while Style Strength blends (`EditPipeline.develop`).
        var filmNeutral: CIImage?
    }

    /// Visible Files-app root (`Documents/` on device, or an active external library folder).
    /// Resolves `shot.storedPath` (`Permanent/…`, `Temporary/…`, `Recently Deleted/…`).
    nonisolated(unsafe) static var documentsRoot: URL = {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }()

    private static let rootMapLock = NSLock()
    nonisolated(unsafe) private static var documentsRootByCacheRoot: [String: URL] = [:]

    /// Maps a `ShotStore` cache root to its active `documentsRoot` so `ShotRenderer` always
    /// resolves RAWs from the right folder (including external folders and isolated test stores).
    static func registerDocumentsRoot(_ filesRoot: URL, forCacheRoot cacheRoot: URL) {
        rootMapLock.lock()
        documentsRootByCacheRoot[cacheRoot.standardizedFileURL.path] = filesRoot
        rootMapLock.unlock()
    }

    private static func resolvedDocumentsRoot(forCacheDir dir: URL, override: URL?) -> URL {
        if let override { return override }
        let cacheRootPath = dir.deletingLastPathComponent().standardizedFileURL.path
        rootMapLock.lock()
        let mapped = documentsRootByCacheRoot[cacheRootPath]
        rootMapLock.unlock()
        if let mapped { return mapped }
        let testFilesRoot = dir.deletingLastPathComponent().appendingPathComponent("Files", isDirectory: true)
        if FileManager.default.fileExists(atPath: testFilesRoot.path) { return testFilesRoot }
        return documentsRoot
    }

    /// Resolves the on-disk URL of `shot`'s original RAW/HEIF file:
    /// 1. Visible library folder (`<documentsRoot>/{Permanent,Temporary,Recently Deleted}/<name>`)
    /// 2. Legacy path inside the shot's cache/sidecar folder (`dir/<shot.original>`)
    static func originalURL(for shot: Shot, in dir: URL, documentsRoot overrideRoot: URL? = nil) -> URL {
        let fm = FileManager.default
        if let rel = shot.storedPath, !rel.isEmpty {
            let filesRoot = resolvedDocumentsRoot(forCacheDir: dir, override: overrideRoot)

            let direct = filesRoot.appendingPathComponent(rel)
            if fm.fileExists(atPath: direct.path) { return direct }

            // If the user manually moved the file between Permanent/Temporary/Recently Deleted
            // in the iOS Files app (or an async move is still in flight), find it by filename.
            let filename = (rel as NSString).lastPathComponent
            for bucket in Shot.StorageBucket.allCases {
                let candidate = filesRoot.appendingPathComponent(bucket.rawValue, isDirectory: true)
                    .appendingPathComponent(filename)
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
            return direct
        }
        return dir.appendingPathComponent(shot.original)
    }

    static func originalData(_ shot: Shot, in dir: URL) -> Data? {
        try? Data(contentsOf: originalURL(for: shot, in: dir), options: .mappedIfSafe)
    }

    /// A RAW filter for the shot's DNG, or nil when it has none or it can't be decoded
    /// (the simulator decodes no RAW: an empty extent).
    static func rawFilter(_ shot: Shot, in dir: URL) -> CIRAWFilter? {
        let ext = (shot.original as NSString).pathExtension
        let hint = UTType(filenameExtension: ext)?.identifier ?? "com.adobe.raw-image"
        guard shot.isRAW, let data = originalData(shot, in: dir),
              let raw = CIRAWFilter(imageData: data, identifierHint: hint) else { return nil }
        let native = raw.nativeSize
        guard native.width > 1, native.height > 1 else { return nil }
        return raw
    }

    static func source(_ shot: Shot, in dir: URL, recipe: EditRecipe, maxSide: CGFloat?) -> Source? {
        // A RAW shot always develops from its RAW when it decodes: the only processed image
        // it has is the camera's 1440 px preview.
        if let raw = rawFilter(shot, in: dir) {
            let defaults = EditPipeline.readDefaults(raw, shadowBiasStops: shot.shadowBiasStops ?? 0)
            let native = raw.nativeSize
            if let maxSide { raw.scaleFactor = Float(min(1, maxSide / max(native.width, native.height))) }
            let developed = EditPipeline.develop(raw, recipe: recipe, defaults: defaults)
            if let image = developed.image, image.extent.width > 1 {
                return Source(image: image, fromRAW: true, raw: raw, defaults: defaults,
                              appleToneOff: developed.appleToneOff, filmNeutral: developed.filmNeutral)
            }
        }
        // A processed original, or the camera's quick preview where the RAW can't be decoded.
        if !shot.isRAW,
           let image = CIImage(contentsOf: originalURL(for: shot, in: dir), options: [.applyOrientationProperty: true]) {
            return Source(image: scaled(image, maxSide: maxSide), fromRAW: false)
        }
        if let image = CIImage(contentsOf: dir.appendingPathComponent("capture.jpg"),
                               options: [.applyOrientationProperty: true]) {
            return Source(image: scaled(image, maxSide: maxSide), fromRAW: false)
        }
        return nil
    }

    static func scaled(_ image: CIImage, maxSide: CGFloat?) -> CIImage {
        let long = max(image.extent.width, image.extent.height)
        guard let maxSide, long > maxSide else { return image }
        let scaled = image.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: maxSide / long, kCIInputAspectRatioKey: 1.0,
        ])
        return scaled.transformed(by: CGAffineTransform(translationX: -scaled.extent.minX, y: -scaled.extent.minY))
    }

    /// The graded image.
    static func render(_ shot: Shot, in dir: URL, recipe: EditRecipe, maxSide: CGFloat?,
                       maskOptions: MaskEngineOptions = .load()) -> CIImage? {
        guard let source = source(shot, in: dir, recipe: recipe, maxSide: maxSide) else { return nil }
        // Apple Tone's gain map, measured from the RAW (cached per shot; built here the first
        // time, off the main thread like every render).
        let appleTone = source.fromRAW && recipe.usesAppleToneMap ? AppleToneMap.gain(for: shot, in: dir) : nil
        // People and Foreground: the people Vision finds (cached per shot, built here the first time).
        let people = recipe.usesPeopleMasks ? PeopleMask.masks(for: shot, in: dir) : nil
        // Local adjustment masks: Apple ProRAW mattes + Vision subject/people + edge guide.
        let maskAssets = recipe.usesMaskAssets ? MaskEngine.assets(for: shot, in: dir, options: maskOptions) : nil
        return EditPipeline.apply(recipe, to: source.image, developedFromRAW: source.fromRAW, appleTone: appleTone,
                                  people: people, appleToneOff: source.appleToneOff,
                                  filmNeutral: source.filmNeutral,
                                  maskAssets: maskAssets, maskCacheID: shot.id.uuidString)
    }

    /// Renders a sharp high-resolution `UIImage` (up to `detailSide`, 4096 px) for pinch-to-zoom
    /// inspection in both the main viewer and album tries. Settles RAW defaults when needed.
    static func renderZoomDetail(_ shot: Shot, in dir: URL, recipe: EditRecipe,
                                 maxSide: CGFloat = detailSide) -> UIImage? {
        let settled = (recipe.rawInitialized || !shot.isRAW) ? recipe : prepare(recipe, shot: shot, in: dir)
        guard let image = render(shot, in: dir, recipe: settled, maxSide: maxSide),
              let cg = renderContext.createCGImage(image, from: image.extent, format: .RGBA8,
                                                   colorSpace: EditPipeline.displayColorSpace)
        else { return nil }
        return UIImage(cgImage: cg)
    }

    /// Settles the RAW develop a fresh shot starts from, as the editor would: the camera's
    /// own noise reduction (floored for film looks, which add grain and have no
    /// sharpening), and a film look's fixed RAW develop exposure for this RAW type
    /// (`EditRecipe.filmRAWExposure(bayer:)`) where the grade doesn't carry one. The photo
    /// comes from its RAW alone: nothing is borrowed from the viewfinder.
    /// Reads EXIF/TIFF/GPS metadata headers without decoding pixels or allocating a `CIImage`.
    static func imageProperties(of data: Data) -> [String: Any]? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
    }

    static func prepare(_ recipe: EditRecipe, shot: Shot, in dir: URL) -> EditRecipe {
        var r = recipe
        r.freezeFilmTuning()
        r = r.withFilmDevelopExposure(for: shot)
        guard shot.isRAW, let raw = rawFilter(shot, in: dir) else {
            r.useRAW = shot.isRAW
            return r
        }
        if !r.rawInitialized {
            // Brightness reports: how this RAW was exposed and is developed (first develop only).
            Diag.log(.bake, "RAW develop \(shot.id.uuidString.prefix(8)) (\(shot.kind.rawValue)): "
                     + EditPipeline.developReport(raw, recipe: r,
                                                  properties: originalData(shot, in: dir).flatMap(imageProperties(of:)),
                                                  shadowBiasStops: shot.shadowBiasStops ?? 0))
            let defaults = EditPipeline.readDefaults(raw, shadowBiasStops: shot.shadowBiasStops ?? 0)
            let nr = Double(defaults.noiseReduction * 100)
            r.rawNoiseReduction = r.film != nil ? max(nr, EditRecipe.filmMinimumNoiseReduction) : nr
            r.rawLocalTone = Double(defaults.localTone * 100)
            r.rawBoost = Double(defaults.boost * 100)
            r.rawInitialized = true
        }
        return r
    }

    // MARK: Files

    static func writeJPEG(_ image: CIImage, to url: URL, quality: Double) throws {
        let q = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        try renderContext.writeJPEGRepresentation(of: image, to: url, colorSpace: EditPipeline.displayColorSpace,
                                                  options: [q: quality])
    }

    typealias ExportFormat = ShotExportFormat

    /// The finished photo: graded, sized (`maxSide` nil = the photo's own resolution) and
    /// encoded, carrying the original's metadata (capture settings, GPS).
    static func exportData(_ shot: Shot, in dir: URL, recipe: EditRecipe, format: ExportFormat,
                           maxSide: CGFloat?, quality: Double) -> Data? {
        // Scale the RAW demosaic up front (accounting for crop and straighten zoom-in) instead of
        // demosaicing full 48 MP only to shrink to `maxSide` afterwards; `scaled` still clamps
        // exact output dimensions.
        let decodeMaxSide: CGFloat? = maxSide.map { side in
            let cropMin = max(0.05, min(recipe.crop.width, recipe.crop.height))
            var straightenScale: CGFloat = 1
            if recipe.straighten != 0 {
                let w = CGFloat(shot.pixelWidth ?? 4032)
                let h = CGFloat(shot.pixelHeight ?? 3024)
                let aspect = max(w, h) / max(1, min(w, h))
                let rad = CGFloat(abs(recipe.straighten)) * .pi / 180
                straightenScale = max(1, cos(rad) + aspect * sin(rad))
            }
            return ceil(side * straightenScale / cropMin)
        }
        guard var image = render(shot, in: dir, recipe: recipe, maxSide: decodeMaxSide) else { return nil }
        image = scaled(image, maxSide: maxSide)
        if let data = originalData(shot, in: dir), let props = imageProperties(of: data) {
            image = image.settingProperties(RecipeBaker.uprightProperties(props))
        }
        let q = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let ctx = renderContext
        switch format {
        case .heif:
            return ctx.heifRepresentation(of: image, format: .RGBA8, colorSpace: EditPipeline.displayColorSpace,
                                          options: [q: quality])
        case .jpeg:
            return ctx.jpegRepresentation(of: image, colorSpace: EditPipeline.displayColorSpace, options: [q: quality])
        }
    }

    /// The preview JPEG embedded in a RAW file (upright), for RAWs that arrive without the
    /// camera's quick preview.
    static func embeddedPreview(of data: Data, maxSide: Int = 1440) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  // From the image itself: a DNG's own thumbnail can be ~160 px.
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
              ] as CFDictionary) else { return nil }
        return jpegData(of: cg, orientation: .up)
    }

    /// JPEG of the camera's quick preview, upright via its orientation tag.
    static func jpegData(of cg: CGImage, orientation: CGImagePropertyOrientation, quality: Double = 0.85) -> Data? {
        Shot.jpegData(of: cg, orientation: orientation, quality: quality)
    }
}
