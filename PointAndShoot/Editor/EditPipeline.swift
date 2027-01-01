import CoreImage
import ImageIO
import Metal

struct RAWDefaults {
    var temperature: Float = 5500
    var tint: Float = 0
    var noiseReduction: Float = 0.5
    var colorNoiseReduction: Float = 0.5
    var localTone: Float = 0.5
    var boost: Float = 1
    var sharpness: Float = 0
    var detail: Float = 0
    /// Core Image's black offset for this RAW (`CIRAWFilter.shadowBias`, sensor units: ~16
    /// for the iPhone's Bayer DNGs, 0 for ProRAW), already divided by 2^`Shot.shadowBiasStops`
    /// for a protected stack. `configure` always applies it.
    var shadowBias: Float = 0
    /// 2^−`Shot.shadowBiasStops`: Black Point's offset is scaled the same way, so it looks the
    /// same on a protected stack as on a normal exposure.
    var shadowBiasScale: Float = 1
}

/// The whole edit as a Core Image graph. Building the graph is cheap; Core Image fuses it
/// into a handful of GPU passes when it's drawn, so sliders stay at display refresh rate.
enum EditPipeline {
    static let device: MTLDevice = MTLCreateSystemDefaultDevice()!
    static let queue: MTLCommandQueue = device.makeCommandQueue()!
    /// Disables Core Image's internal intermediate cache so rapid slider scrubbing (Grain,
    /// Blur, Curves, Masks) while zoomed in at 12–48 MP never accumulates multi-gigabyte
    /// `.RGBAh` intermediates (caused 3.19 GB Jetsam OOM kills). Instead, `EditSession`
    /// explicitly bakes the `CIRAWFilter` output once per `RAWDevelopKey` into a single
    /// bounded `.rgba16Float` GPU texture (`bakeLinearTexture`), keeping sliders at 60 fps
    /// with flat, predictable memory.
    static let context = CIContext(mtlCommandQueue: queue, options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .cacheIntermediates: false,
        .name: "editor",
    ])
    static let displayColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private static let linearColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    /// Bakes a `CIImage` (typically a `CIRAWFilter` develop) once into a single GPU-private
    /// `.rgba16Float` `MTLTexture` in extended linear sRGB (~34 MB at 2400×1800, ~96 MB at
    /// 4096×3072). Preserves HDR headroom and Display P3 wide gamut without relying on
    /// unbounded `CIContext` intermediate caching.
    static func bakeLinearTexture(_ image: CIImage) -> CIImage? {
        let bounds = image.extent.integral
        let w = Int(bounds.width), h = Int(bounds.height)
        guard w >= 1, h >= 1, w <= 8192, h <= 8192, !bounds.isInfinite else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let texture = device.makeTexture(descriptor: desc),
              let cmdBuf = queue.makeCommandBuffer() else { return nil }
        context.render(image, to: texture, commandBuffer: cmdBuf,
                       bounds: bounds, colorSpace: linearColorSpace)
        cmdBuf.commit()
        guard var baked = CIImage(mtlTexture: texture, options: [.colorSpace: linearColorSpace]) else {
            return nil
        }
        if bounds.origin != .zero {
            baked = baked.transformed(by: CGAffineTransform(translationX: bounds.minX, y: bounds.minY))
        }
        return baked
    }

    // MARK: RAW

    /// The develop's starting point, read from a fresh filter. `shadowBiasStops`: how many
    /// stops the RAW's samples sit under a normal exposure (`Shot.shadowBiasStops`, a
    /// protected stack). CIRAWFilter subtracts its shadow bias in sensor units, before the
    /// DNG's baseline exposure brings the photo back up, so on samples k stops low it would
    /// crush k stops more of the shadows; dividing it by 2^k gives the black a normal
    /// exposure of the scene would have had (measured: within ~1–3% of the plain frame).
    static func readDefaults(_ raw: CIRAWFilter, shadowBiasStops: Double = 0) -> RAWDefaults {
        RAWDefaults(
            temperature: raw.neutralTemperature,
            tint: raw.neutralTint,
            noiseReduction: raw.isLuminanceNoiseReductionSupported ? raw.luminanceNoiseReductionAmount : 0,
            colorNoiseReduction: raw.isColorNoiseReductionSupported ? raw.colorNoiseReductionAmount : 0,
            localTone: raw.isLocalToneMapSupported ? raw.localToneMapAmount : 0,
            boost: raw.boostAmount,
            sharpness: raw.isSharpnessSupported ? raw.sharpnessAmount : 0,
            detail: raw.isDetailSupported ? raw.detailAmount : 0,
            shadowBias: shadowBias(camera: raw.shadowBias, stops: shadowBiasStops),
            shadowBiasScale: shadowBias(camera: 1, stops: shadowBiasStops))
    }

    /// Core Image's shadow bias for samples `stops` under a normal exposure: the camera's
    /// divided by 2^stops (never multiplied: a negative or non-finite value is ignored).
    /// The develop's shadow bias: the camera's (scaled for a protected stack) plus the
    /// recipe's Black Point, scaled the same way.
    static func shadowBias(defaults d: RAWDefaults, recipe r: EditRecipe) -> Float {
        d.shadowBias + Float(min(max(r.rawBlackPointValue, 0), 100)) * d.shadowBiasScale
    }

    static func shadowBias(camera: Float, stops: Double) -> Float {
        guard stops.isFinite, stops > 0 else { return camera }
        return camera / Float(pow(2, stops))
    }

    /// How far the RAW develop itself exposes; the slider goes to ±6 stops, and Apple
    /// doesn't document CIRAWFilter's limit, so anything past this is applied right after
    /// the develop (`rawExposureSplit`).
    static let rawExposureLimit = 4.0

    /// A RAW edit's exposure (slider, plus a film look's develop exposure): the part the
    /// develop takes, and what's left to apply to its output.
    /// Under the classic Apple Tone the develop is Apple's own, at its own brightness: no film develop
    /// exposure (the viewfinder's correction is added in `configure`).
    /// Highlight Recovery and Sky Exposure keep `recoveryHeadroom` stops out of the develop
    /// (the plain scene-light develop is SDR: nothing above its white reaches the film), so a
    /// sky up to ~5.5 stops over grey arrives intact, with its colour and clouds, for the
    /// recovery shoulder or the sky's own exposure.
    static func rawExposureSplit(_ r: EditRecipe) -> (develop: Double, after: Double) {
        let filmDevelop = r.film != nil && !r.printsAppleRender ? r.rawFilmExposure ?? 0 : 0
        let total = r.exposure / 50 + filmDevelop
        let headroom = r.recoversHighlights && !r.printsAppleRender ? recoveryHeadroom : 0
        let develop = min(max(total - headroom, -rawExposureLimit), rawExposureLimit)
        return (develop, total - develop)
    }
    static let recoveryHeadroom = 3.0

    /// Captures every parameter read by `configure(_:recipe:defaults:)` and `develop(_:recipe:defaults:)`.
    /// When unchanged across look switches (e.g. browsing Snapseed LUTs) or post-RAW slider drags,
    /// `EditSession` reuses the cached `CIRAWFilter` output without re-running Apple Local Tone Mapping.
    struct RAWDevelopKey: Equatable {
        enum Mode: Equatable {
            case appleRender(localTone: Double, boost: Double, blendsAppleTone: Bool, offDevelopExposure: Double)
            case film
            case plain(localTone: Double, boost: Double)
        }
        let detail: Bool
        let developExposure: Double
        let shadowBias: Float
        let warmth: Double
        let tint: Double
        let rawNoiseReduction: Double
        let mode: Mode
        /// Non-nil while a film look's Style Strength is below 100%: tracks the neutral
        /// (`Original`) develop parameters so dragging Strength from 99 → 0 reuses both
        /// cached RAW develops without re-running `CIRAWFilter`.
        let neutralExposure: Double?
        let neutralLocalTone: Double?
        let neutralBoost: Double?

        init(recipe r: EditRecipe, defaults d: RAWDefaults, detail: Bool) {
            self.detail = detail
            self.developExposure = EditPipeline.rawExposureSplit(r).develop
            self.shadowBias = EditPipeline.shadowBias(defaults: d, recipe: r)
            self.warmth = r.warmth
            self.tint = r.tint
            self.rawNoiseReduction = r.rawNoiseReduction
            if r.printsAppleRender {
                let offDev = r.blendsAppleTone ? EditPipeline.rawExposureSplit(r.withoutAppleTone).develop : 0
                self.mode = .appleRender(localTone: r.rawLocalTone, boost: r.rawBoost,
                                         blendsAppleTone: r.blendsAppleTone, offDevelopExposure: offDev)
            } else if r.film != nil {
                self.mode = .film
            } else {
                let ltm = r.lutSnapseedRawBase ? 0 : r.rawLocalTone
                self.mode = .plain(localTone: ltm, boost: r.rawBoost)
            }
            if r.blendsFilmStrength {
                let anchor = r.neutralFilmAnchor
                self.neutralExposure = EditPipeline.rawExposureSplit(anchor).develop
                self.neutralLocalTone = anchor.rawLocalTone
                self.neutralBoost = anchor.rawBoost
            } else {
                self.neutralExposure = nil
                self.neutralLocalTone = nil
                self.neutralBoost = nil
            }
        }
    }

    static func configure(_ raw: CIRAWFilter, recipe r: EditRecipe, defaults d: RAWDefaults) {
        // Under a film look, plus the film's develop exposure (`rawFilmExposure`); under the classic Apple
        // Tone, the viewfinder's correction for the scene instead.
        let appleBias = r.printsAppleRender ? appleToneExposure(properties: raw.properties) : 0
        raw.exposure = Float(min(max(rawExposureSplit(r).develop + appleBias, -rawExposureLimit), rawExposureLimit))
        raw.shadowBias = shadowBias(defaults: d, recipe: r)
        raw.neutralTemperature = max(2000, min(50000, d.temperature + Float(r.warmth) * 40))
        raw.neutralTint = max(-150, min(150, d.tint + Float(r.tint) * 1.2))
        if raw.isLuminanceNoiseReductionSupported { raw.luminanceNoiseReductionAmount = Float(r.rawNoiseReduction / 100) }
        if r.printsAppleRender {
            // Classic Apple Tone: Apple's own rendering (the recipe's local tone mapping and tone
            // curve), which the film then un-renders like the viewfinder's video. Still no
            // sharpening, SDR, and film-strength noise reduction.
            if raw.isLocalToneMapSupported { raw.localToneMapAmount = Float(r.rawLocalTone / 100) }
            raw.boostAmount = Float(r.rawBoost / 100)
            raw.extendedDynamicRangeAmount = 0
            if raw.isColorNoiseReductionSupported { raw.colorNoiseReductionAmount = max(d.colorNoiseReduction, 0.5) }
            filmTexture(raw, defaults: d)
        } else if r.film != nil {
            // The film look needs plain scene light: no tone curve, no local tone mapping
            // and no sharpening (the film model supplies the tone and texture).
            if raw.isLocalToneMapSupported { raw.localToneMapAmount = 0 }
            raw.boostAmount = 0
            // SDR, as in the fit that set the film develop exposure (scripts/raw-develop.swift):
            // whatever iOS defaults to, highlights above white must not reach the film curve.
            raw.extendedDynamicRangeAmount = 0
            // Color speckle never looks like film: at least moderate chroma noise reduction.
            if raw.isColorNoiseReductionSupported { raw.colorNoiseReductionAmount = max(d.colorNoiseReduction, 0.5) }
            filmTexture(raw, defaults: d)
        } else {
            if raw.isLocalToneMapSupported {
                raw.localToneMapAmount = r.lutSnapseedRawBase ? 0 : Float(r.rawLocalTone / 100)
            }
            raw.boostAmount = Float(r.rawBoost / 100)
            if raw.isSharpnessSupported { raw.sharpnessAmount = d.sharpness }
            if raw.isColorNoiseReductionSupported { raw.colorNoiseReductionAmount = d.colorNoiseReduction }
            if raw.isDetailSupported { raw.detailAmount = d.detail }
        }
    }

    /// A film look's RAW texture: the RAW's own sharpness and detail, as Original and
    /// Chromagraph develop it. Film looks used to set both to 0 ("the film supplies the
    /// texture"), which smoothed the pixel-level texture of flat mid-tones. Measured on the
    /// owner's ProRAW of a train in both apps (2026-12-13), with Chromagraph's grain on and
    /// off: same grain (ours 0.016, its 0.016 per pixel in the mid-tones) and the same
    /// detail above a pixel, but Chromagraph's develop alone kept 0.011–0.016 of fine
    /// mid-tone texture that ours didn't, as much again as the grain. The owner: "let's fix
    /// the texture". Luminance noise reduction is unchanged (floored at 50 for new film shots).
    static func filmTexture(_ raw: CIRAWFilter, defaults d: RAWDefaults) {
        if raw.isSharpnessSupported { raw.sharpnessAmount = d.sharpness }
        if raw.isDetailSupported { raw.detailAmount = d.detail }
    }

    /// The scene's light from a photo's EXIF: EV at ISO 100, as `Shot.ev100`.
    static func ev100(properties: [AnyHashable: Any]?) -> Double? {
        let exif = properties?[kCGImagePropertyExifDictionary as String] as? [String: Any]
        guard let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [Double])?.first,
              let t = exif?[kCGImagePropertyExifExposureTime as String] as? Double,
              let n = exif?[kCGImagePropertyExifFNumber as String] as? Double,
              iso > 0, t > 0, n > 0 else { return nil }
        return log2(n * n / t) - log2(iso / 100)
    }

    /// Apple Tone's develop exposure: Apple renders a scene at its own brightness, and the
    /// viewfinder (which shows Apple's rendering) moves it to where the film photo lands
    /// (`ViewfinderMatch.correction`: −0.2 EV, darker on bright days). The same here, so an
    /// Apple Tone photo is as bright as the viewfinder was. From the RAW's own EXIF.
    static func appleToneExposure(properties: [AnyHashable: Any]?) -> Double {
        ViewfinderMatch.correction(ev100: ev100(properties: properties) ?? 10)
    }

    /// One Diagnostics line on how a RAW was exposed and is being developed, for brightness
    /// reports: the capture's exposure from its EXIF (EV100 = the scene light it was exposed
    /// for), the DNG's baseline exposure, and the develop exposure on top. Comparing it with
    /// another app's RAW of the same scene says whether a difference is the capture or the
    /// develop.
    static func developReport(_ raw: CIRAWFilter, recipe r: EditRecipe, properties: [String: Any]?,
                              shadowBiasStops: Double = 0) -> String {
        let exif = properties?[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [Double])?.first
        let t = exif?[kCGImagePropertyExifExposureTime as String] as? Double
        let n = exif?[kCGImagePropertyExifFNumber as String] as? Double
        let bias = exif?[kCGImagePropertyExifExposureBiasValue as String] as? Double
        var parts: [String] = []
        if let iso, let t, let n, iso > 0, t > 0, n > 0 {
            parts.append(String(format: "ISO %.0f, 1/%.0f s, f/%.1f, EV100 %.1f", iso, 1 / t, n,
                                log2(n * n / t) - log2(iso / 100)))
        } else {
            parts.append("no exposure in EXIF")
        }
        if let bias { parts.append(String(format: "bias %+.2f", bias)) }
        parts.append(String(format: "DNG baseline %+.2f", raw.baselineExposure))
        parts.append(shadowBiasStops > 0
            ? String(format: "shadow bias %.2f (camera %.2f ÷ 2^%.2f)", Double(raw.shadowBias) / pow(2, shadowBiasStops),
                     Double(raw.shadowBias), shadowBiasStops)
            : String(format: "shadow bias %.2f", Double(raw.shadowBias)))
        if r.printsAppleRender {
            parts.append(String(format: "classic Apple Tone develop %+.2f EV (viewfinder match %+.2f, slider %+.2f), local tone %.0f, boost %.0f",
                                Double(raw.exposure), appleToneExposure(properties: raw.properties), r.exposure / 50,
                                r.rawLocalTone, r.rawBoost))
        } else {
            let develop = r.exposure / 50 + (r.film != nil ? r.rawFilmExposure ?? 0 : 0)
            parts.append(String(format: "develop %+.2f EV (film %+.2f, slider %+.2f)", develop,
                                r.film != nil ? r.rawFilmExposure ?? 0 : 0, r.exposure / 50))
            if r.film != nil {
                parts.append(String(format: "Apple Tone %.0f (gain map)", r.appleToneStrengthValue))
            } else {
                parts.append(String(format: "Apple Tone %.0f (Apple's local tone map), boost %.0f", r.rawLocalTone, r.rawBoost))
            }
        }
        if let local = r.localTone { parts.append(String(format: "Local Tone %.0f (no longer a control)", local)) }
        if r.recoversHighlights {
            parts.append(String(format: "Highlight Recovery %.0f, Sky Exposure %+.2f (develop headroom %.0f stops)",
                                r.highlightRecoveryValue, r.skyExposureValue / 50, r.printsAppleRender ? 0 : recoveryHeadroom))
        }
        if r.usesPeopleMasks {
            parts.append(String(format: "People %+.2f, Foreground %+.2f stops", r.peopleExposureValue / 50, r.foregroundExposureValue / 50))
        }
        if r.rawBlackPointValue > 0 { parts.append(String(format: "Black Point %.0f", r.rawBlackPointValue)) }
        // What the RAW filter was left with (after `configure`): the texture it keeps.
        parts.append(String(format: "RAW NR %.2f, chroma NR %.2f, sharpness %.2f, detail %.2f, scale %.2f",
                            raw.isLuminanceNoiseReductionSupported ? raw.luminanceNoiseReductionAmount : -1,
                            raw.isColorNoiseReductionSupported ? raw.colorNoiseReductionAmount : -1,
                            raw.isSharpnessSupported ? raw.sharpnessAmount : -1,
                            raw.isDetailSupported ? raw.detailAmount : -1, raw.scaleFactor))
        parts.append("look \(r.look ?? "none")")
        return parts.joined(separator: ", ")
    }

    // MARK: Geometry

    /// Rotation, flip and straighten (with auto-fill so no empty corners).
    static func orient(_ input: CIImage, recipe r: EditRecipe) -> CIImage {
        var image = input
        switch ((r.quarterTurns % 4) + 4) % 4 {
        case 1: image = image.oriented(.right)
        case 2: image = image.oriented(.down)
        case 3: image = image.oriented(.left)
        default: break
        }
        if r.flipped { image = image.oriented(.upMirrored) }
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))

        if r.straighten != 0 {
            let e = image.extent
            let a = CGFloat(abs(r.straighten)) * .pi / 180
            let s = max((e.width * cos(a) + e.height * sin(a)) / e.width,
                        (e.width * sin(a) + e.height * cos(a)) / e.height)
            let c = CGPoint(x: e.midX, y: e.midY)
            // Positive straighten = clockwise on screen = negative in CI's y-up space.
            let t = CGAffineTransform(translationX: -c.x, y: -c.y)
                .concatenating(CGAffineTransform(rotationAngle: -CGFloat(r.straighten) * .pi / 180))
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: c.x, y: c.y))
            image = image.clampedToExtent().transformed(by: t).cropped(to: e)
        }
        return image
    }

    static func crop(_ image: CIImage, to crop: CGRect) -> CIImage {
        let e = image.extent
        let rect = CGRect(x: e.minX + crop.minX * e.width,
                          y: e.minY + (1 - crop.maxY) * e.height,
                          width: crop.width * e.width,
                          height: crop.height * e.height).integral
        return image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
    }

    // MARK: Full graph

    /// `animateGrain`: move film grain every call (the live viewfinder).
    /// `appleTone`: the RAW's Apple Tone gain map (`AppleToneMap.gain`), in `base`'s frame
    /// (the develop before rotation and crop). Used only under a film look on its plain RAW
    /// develop with a strength above 0 (`EditRecipe.usesAppleToneMap`); never in the live
    /// viewfinder, which already shows Apple's local tone mapping.
    /// `people`: the shot's People/Foreground masks (`PeopleMask.masks`), in `base`'s frame like
    /// `appleTone`; turned and cropped with the photo here. Never in the live viewfinder.
    /// The RAW developed for a recipe, and, while Apple Tone's Amount blends (`blendsAppleTone`),
    /// the same RAW developed with Apple Tone off, for `apply`'s `appleToneOff`. One filter
    /// gives both: a CIRAWFilter's output image keeps the settings it was made with
    /// (checked on macOS: the first image renders the same after the filter is reconfigured).
    /// The filter is left configured for the recipe itself.
    static func develop(_ raw: CIRAWFilter, recipe r: EditRecipe, defaults d: RAWDefaults)
        -> (image: CIImage?, appleToneOff: CIImage?, filmNeutral: CIImage?) {
        var off: CIImage?
        if r.blendsAppleTone {
            configure(raw, recipe: r.withoutAppleTone, defaults: d)
            off = raw.outputImage
        }
        var neutral: CIImage?
        if r.blendsFilmStrength {
            configure(raw, recipe: r.neutralFilmAnchor, defaults: d)
            neutral = raw.outputImage
        }
        configure(raw, recipe: r, defaults: d)
        return (raw.outputImage, off, neutral)
    }

    /// The finished photo. `appleToneOff` is the RAW developed with Apple Tone off (`develop`):
    /// with it, a film look's Apple Tone Amount under 100 blends the photo with Apple Tone off
    /// (0) and on (100), so the slider runs between the two (the owner: it "doesn't go b/w
    /// before apple tone and after apple tone"). `filmNeutral` is the RAW developed without
    /// the film look (`neutralFilmAnchor`) so Style Strength 0…100% blends cleanly between the
    /// real Original RAW develop (with Apple Local Tone Mapping & boost) and the full film look.
    static func apply(_ r: EditRecipe, to base: CIImage, developedFromRAW: Bool, applyCrop: Bool = true,
                      animateGrain: Bool = false, appleTone: CIImage? = nil,
                      people: PeopleMask.Images? = nil, appleToneOff: CIImage? = nil,
                      filmNeutral: CIImage? = nil,
                      maskAssets: MaskEngine.Assets? = nil, maskCacheID: String = "",
                      overlayMask: EditMask? = nil, liveMaskStroke: MaskStroke? = nil,
                      liveMaskRegion: MaskRegionTap? = nil,
                      overlayOpacity: Double = 0.48,
                      showFocusMap: Bool = false,
                      mixerIsolate: ColorMixer.IsolateTarget? = nil,
                      skipMixer: Bool = false) -> CIImage {
        if r.blendsFilmStrength, let film = r.film, (!developedFromRAW || filmNeutral != nil) {
            let strength = min(max((film.strength ?? 100) / 100, 0), 1)
            let neutralSource = (developedFromRAW ? filmNeutral : nil) ?? base
            let neutralPhoto = apply(r.neutralFilmAnchor, to: neutralSource, developedFromRAW: developedFromRAW,
                                     applyCrop: applyCrop, animateGrain: animateGrain, people: people,
                                     maskAssets: maskAssets, maskCacheID: maskCacheID,
                                     mixerIsolate: mixerIsolate, skipMixer: skipMixer)
            let bounds = neutralPhoto.extent
            var blended: CIImage
            if strength <= 0.0001 {
                blended = neutralPhoto
            } else {
                let fullPhoto = apply(r.fullFilmForStrengthBlend, to: base, developedFromRAW: developedFromRAW,
                                      applyCrop: applyCrop, animateGrain: animateGrain, appleTone: appleTone,
                                      people: people, appleToneOff: appleToneOff,
                                      maskAssets: maskAssets, maskCacheID: maskCacheID,
                                      mixerIsolate: mixerIsolate, skipMixer: skipMixer)
                let nEnc = neutralPhoto.applyingFilter("CILinearToSRGBToneCurve")
                let fEnc = fullPhoto.applyingFilter("CILinearToSRGBToneCurve")
                blended = nEnc.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: fEnc,
                    kCIInputTimeKey: strength,
                ])
                .cropped(to: bounds)
                .applyingFilter("CISRGBToneCurveToLinear")
            }
            // Keep Grain independent of Style Strength (like Snapseed): turning Style
            // Strength down to 0% keeps the film look's grain active on the neutral photo.
            if (r.grain > 0 || r.grainBlurValue > 0), let stock = FilmStock.resolved(for: r) {
                let unit = max(bounds.width, bounds.height) / 1000
                if r.effectiveGrainStyle == .snapseed {
                    blended = addSnapseedGrain(blended, grain: r.grain, sizeSlider: r.grainSizeValue,
                                               texture: r.grainTextureValue / 100, blur: r.grainBlurValue,
                                               monochrome: r.mono, pixel: r.pixelGrainValue,
                                               unit: unit, animate: animateGrain)
                } else {
                    let targetStd = stock.grainDensity * FilmGrain.outputGain * (r.grain / 50)
                    let eqGrain = targetStd / plainGrainStd * 50
                    blended = addPlainGrain(blended, grain: eqGrain, size: r.grainSizeValue / 100,
                                            texture: r.grainTextureValue / 100, blur: r.grainBlurValue / 100,
                                            pixel: r.pixelGrainValue, unit: unit, animate: animateGrain)
                }
            }
            if let overlayMask, !animateGrain,
               let assets = maskAssets ?? MaskEngine.quickAssets(from: base, cacheID: maskCacheID) {
                var guide = orient(base, recipe: r)
                if applyCrop && r.crop != CGRect(x: 0, y: 0, width: 1, height: 1) {
                    guide = crop(guide, to: r.crop)
                }
                blended = MaskEngine.applyOverlay(blended, mask: overlayMask, assets: assets, cacheID: maskCacheID,
                                                  base: base.extent, recipe: r, applyCrop: applyCrop,
                                                  liveStroke: liveMaskStroke, liveRegion: liveMaskRegion,
                                                  opacity: overlayOpacity,
                                                  guide: guide)
            }
            if showFocusMap && !animateGrain {
                let assets = maskAssets ?? MaskEngine.quickAssets(from: base, cacheID: maskCacheID)
                let map = LensBlur.blurMap(recipe: r, assets: assets, base: base.extent,
                                           framedExtent: bounds, applyCrop: applyCrop).map
                blended = LensBlur.applyFocusOverlay(blended, blurMap: map)
            }
            return clipToBounds(blended, bounds)
        }
        if let appleToneOff, developedFromRAW, r.blendsAppleTone {
            let offPhoto = apply(r.withoutAppleTone, to: appleToneOff, developedFromRAW: true, applyCrop: applyCrop,
                                 animateGrain: animateGrain, people: people,
                                 maskAssets: maskAssets, maskCacheID: maskCacheID,
                                 mixerIsolate: mixerIsolate, skipMixer: skipMixer)
            let mix = r.appleToneMixValue / 100
            var blended: CIImage
            if mix <= 0 {
                blended = offPhoto
            } else {
                let onPhoto = apply(r, to: base, developedFromRAW: true, applyCrop: applyCrop,
                                    animateGrain: animateGrain, people: people,
                                    maskAssets: maskAssets, maskCacheID: maskCacheID,
                                    mixerIsolate: mixerIsolate, skipMixer: skipMixer)
                blended = onPhoto.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputImageKey: offPhoto, kCIInputTargetImageKey: onPhoto, kCIInputTimeKey: mix,
                ]).cropped(to: onPhoto.extent)
            }
            if let overlayMask, !animateGrain,
               let assets = maskAssets ?? MaskEngine.quickAssets(from: base, cacheID: maskCacheID) {
                var guide = orient(base, recipe: r)
                if applyCrop && r.crop != CGRect(x: 0, y: 0, width: 1, height: 1) {
                    guide = crop(guide, to: r.crop)
                }
                blended = MaskEngine.applyOverlay(blended, mask: overlayMask, assets: assets, cacheID: maskCacheID,
                                                  base: base.extent, recipe: r, applyCrop: applyCrop,
                                                  liveStroke: liveMaskStroke, liveRegion: liveMaskRegion,
                                                  opacity: overlayOpacity,
                                                  guide: guide)
            }
            if showFocusMap && !animateGrain {
                let assets = maskAssets ?? MaskEngine.quickAssets(from: base, cacheID: maskCacheID)
                let map = LensBlur.blurMap(recipe: r, assets: assets, base: base.extent,
                                           framedExtent: blended.extent, applyCrop: applyCrop).map
                blended = LensBlur.applyFocusOverlay(blended, blurMap: map)
            }
            return clipToBounds(blended, blended.extent)
        }
        // Apple Tone: Apple's local tone mapping as a gain on the scene light, before the
        // geometry (the map is measured on the unrotated develop, so it follows rotation,
        // flip, straighten and crop exactly), before Local Tone and the film, which prints it
        // as exposure. At 0 nothing is added to the graph.
        var source = base
        if let appleTone, developedFromRAW, r.usesAppleToneMap {
            source = AppleToneMap.apply(appleTone, to: base, strength: r.appleToneStrengthValue / 100)
        }
        var image = orient(source, recipe: r)
        if applyCrop && r.crop != CGRect(x: 0, y: 0, width: 1, height: 1) {
            image = crop(image, to: r.crop)
        }
        let bounds = image.extent
        // The framed source, before any grade: what the subject mask is found in.
        let framed = image
        // Radii are relative to image size so preview and export look the same.
        let unit = max(bounds.width, bounds.height) / 1000

        // RAW: the develop took the exposure, up to `rawExposureLimit`; the rest goes here.
        let exposure = developedFromRAW ? rawExposureSplit(r).after : r.exposure / 50
        if exposure != 0 && r.film == nil {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure])
        }
        if !developedFromRAW && (r.warmth != 0 || r.tint != 0) {
            image = image.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500, y: 0),
                "inputTargetNeutral": CIVector(x: 6500 + r.warmth * 32, y: r.tint),
            ])
        }

        // Local Tone (dodge and burn), on the light before any tone: scene light for a film
        // look's plain develop, display-referred otherwise. Not in the live viewfinder (it
        // already shows Apple's local tone mapping, and two wide blurs a frame would cost).
        let sceneLight = r.film != nil && developedFromRAW && !r.printsAppleRender
        if r.localToneValue > 0 && !animateGrain {
            image = ExtraGrades.localTone(image, amount: r.localToneValue / 100, sceneLinear: sceneLight, unit: unit)
        }

        // People and Foreground: the people (measured by Vision on the upright develop, turned
        // and cropped here with the photo) and everything that isn't sky, given more or less
        // light before the tone: before the film on scene light, so the film prints a lifted
        // face with its own curve and colour, and before Original's tone controls, so
        // Shadows/Highlights and the curve shape it the same way. Never in the live viewfinder.
        let lights = !animateGrain && r.usesPeopleMasks
        let framedPeople = lights ? people.map { PeopleMask.framed($0, base: base.extent, recipe: r, applyCrop: applyCrop) } : nil
        // Local adjustment masks & Focus Blur: resolve once if active or showing an overlay.
        let needsMasks = !animateGrain && (r.hasActiveMasks || overlayMask != nil || r.focusBlurValue > 0 || showFocusMap)
        let effectiveMaskAssets = needsMasks ? (maskAssets ?? MaskEngine.quickAssets(from: base, cacheID: maskCacheID)) : nil
        let focusBlurMap: CIImage? = (!animateGrain && (r.focusBlurValue > 0 || showFocusMap))
            ? LensBlur.blurMap(recipe: r, assets: effectiveMaskAssets, base: base.extent,
                               framedExtent: bounds, applyCrop: applyCrop).map
            : nil
        // A ProRAW's own sky matte (in the people masks) beats our colour-based one for Foreground.
        let ownSky = framedPeople?.sky != nil
        if lights && r.film == nil {
            let sky = r.foregroundExposureValue != 0 && !ownSky ? ExtraGrades.skyMask(image, unit: unit) : nil
            image = PeopleMask.apply(image, recipe: r, people: framedPeople, sky: sky, unit: unit)
        }

        // Tone: either the film model, or local highlight/shadow + a global curve.
        var curveRecipe = r
        if let film = r.film {
            var fs = FilmPipeline.Settings()
            fs.stockID = film.stock ?? FilmStock.printLook.id
            // The tuning this photo was made with (pinned, or from the frozen history).
            fs.tuning = FilmStock.resolved(for: r)
            // Apple Tone: the RAW came out of Apple's rendering, so it's un-rendered like the
            // viewfinder's video.
            fs.source = sceneLight ? .sceneLinear : .displayReferred
            fs.engine = film.renderEngine
            fs.exposure = exposure   // RAW: in the develop, past ±4 stops here
            fs.strength = (film.strength ?? 100) / 100
            fs.halation = film.halation / 50
            let filmUsesSnapseedGrain = r.effectiveGrainStyle == .snapseed
            fs.grain = filmUsesSnapseedGrain ? 0 : r.grain / 50
            fs.grainSize = r.grainSizeValue / 100
            fs.grainTexture = r.grainTextureValue / 100
            fs.grainBlur = filmUsesSnapseedGrain ? 0 : r.grainBlurValue / 100
            fs.grainColor = (film.grainColor ?? 0) / 100
            fs.pixelGrain = r.pixelGrainValue
            fs.halationSize = r.filmHalationSize / 100
            fs.halationColor = (film.halationColor ?? 0) / 100
            fs.controls = r.filmControls
            fs.animateGrain = animateGrain
            // Sky Exposure acts on the light before the film, like a graduated ND filter, so
            // darkening a bright sky brings its clouds back through the film's curve instead
            // of turning flat white into flat grey. The mask is found in the film's own
            // rendering of the photo (small: the mask is soft anyway).
            // Foreground (everything but that sky) uses the same mask, found once on the light
            // before any of these act.
            let needsSky = r.skyExposureValue != 0 || (lights && r.foregroundExposureValue != 0 && !ownSky)
            let skyMask = needsSky ? filmSkyMask(image, settings: fs, unit: unit) : nil
            if let skyMask, r.skyExposureValue != 0 {
                image = ExtraGrades.adjust(image, mask: skyMask, exposure: r.skyExposureValue / 50, saturation: 0)
            }
            if lights {
                image = PeopleMask.apply(image, recipe: r, people: framedPeople, sky: skyMask, unit: unit)
            }
            if let assets = effectiveMaskAssets, r.hasActiveMasks {
                image = MaskEngine.applyPreFilm(image, masks: r.maskList, assets: assets, cacheID: maskCacheID,
                                                base: base.extent, recipe: r, applyCrop: applyCrop,
                                                guide: framed)
            }
            // Optical Focus Blur on film looks runs in linear scene light before film printing
            // so specular highlights bloom naturally and film grain stays crisp over bokeh.
            if let focusBlurMap, r.focusBlurValue > 0 {
                image = LensBlur.apply(image, blurMap: focusBlurMap, amount: r.focusBlurValue / 100, unit: unit)
            }
            image = FilmPipeline.apply(image, settings: fs, unit: unit)
            // Whites, blacks and fade still apply on top, as a curve.
            curveRecipe.contrast = 0
            curveRecipe.highlights = 0
            curveRecipe.shadows = 0
        } else if r.highlights < 0 || r.shadows > 0 {
            // Local highlight recovery / shadow lift.
            image = image.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputHighlightAmount": 1 + min(0, r.highlights) / 100 * 0.85,
                "inputShadowAmount": max(0, r.shadows) / 100 * 0.9,
                "inputRadius": 12 * unit,
            ])
        }

        // Global tone curve, applied in perceptual (gamma) space.
        let points = curvePoints(curveRecipe)
        if points != identityCurve {
            image = image
                .applyingFilter("CILinearToSRGBToneCurve")
                .applyingFilter("CIToneCurve", parameters: [
                    "inputPoint0": CIVector(x: points[0].x, y: points[0].y),
                    "inputPoint1": CIVector(x: points[1].x, y: points[1].y),
                    "inputPoint2": CIVector(x: points[2].x, y: points[2].y),
                    "inputPoint3": CIVector(x: points[3].x, y: points[3].y),
                    "inputPoint4": CIVector(x: points[4].x, y: points[4].y),
                ])
                .applyingFilter("CISRGBToneCurveToLinear")
        }

        // Brilliance (iPhone-style smart tone: shadow lift + highlight pullback + midtone clarity).
        if r.brillianceValue != 0 {
            image = ExtraGrades.brilliance(image, amount: r.brillianceValue / 100, unit: unit)
        }

        // Dehaze, then the masks' own exposure and saturation (sky found in the graded
        // picture, the subject in the framed source).
        if let assets = effectiveMaskAssets, r.hasActiveMasks {
            image = MaskEngine.applyPostTone(image, masks: r.maskList, assets: assets, cacheID: maskCacheID,
                                             base: base.extent, recipe: r, applyCrop: applyCrop,
                                             isFilm: r.film != nil, unit: unit, guide: framed)
        }
        image = ExtraGrades.dehaze(image, amount: r.dehazeValue / 100, unit: unit)
        // Under a film look Sky Exposure already acted before the film; saturation stays here.
        let skyExposureAfter = r.film == nil ? r.skyExposureValue / 50 : 0
        if skyExposureAfter != 0 || r.skySaturationValue != 0 {
            image = ExtraGrades.adjust(image, mask: ExtraGrades.skyMask(image, unit: unit),
                                       exposure: skyExposureAfter, saturation: r.skySaturationValue / 100)
        }
        if r.subjectExposureValue != 0 || r.subjectSaturationValue != 0,
           let mask = ExtraGrades.subjectMask(source: base, framed: framed,
                                              key: "\(r.crop)|\(r.quarterTurns)|\(r.flipped)|\(r.straighten)|\(applyCrop)") {
            image = ExtraGrades.adjust(image, mask: mask,
                                       exposure: r.subjectExposureValue / 50, saturation: r.subjectSaturationValue / 100)
        }

        // Color mixer (8 bands + custom picked points, and optional editor Isolate preview)
        // before mono, so in B&W it works like darkroom color filters.
        if !skipMixer, r.hasActiveMixer || mixerIsolate != nil {
            image = image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": ColorMixer.size,
                "inputCubeData": ColorMixer.cube(for: r.mixer, points: r.colorPoints, isolate: mixerIsolate),
                "inputColorSpace": ColorMixer.colorSpace,
            ])
        }

        if r.vibrance != 0 {
            image = image.applyingFilter("CIVibrance", parameters: ["inputAmount": r.vibrance / 100])
        }
        if r.mono {
            // Panchromatic-ish channel mix, a little red-sensitive like classic B&W stock,
            // toned by the film stock when there is one (Noir cool, Silver warm).
            let tone = r.filmStock.map { $0.monoTone.map { CGFloat($0) } } ?? [1, 1, 1]
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.34 * tone[0], y: 0.56 * tone[0], z: 0.10 * tone[0], w: 0),
                "inputGVector": CIVector(x: 0.34 * tone[1], y: 0.56 * tone[1], z: 0.10 * tone[1], w: 0),
                "inputBVector": CIVector(x: 0.34 * tone[2], y: 0.56 * tone[2], z: 0.10 * tone[2], w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        } else if r.saturation != 0 && r.film == nil {
            image = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + r.saturation / 100])
        }

        // Colour grading and the parametric tone curve, one cube.
        image = ExtraGrades.applyGrade(image, r.gradeParams)

        // Second film/style model: direct display-referred 3D LUT (Snapseed films & looks,
        // user .cube LUTs) applied in sRGB space. By default Snapseed's RAW auto-interpretation
        // is normalized out (Apple RAW colors); enabling `rawBase` applies the measured 20-RAW
        // Apple->Snapseed base first.
        //
        // Like real silver-halide film (and verified across Snapseed 4.2.6 exports on X01/X04/
        // KP1/KP2/B01/B02), Snapseed applies emulsion grain *before* the style LUT so matte/
        // low-contrast curves naturally soften grain and punchy curves give it bite. When spatial
        // post-LUT filters (Focus Blur, Structure, Sharpen, Glow) are active, defer grain until
        // after them so bokeh and bloom stay smooth with crisp grain on top.
        let useSnapseedGrain = r.effectiveGrainStyle == .snapseed
        let applySnapseedGrainPreLUT = r.lut != nil && r.film == nil
            && useSnapseedGrain && !r.pixelGrainValue
            && (r.grain > 0 || r.grainBlurValue > 0)
            && r.focusBlurValue == 0 && r.structure == 0 && r.sharpen == 0 && r.glowValue == 0
        if let lut = r.lut {
            if lut.rawBase == true {
                image = ColorLUTPipeline.apply(image, recipe: ColorLUTRecipe(id: "snap_raw_base", strength: 100))
            }
            if applySnapseedGrainPreLUT {
                let isMonoLUT = r.mono || lut.id.hasPrefix("snap_noir_") || lut.id.hasPrefix("snap_bw_")
                image = addSnapseedGrain(image, grain: r.grain, sizeSlider: r.grainSizeValue,
                                         texture: r.grainTextureValue / 100, blur: r.grainBlurValue,
                                         monochrome: isMonoLUT, pixel: false,
                                         unit: unit, animate: animateGrain)
            }
            image = ColorLUTPipeline.apply(image, recipe: lut)
        }

        // Optical Focus Blur on Original & 3D LUT looks runs in linear light right before
        // Structure / Sharpen / Glow / Vignette / Grain so grain stays crisp over bokeh.
        if r.film == nil, let focusBlurMap, r.focusBlurValue > 0 {
            image = LensBlur.apply(image, blurMap: focusBlurMap, amount: r.focusBlurValue / 100, unit: unit)
        }

        if r.structure != 0 {
            image = image.applyingFilter("CIUnsharpMask", parameters: [
                kCIInputRadiusKey: 22 * unit,
                kCIInputIntensityKey: r.structure / 100 * 0.9,
            ])
        }
        if r.sharpen > 0 {
            image = image.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: r.sharpen / 100 * 0.9,
                kCIInputRadiusKey: max(1, 0.6 * unit),
            ])
        }

        // Optical Glow / Bloom (Snapseed Glamour Glow / Bloom): quarter-res 2-octave soft
        // diffusion blended before vignette and grain so grain stays crisp over the halo.
        if r.glowValue > 0 {
            image = addOpticalGlow(image, amount: r.glowValue / 100,
                                   warmth: r.glowWarmthValue / 100,
                                   saturation: r.glowSaturationValue / 100,
                                   unit: unit)
        }

        if r.vignette != 0 {
            image = image.applyingFilter("CIVignetteEffect", parameters: [
                kCIInputCenterKey: CIVector(x: bounds.midX, y: bounds.midY),
                kCIInputRadiusKey: 0.62 * hypot(bounds.width, bounds.height) / 2,
                kCIInputIntensityKey: r.vignette / 100 * 0.9,
                "inputFalloff": 0.7,
            ])
        }

        let needsPostGrain = (r.grain > 0 || r.grainBlurValue > 0)
            && !applySnapseedGrainPreLUT
            && (r.film == nil || useSnapseedGrain)
        if needsPostGrain {
            if useSnapseedGrain {
                let isMonoLUT = r.mono || (r.lut?.id.hasPrefix("snap_noir_") == true) || (r.lut?.id.hasPrefix("snap_bw_") == true)
                image = addSnapseedGrain(image, grain: r.grain, sizeSlider: r.grainSizeValue,
                                         texture: r.grainTextureValue / 100, blur: r.grainBlurValue,
                                         monochrome: isMonoLUT, pixel: r.pixelGrainValue,
                                         unit: unit, animate: animateGrain)
            } else {
                image = addPlainGrain(image, grain: r.grain, size: r.grainSizeValue / 100,
                                      texture: r.grainTextureValue / 100, blur: r.grainBlurValue / 100,
                                      pixel: r.pixelGrainValue, unit: unit, animate: animateGrain)
            }
        }

        if let overlayMask, let assets = effectiveMaskAssets, !animateGrain {
            image = MaskEngine.applyOverlay(image, mask: overlayMask, assets: assets, cacheID: maskCacheID,
                                            base: base.extent, recipe: r, applyCrop: applyCrop,
                                            liveStroke: liveMaskStroke, liveRegion: liveMaskRegion,
                                            opacity: overlayOpacity, guide: framed)
        }

        if showFocusMap, let focusBlurMap, !animateGrain {
            image = LensBlur.applyFocusOverlay(image, blurMap: focusBlurMap)
        }

        return clipToBounds(image, bounds)
    }

    /// Clips `image` strictly to `bounds` with transparent `(0, 0, 0, 0)` pixels outside.
    ///
    /// Core Image's `cropped(to:)` only sets metadata/ROI: when an earlier step used
    /// `settingAlphaOne(in:)` or an infinite generator (grain, glow, mask overlay) followed
    /// by a `CIColorCube` or `CIToneCurve` with a lifted/tinted black point, Core Image can
    /// fuse the color kernel across a larger canvas and bleed that shadow color into the
    /// black letterbox area around the photo. `CISourceInCompositing` with an opaque rect
    /// forces an explicit alpha-0 mask outside `bounds` while leaving extended-range and
    /// Display P3 pixels inside `bounds` bit-for-bit untouched.
    static func clipToBounds(_ image: CIImage, _ bounds: CGRect) -> CIImage {
        let mask = CIImage(color: .white).cropped(to: bounds)
        return image
            .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: mask])
            .cropped(to: bounds)
    }

    /// The sky in the film's own rendering of `image` (a quarter-size render without grain
    /// or halation), scaled back up: where Sky Exposure applies before the film.
    static func filmSkyMask(_ image: CIImage, settings: FilmPipeline.Settings, unit: CGFloat) -> CIImage {
        let bounds = image.extent
        let k: CGFloat = 0.25
        var fs = settings
        fs.grain = 0
        fs.halation = 0
        fs.animateGrain = false
        let small = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        let rendered = FilmPipeline.apply(small, settings: fs, unit: unit * k)
        return ExtraGrades.skyMask(rendered, unit: unit * k)
            .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k))
            .clampedToExtent()
            .cropped(to: bounds)
    }

    static let identityCurve: [CGPoint] = [
        CGPoint(x: 0, y: 0), CGPoint(x: 0.25, y: 0.25), CGPoint(x: 0.5, y: 0.5),
        CGPoint(x: 0.75, y: 0.75), CGPoint(x: 1, y: 1),
    ]

    static func curvePoints(_ r: EditRecipe) -> [CGPoint] {
        let c = r.contrast / 100, h = r.highlights / 100, s = r.shadows / 100
        let w = r.whites / 100, b = r.blacks / 100, f = r.fade / 100
        func clamp(_ v: Double) -> Double { min(1, max(0, v)) }

        let p0 = CGPoint(x: max(0, -b * 0.12), y: clamp(max(0, b) * 0.12 + f * 0.2))
        let p1 = CGPoint(x: 0.25, y: clamp(0.25 - c * 0.07 + (s < 0 ? s * 0.08 : s * 0.03) + f * 0.06))
        let p2 = CGPoint(x: 0.5, y: 0.5)
        let p3 = CGPoint(x: 0.75, y: clamp(0.75 + c * 0.07 + (h > 0 ? h * 0.08 : h * 0.03)))
        let p4: CGPoint = w >= 0
            ? CGPoint(x: 1 - w * 0.12, y: clamp(1 - f * 0.05))
            : CGPoint(x: 1, y: clamp(1 + w * 0.15 - f * 0.05))
        return [p0, p1, p2, p3, p4]
    }

    /// Encoded std of the plain grain on mid-grey at slider 50 and Size 1: Phromagraph's at
    /// the same slider (its grainDensity 0.017 × `FilmGrain.outputGain`), so grain reads the
    /// same with or without a look.
    static let plainGrainStd = 0.018

    /// Grain for a photo without a film look: fine, monochrome, zero-mean noise, the size
    /// and strength the film looks use (`FilmGrain`: about a pixel across at 2880 px, the
    /// same at every render size), added to the encoded picture and faded toward black and
    /// white the way a print fades film grain (weight min(1, 5·Y(1 − Y)) on encoded
    /// luminance: full through the mid-tones, half by Y 0.1 or 0.9, none at black or white).
    ///
    /// Every intermediate image is opaque. This used to pass CIRandomGenerator straight to
    /// CIColorMatrix, which un-premultiplies by the generator's random alpha: the noise was
    /// divided by a random number, so it came out as sparse bright speckle that also lifted
    /// the whole picture (the owner: "it def shouldn't look like this").
    static func addPlainGrain(_ image: CIImage, grain: Double, size: Double,
                              texture: Double = 0, blur: Double = 0, pixel: Bool = false,
                              unit: CGFloat, animate: Bool = false) -> CIImage {
        let bounds = image.extent
        var baseImage = image
        if blur > 0 && !pixel {
            let bSigma = FilmGrain.opticalBlurSigma(blur: blur, size: size, unit: Double(unit))
            if bSigma > 0.05 {
                baseImage = baseImage.clampedToExtent().applyingGaussianBlur(sigma: bSigma).cropped(to: bounds)
            }
        }
        guard grain > 0, var noise = CIFilter(name: "CIRandomGenerator")?.outputImage else { return baseImage }
        if animate {
            noise = noise.transformed(by: CGAffineTransform(translationX: CGFloat(Int.random(in: 0..<1024)),
                                                            y: CGFloat(Int.random(in: 0..<1024))))
        }
        let cell = FilmGrain.cellPixels(size: size, unit: Double(unit))
        let coarseSigma = (!pixel && texture > 0) ? FilmGrain.clumpSigma(cell: cell, texture: texture) : 0
        let pad: CGFloat = pixel ? 0 : CGFloat(FilmGrain.radius + 4) + CGFloat(ceil(coarseSigma * 3))
        let padded = bounds.insetBy(dx: -pad, dy: -pad)
        // Alpha forced to 1 first, then the red channel in all three (monochrome), zero mean.
        noise = noise.cropped(to: padded).settingAlphaOne(in: padded)
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: -0.5, y: -0.5, z: -0.5, w: 1),
            ])
            .cropped(to: padded)
        let stdFactor: Double
        if pixel {
            stdFactor = 1
        } else {
            let w = FilmGrain.kernel(cell: cell)
            let taps = CIVector(values: w.map { CGFloat($0) }, count: w.count)
            noise = noise
                .applyingFilter("CIConvolution9Horizontal", parameters: ["inputWeights": taps, "inputBias": 0])
                .applyingFilter("CIConvolution9Vertical", parameters: ["inputWeights": taps, "inputBias": 0])
                .settingAlphaOne(in: padded)
            if coarseSigma > 0 {
                let clump = FilmGrain.clumpWeights(fineKernel: w, coarseSigma: coarseSigma, texture: texture)
                let fW = CGFloat(clump.fine), cW = CGFloat(clump.coarse)
                let finePart = noise
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: fW, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 0, y: fW, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: fW, w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                        "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    ])
                    .cropped(to: bounds)
                let coarsePart = noise
                    .applyingGaussianBlur(sigma: coarseSigma)
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: cW, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 0, y: cW, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: cW, w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                        "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    ])
                    .cropped(to: bounds)
                noise = finePart
                    .applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: coarsePart])
                    .settingAlphaOne(in: bounds)
                stdFactor = clump.stdFactor
            } else {
                stdFactor = FilmGrain.stdFactor(w)
            }
        }
        // Uniform noise has std 1/√12; the filter shrinks it by stdFactor.
        let target = plainGrainStd * grain / 50 * (pixel ? 1 : FilmGrain.strength(size: size))
        let k = CGFloat(target / ((1 / 12.0.squareRoot()) * stdFactor))
        let scaled = noise
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
            .cropped(to: bounds)

        let encoded = baseImage.applyingFilter("CILinearToSRGBToneCurve").settingAlphaOne(in: bounds)
        let weight = encoded
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputGVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputBVector": CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
            .applyingFilter("CIColorPolynomial", parameters: [
                "inputRedCoefficients": CIVector(x: 0, y: 5, z: -5, w: 0),
                "inputGreenCoefficients": CIVector(x: 0, y: 5, z: -5, w: 0),
                "inputBlueCoefficients": CIVector(x: 0, y: 5, z: -5, w: 0),
                "inputAlphaCoefficients": CIVector(x: 1, y: 0, z: 0, w: 0),
            ])
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
            ])
            .cropped(to: bounds)
        // Both opaque: multiply is the plain product, and the sum's alpha of 2 goes back to 1.
        let weighted = scaled.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: weight])
        return weighted
            .applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: encoded])
            .settingAlphaOne(in: bounds)
            .applyingFilter("CISRGBToneCurveToLinear")
            .cropped(to: bounds)
    }

    /// Optical Glow / Bloom (Snapseed Glamour Glow / Pro-Mist diffusion): quarter-res
    /// 2-octave Gaussian halo tinted by `warmth` and `saturation`, blended via a velvet
    /// soft-light + highlight-screen mix so highlights bloom without washing out shadows.
    static func addOpticalGlow(_ image: CIImage, amount: Double, warmth: Double,
                               saturation: Double, unit: CGFloat) -> CIImage {
        let a = min(max(amount, 0), 1)
        guard a > 0 else { return image }
        let bounds = image.extent
        let down: CGFloat = 4
        let small = image.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: 1 / down, y: 1 / down))
        let b1 = small.applyingGaussianBlur(sigma: max(1.0, 5.5 * Double(unit / down)))
        let b2 = small.applyingGaussianBlur(sigma: max(2.5, 16.0 * Double(unit / down)))
        let w1: CGFloat = 0.55, w2: CGFloat = 0.45
        let haloSmall = b1
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: w1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: w1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: w1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
            .applyingFilter("CIAdditionCompositing", parameters: [
                kCIInputBackgroundImageKey: b2.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: w2, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: w2, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: w2, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ]),
            ])
        var halo = haloSmall
            .transformed(by: CGAffineTransform(scaleX: down, y: down))
            .cropped(to: bounds)
            .settingAlphaOne(in: bounds)

        if abs(warmth) > 0.001 {
            let w = CGFloat(min(max(warmth, -1), 1))
            halo = halo.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1 + 0.22 * w, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1 + 0.04 * w, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1 - 0.22 * w, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            ])
        }
        if abs(saturation) > 0.001 {
            halo = halo.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: max(0, 1 + saturation * 0.65),
            ])
        }

        let baseEnc = image.applyingFilter("CILinearToSRGBToneCurve")
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
            ])
            .cropped(to: bounds).settingAlphaOne(in: bounds)
        let haloEnc = halo.applyingFilter("CILinearToSRGBToneCurve")
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
            ])
            .cropped(to: bounds).settingAlphaOne(in: bounds)
        let soft = haloEnc.applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: baseEnc])
        let screen = haloEnc.applyingFilter("CIScreenBlendMode", parameters: [kCIInputBackgroundImageKey: baseEnc])
        let dreamy = soft.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: screen,
            kCIInputTimeKey: 0.30,
        ])
        let blended = baseEnc.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: dreamy,
            kCIInputTimeKey: a * 0.85,
        ])
        return blended
            .cropped(to: bounds)
            .applyingFilter("CISRGBToneCurveToLinear")
            .cropped(to: bounds)
    }

    /// Snapseed-calibrated 4-axis film grain (`SnapseedGrain` + `SnapseedGrainProcessor`)
    /// for Model-2 `ColorLUT` looks: pre-grain optical MTF blur (`Grain Blur`) followed by
    /// Snapseed's exact separable-Gaussian + 3×3 Binomial Laplacian band-pass emulsion grain
    /// on a fixed reference grid (`gridStep = max(1, unit / 2.88)`), hardware bilinearly
    /// upsampled, strictly monochrome, with Snapseed's symmetric per-channel highlight/shadow
    /// envelope and `Grain Texture` low-frequency restoration.
    static func addSnapseedGrain(_ image: CIImage, grain: Double, sizeSlider: Double,
                                 texture: Double = 0, blur: Double = 0,
                                 monochrome: Bool = false, pixel: Bool = false, unit: CGFloat,
                                 animate: Bool = false) -> CIImage {
        if pixel {
            guard grain > 0 else { return image }
            // Keep perceived strength consistent with Snapseed's default Size 25 scale when
            // forcing 1-pixel uncorrelated grain.
            let target = SnapseedGrain.targetStd(grain: grain, sizeNorm: 0.25, texture: 0)
            let eqGrain = target / plainGrainStd * 50
            return addPlainGrain(image, grain: eqGrain, size: 1, texture: 0, blur: 0,
                                 pixel: true, unit: unit, animate: animate)
        }
        let bounds = image.extent
        let sNorm = SnapseedGrain.sizeNorm(grainSizeSlider: sizeSlider)
        var baseImage = image
        let bSigma = SnapseedGrain.opticalBlurSigma(grain: grain, sizeNorm: sNorm, blur: blur, unit: Double(unit))
        if bSigma > 0.05 {
            baseImage = baseImage.clampedToExtent().applyingGaussianBlur(sigma: bSigma).cropped(to: bounds)
        }
        guard grain > 0 else { return baseImage }
        let amp = SnapseedGrain.targetStd(grain: grain, sizeNorm: sNorm, texture: texture)
        return SnapseedGrainProcessor.apply(to: baseImage, sizeNorm: sNorm, amplitude: amp,
                                            texture: texture, unit: Double(unit), animate: animate)
    }
}
