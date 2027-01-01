import CoreGraphics
import Foundation

/// Which grain engine renders film grain (`Texture → Grain`):
/// - `.snapseed`: Snapseed 4.2.6 band-pass Laplacian-of-Gaussian emulsion grain (`SnapseedGrainProcessor`).
/// - `.chromagraph`: Chromagraph's organic Gaussian-convolved white noise grain (`FilmGrain`).
enum GrainStyle: String, Codable, Equatable, Hashable, CaseIterable {
    case snapseed
    case chromagraph

    var name: String {
        switch self {
        case .snapseed: "Snapseed"
        case .chromagraph: "Chromagraph"
        }
    }
}

/// A non-destructive edit. Stored in Photos as PHAdjustmentData so it can be re-opened,
/// tweaked, or reverted in Photos at any time.
struct EditRecipe: Codable, Equatable {
    static let formatID = "com.pointandshoot.recipe"
    static let formatVersion = "1"

    // Light
    var exposure: Double = 0
    /// Smart tone, like iPhone Photos (−100…100): + lifts shadows, holds highlights back,
    /// brightens midtones and adds gentle local contrast; − deepens shadows and midtones.
    /// nil = 0, so older edits decode and render unchanged.
    var brilliance: Double?
    var contrast: Double = 0
    var highlights: Double = 0
    var shadows: Double = 0
    var whites: Double = 0
    var blacks: Double = 0

    // Color
    var warmth: Double = 0
    var tint: Double = 0
    var saturation: Double = 0
    var vibrance: Double = 0

    // Detail & effects
    var structure: Double = 0
    var sharpen: Double = 0
    var fade: Double = 0
    var grain: Double = 0
    /// Grain size in percent of the look's own (100 = as designed). nil = 100, so older
    /// edits decode and an untouched slider leaves the edit unchanged.
    var grainSize: Double?
    /// Multi-scale organic grain clumping (0…100, Snapseed Grain Texture). nil = 0, so
    /// older edits decode and render unchanged.
    var grainTexture: Double?
    /// Pre-grain optical film softening (0…100, Snapseed Grain Blur). nil = 0, so older
    /// edits decode and render unchanged.
    var grainBlur: Double?
    /// Explicit grain engine override (`Snapseed` vs `Chromagraph`). nil = automatic default
    /// for the active look (`Snapseed` on 3D LUT looks, `Chromagraph` on Film/Original).
    var grainStyle: GrainStyle?
    /// One-pixel grain at any size across all looks (Chromagraph's "Force Pixel Size Grain").
    /// nil = off (also falls back to legacy `film?.pixelGrain` for older saved film edits).
    var pixelGrain: Bool?
    /// Optical Glow / Bloom (0…100, Snapseed Glamour Glow / Bloom), plus glow warmth
    /// (−100…+100) and saturation (−100…+100). nil = off/0, so older edits decode unchanged.
    var glow: Double?
    var glowWarmth: Double?
    var glowSaturation: Double?
    /// Optical depth-of-field / focus blur (`Texture → Focus`): blur strength (`0…100`, 0 = off),
    /// focal plane depth (`0…100`, 0 = far, 100 = near, nil = auto subject depth),
    /// depth-of-field range (`0…100`, nil = 30), and optional tap-to-focus point in the
    /// upright uncropped `base` frame. Optional so older edits decode and render unchanged.
    var focusBlur: Double?
    var focusDepth: Double?
    var focusRange: Double?
    var focusPoint: MaskPoint?
    /// Where Contrast turns (film looks, engine 5+): 0…100 display brightness, like
    /// Chromagraph's Pivot 0…1. nil = 35, about where 18% grey prints (as before).
    var contrastPivot: Double?
    /// Colour grading: the shadows' tint hue (degrees) and amount (0…100); midtones, highlights.
    /// nil = the default (210), so older edits decode and an untouched slider changes nothing.
    var gradeShadowHue: Double?
    var gradeShadowAmount: Double?
    var gradeMidHue: Double?
    var gradeMidAmount: Double?
    var gradeHighlightHue: Double?
    var gradeHighlightAmount: Double?
    /// Parametric tone curve, −100…100 each (Lightroom's Highlights, Lights, Darks, Shadows).
    /// nil = the default (0), so older edits decode and an untouched slider changes nothing.
    var curveHighlights: Double?
    var curveLights: Double?
    var curveDarks: Double?
    var curveShadows: Double?
    /// Lightroom-style interactive point tone curves (RGB master and R, G, B channels),
    /// each a sorted list of normalized 0…1 `CurvePoint`s. nil = identity, so older edits
    /// decode and untouched curves change nothing.
    var pointCurveRGB: [CurvePoint]?
    var pointCurveR: [CurvePoint]?
    var pointCurveG: [CurvePoint]?
    var pointCurveB: [CurvePoint]?
    /// Dehaze, −100…100.
    /// nil = the default (0), so older edits decode and an untouched slider changes nothing.
    var dehaze: Double?
    /// Masks: exposure (50 per stop, ±2) and saturation (−100…100) of the sky and of the subject.
    /// nil = the default (0), so older edits decode and an untouched slider changes nothing.
    /// The Subject sliders left the editor (2026-11-24); grades that used them still render so.
    var skyExposure: Double?
    var skySaturation: Double?
    var subjectExposure: Double?
    var subjectSaturation: Double?
    /// People and Foreground (Tone → Light): exposure, 50 per stop (±2), of the people in the
    /// photo (the whole person, faces a quarter more) and of everything that isn't sky, with a
    /// little more colour on a lift (`PeopleMask`). nil = 0, so older edits decode and render
    /// unchanged. Like the sky's, a look change clears them.
    var peopleExposure: Double?
    var foregroundExposure: Double?
    /// Highlight Recovery, 0…100 (film looks): the RAW develops with headroom (nothing clips
    /// before the film) and the scene above ~1 stop over grey is compressed before printing,
    /// so skies keep their clouds instead of running into the print's white
    /// (`FilmControls.recovery`). nil = 0, so older edits decode and render unchanged.
    var highlightRecovery: Double?
    /// Black Point, 0…100 (RAW photos, any look): added to Core Image's own black offset in
    /// the RAW develop (`CIRAWFilter.shadowBias`, sensor units), before white balance and the
    /// colour matrix. The deepest tones go to black, blue first, so shadows come out darker,
    /// warmer and more saturated: a protected stack's look before #88 (about 50 on the
    /// owner's ProRAW of the same scene). nil = 0, so older edits decode and render unchanged.
    var rawBlackPoint: Double?
    /// Local Tone, 0…100: dodging and burning (dark areas lifted, bright ones held back,
    /// region by region, fine detail untouched; `ExtraGrades.localTone`). Every look.
    /// nil = 0, so older edits decode and render unchanged. Its slider left the editor
    /// (2026-12, the owner: "let's also remove our own local tone"): grades that used it
    /// still render so, until a look change or a reset clears it.
    var localTone: Double?
    /// The classic Apple Tone switch (film looks, RAW only): develop the RAW with Apple's own
    /// rendering (its local tone mapping and tone curve: `rawLocalTone`, `rawBoost`), undo
    /// Apple's average curve and print that on the film, as the viewfinder does with the live
    /// video. Superseded by `appleToneStrength`; edits that have it on and no strength keep
    /// rendering exactly so (`printsAppleRender`), and moving the Apple Tone slider moves
    /// them to the strength (it clears this).
    var appleTone: Bool?
    /// Apple Tone, 0…100 (film looks on a RAW): how much of Apple's local tone mapping the
    /// plain develop gets, as a gain map measured from the RAW (`AppleToneMap`): faces lifted
    /// out of shade and skies held, as the viewfinder shows them, without Apple's tone curve,
    /// colour or brightness. nil = 0: the plain develop. Kept when the look changes.
    var appleToneStrength: Double?
    /// Apple Tone's Amount under a film look, 0…100: how far the photo goes from the plain
    /// develop (0) to Apple's rendering printed through the film (100, `printsAppleRender`),
    /// a blend of the two finished renders (`EditPipeline.apply`'s `appleToneOff`). The owner:
    /// the slider has to go between before and after Apple Tone. nil = 100, so classic edits
    /// render as they always did.
    var appleToneMix: Double?
    var vignette: Double = 0
    var mono: Bool = false
    var look: String?

    // Geometry (crop is normalized, top-left origin, in the rotated/straightened frame)
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    var straighten: Double = 0
    var quarterTurns: Int = 0
    var flipped = false

    // RAW development
    var useRAW = true
    var rawInitialized = false
    var rawNoiseReduction: Double = 50
    /// Film looks baked at capture never develop with less luminance noise reduction.
    static let filmMinimumNoiseReduction: Double = 50
    var rawLocalTone: Double = 50
    var rawBoost: Double = 100
    /// Stops added to the RAW develop under a film look. Picking a film look leaves it nil;
    /// the photo's first develop (or the editor) settles it to the fixed value for its RAW
    /// type (`filmRAWExposure(bayer:)`), and it's kept from then on, so a photo keeps the
    /// brightness it was made with and picking the look again brings it up to date. Edits
    /// from before 2026-11-14 have none (developed ~2 stops dark); photos baked between #22
    /// and #42 carry a per-shot value matched to the viewfinder. Optional so older edits decode.
    var rawFilmExposure: Double?
    /// The film develop keeps `EditPipeline.recoveryHeadroom` whatever the sliders say: set on
    /// a Protect-highlights stack (`withFilmDevelopExposure(for:)`), whose RAW holds
    /// highlights k stops above where a plain develop's white would clip them. nil = no.
    var rawHeadroom: Bool?
    /// The film looks' RAW develop exposure, from the RAW and its saved camera settings
    /// alone (docs/film-looks.md §5⅞): natural brightness, about where Apple's camera puts
    /// the scene, a touch under ("def not too bright").
    /// - The scene's light, EV100 from the photo's ISO, shutter and aperture, sets it: Apple
    ///   renders dim scenes darker and bright ones brighter. Measured on 12 ProRAWs, the
    ///   develop that lands at Apple's brightness is 1.83 + 0.122·(EV100 − 10)
    ///   (correlation 0.81); EV100 is clamped to the measured 3…15.
    /// - `naturalBias` (−0.2 EV) keeps it just under Apple's, and it never goes past
    ///   Chromagraph's fixed +1.86 (`brightestFilmExposure`): bright scenes come out as
    ///   Chromagraph's, dim ones darker (Apple renders sun brighter still, up to +2.4).
    /// - A Bayer RAW develops ~0.63 EV brighter than a ProRAW of the same scene, so it gets
    ///   that much less (`bayerScale`): the two look the same.
    /// - Without exposure metadata, EV100 10 (a bright interior).
    /// Chromagraph instead develops ProRAW at a fixed +1.86 (bright and lifted in dim
    /// scenes) and Bayer files at +0.54 (dark and flat): matched exactly in #34–#52, and too
    /// bright for the owner.
    /// - Then halfway back (2026-12-13, the owner: "let's get 50% closer to chromagraph on
    ///   exposure"): the develop is `chromagraphPull` of the way from the natural one to
    ///   Chromagraph's +1.86. A dim train (EV100 7.4) went from +1.31 to +1.59; a bright
    ///   interior (EV 10) from +1.63 to +1.75; sun stays at +1.86.
    static func filmRAWExposure(bayer: Bool, ev100: Double?) -> Double {
        let natural = naturalFilmExposure(ev100: ev100)
        return natural + chromagraphPull * (brightestFilmExposure - natural) - (bayer ? bayerScale : 0)
    }
    /// The ProRAW develop the natural rule gives (about Apple's, a touch under, capped at
    /// Chromagraph's): the whole rule until 2026-12-13.
    static func naturalFilmExposure(ev100: Double?) -> Double {
        let ev = min(max(ev100 ?? 10, 3), 15)
        return min(appleMatchedExposure(ev100: ev) + naturalBias, brightestFilmExposure)
    }
    /// How far the develop goes from the natural one toward Chromagraph's +1.86 (0 = natural,
    /// 1 = Chromagraph).
    static let chromagraphPull = 0.5
    /// The automatic value this photo got under the natural rule alone (before
    /// `chromagraphPull`), rounded as it was pinned: a photo still on it moves to today's.
    static func naturalPinnedExposure(bayer: Bool, ev100: Double?) -> Double {
        ((naturalFilmExposure(ev100: ev100) - (bayer ? bayerScale : 0)) * 100).rounded() / 100
    }
    static let brightestFilmExposure = 1.86
    /// The ProRAW develop exposure that lands at Apple's brightness for a scene this bright.
    static func appleMatchedExposure(ev100: Double) -> Double { 1.83 + 0.122 * (ev100 - 10) }
    static let naturalBias = -0.2
    static let bayerScale = 0.63
    /// The automatic values earlier builds pinned: #42's fixed +1.86 (any RAW) and #52's
    /// Bayer +0.54. A photo still on one of them was never set by hand.
    static let earlierFixedExposures: [Double] = [1.86, 0.54]

    /// This edit with its film develop exposure settled for the photo (its RAW type and
    /// scene light, `filmRAWExposure(bayer:ev100:)`). Picking or pasting a film look leaves
    /// it nil, so the photo decides; this fills it in (store, renderer and editor, which know
    /// the shot), rounded to 0.01 EV. Also:
    /// - photos from before film looks had one (shot before 2026-11-14) developed ~1.9 EV
    ///   dark; the editor opens them this way, as an unsaved change;
    /// - a photo still on an earlier automatic value (`earlierFixedExposures`, or the natural
    ///   rule's value for its scene before `chromagraphPull`) moves to today's. Any other
    ///   value (a viewfinder match from #22–#41, a later pin) stays.
    /// One line for Diagnostics: how this edit develops (look, the RAW develop's exposure
    /// split into the film's and the slider's, noise reduction, film engine). A film look on
    /// a RAW with no film exposure renders ~2 stops dark, so it's flagged.
    var developSummary: String {
        var parts = ["look \(look ?? "none")"]
        if film != nil {
            if let ev = rawFilmExposure {
                parts.append(String(format: "develop %+.2f EV (film %+.2f, slider %+.2f)", ev + exposure / 50, ev, exposure / 50))
            } else {
                parts.append(String(format: "develop %+.2f EV (film exposure MISSING, slider %+.2f)", exposure / 50, exposure / 50))
            }
            parts.append("engine \(film?.renderEngine ?? 1)")
        } else {
            parts.append(String(format: "exposure %+.2f EV", exposure / 50))
        }
        if film != nil {
            if printsAppleRender { parts.append("Apple Tone classic") }
            else if appleToneStrengthValue > 0 { parts.append(String(format: "Apple Tone %.0f", appleToneStrengthValue)) }
            if printsAppleRender && appleToneMixValue < 100 { parts.append(String(format: "Apple Tone amount %.0f", appleToneMixValue)) }
        }
        parts.append(useRAW ? String(format: "RAW NR %.0f", rawNoiseReduction) : "processed")
        return parts.joined(separator: ", ")
    }

    func withFilmDevelopExposure(hasRAW: Bool, bayer: Bool, ev100: Double?) -> EditRecipe {
        guard hasRAW, useRAW, film != nil else { return self }
        let auto = (EditRecipe.filmRAWExposure(bayer: bayer, ev100: ev100) * 100).rounded() / 100
        // Earlier builds' automatic values: #42's and #52's fixed ones, and the natural rule's
        // for this photo (before the pull toward Chromagraph). Nothing else sets these
        // exact values, so a photo on one was never set by hand.
        let earlier = EditRecipe.earlierFixedExposures + [EditRecipe.naturalPinnedExposure(bayer: bayer, ev100: ev100)]
        let isEarlierDefault = rawFilmExposure.map { v in earlier.contains { abs($0 - v) < 1e-9 } } ?? false
        guard rawFilmExposure == nil || (isEarlierDefault && rawFilmExposure != auto) else { return self }
        var r = self
        r.rawFilmExposure = auto
        return r
    }

    // Color mixer: 8 bands × (hue, saturation, luminance), -100…100. Stored only when
    // used (nil = untouched), which also keeps older saved edits decoding fine.
    var mixer: [Double]?
    /// Custom color mixer points picked via the photo eyedropper or color wheel (each with
    /// its own Hue / Saturation / Luminance shifts and Range). nil when empty so older edits decode fine.
    var colorPoints: [ColorMixerPoint]?

    /// Local adjustment masks (Sky, Subject, People, Background, Radial, Linear, Brush).
    /// nil when empty so untouched recipes never write a `masks` key and older edits decode fine.
    var masks: [EditMask]?

    // Film emulation (the Print look). nil = not a film look — older edits decode fine.
    // When set, exposure, contrast, highlights, shadows, saturation and grain act inside
    // the film model instead of as ordinary adjustments (see EditPipeline).
    var film: FilmRecipe?

    /// Second film/style model: direct display-referred 3D color LUT (Snapseed films & looks,
    /// user `.cube` LUTs). nil = not a LUT look — older edits decode fine.
    var lut: ColorLUTRecipe?

    /// Unified Style Strength (0…100%) across BOTH film models (`FilmRecipe` and
    /// `ColorLUTRecipe`), matching Snapseed's Style Strength control while keeping Grain
    /// independent. nil/100 on `FilmRecipe` renders bit-identically to older edits.
    var lookStrengthValue: Double {
        get { lut?.strength ?? film?.strength ?? 100 }
        set {
            let v = min(max(newValue, 0), 100)
            if lut != nil {
                lut?.strength = v
            } else if film != nil {
                film?.strength = v >= 100 ? nil : v
            }
        }
    }

    /// True while a film look's Style Strength slider is below 100%, so `EditPipeline`
    /// blends between the real no-film photo (`neutralFilmAnchor`) at 0% and the full film
    /// look at 100%.
    var blendsFilmStrength: Bool {
        guard let film else { return false }
        return (film.strength ?? 100) < 99.99
    }

    /// The `Strength = 0%` anchor grade for a film look: removes `film` (so RAWs develop
    /// with Apple's real tone curve and local tone mapping, using the user's own exposure,
    /// white balance, and edits), clears untouched look-owned B&W/vignette/structure, and
    /// strips grain (applied after the blend so Grain stays independent of Style Strength).
    var neutralFilmAnchor: EditRecipe {
        var n = self
        n.film = nil
        n.grain = 0
        n.grainBlur = nil
        if let lookRecipe = look.flatMap({ Look.named($0)?.recipe }) {
            if lookRecipe.mono { n.mono = false }
            if lookRecipe.vignette != 0 && n.vignette == lookRecipe.vignette { n.vignette = 0 }
            if lookRecipe.structure != 0 && n.structure == lookRecipe.structure { n.structure = 0 }
        }
        return n
    }

    /// The `Strength = 100%` film grade without grain (grain is applied after the blend so
    /// Grain stays crisp and independent of Style Strength).
    var fullFilmForStrengthBlend: EditRecipe {
        var f = self
        f.film?.strength = nil
        f.grain = 0
        f.grainBlur = nil
        return f
    }

    /// Optional Snapseed RAW Develop base toggle for `ColorLUTRecipe` looks.
    /// Off (`false`/`nil`) by default so styles preserve iPhone Camera / Apple RAW colors
    /// with Snapseed's RAW auto-interpretation normalized out.
    var lutSnapseedRawBase: Bool {
        get { lut?.rawBase == true }
        set {
            guard lut != nil else { return }
            lut?.rawBase = newValue ? true : nil
        }
    }

    /// Key-path views of the film settings, for the sliders (only shown with a film look).
    var filmHalation: Double {
        get { film?.halation ?? FilmRecipe().halation }
        set { film?.halation = newValue }
    }
    var filmCrossover: Double {
        get { film?.crossover ?? FilmRecipe().crossover }
        set { film?.crossover = newValue }
    }

    var filmPixelGrain: Bool {
        get { pixelGrainValue }
        set { pixelGrainValue = newValue }
    }

    /// Default grain engine for the active look (`Snapseed` for 3D LUT looks, `Chromagraph`
    /// for physical FilmModel stocks and Original).
    var defaultGrainStyle: GrainStyle { lut != nil ? .snapseed : .chromagraph }

    /// Active grain engine (`Snapseed` vs `Chromagraph`). Stores `nil` when matching the
    /// look's default so untouched edits remain compact and backward-compatible.
    var effectiveGrainStyle: GrainStyle {
        get { grainStyle ?? defaultGrainStyle }
        set { grainStyle = newValue == defaultGrainStyle ? nil : newValue }
    }

    /// One-pixel grain across every look (Original, Snapseed, Film). Reads and syncs legacy
    /// `film?.pixelGrain` so older saved film edits keep working identically.
    var pixelGrainValue: Bool {
        get { pixelGrain ?? film?.pixelGrain ?? false }
        set {
            pixelGrain = newValue ? true : nil
            if film != nil { film?.pixelGrain = newValue ? true : nil }
        }
    }

    /// Restores or turns on grain for the active look: uses `remembered` (when re-enabling
    /// after turning off on the same look), otherwise the active look's own default grain,
    /// falling back to Snapseed's default (`25`, Size `94` ≈ Snapseed 25) for Snapseed grain
    /// and Point & Shoot's default (`FilmRecipe.defaultGrain` = 50) for Chromagraph grain.
    mutating func enableDefaultGrain(remembered: Double = 0) {
        if remembered > 0 {
            grain = remembered
            return
        }
        if let baseline = Look.named(look)?.recipe, baseline.grain > 0 {
            grain = baseline.grain
            return
        }
        if effectiveGrainStyle == .snapseed {
            grain = 25
            if grainSize == nil { grainSize = 94 }
        } else {
            grain = FilmRecipe.defaultGrain
        }
    }

    /// Slider views of the optional fields: the default is stored as nil.
    var gradeShadowHueValue: Double {
        get { gradeShadowHue ?? 210 }
        set { gradeShadowHue = newValue == 210 ? nil : newValue }
    }
    var gradeShadowAmountValue: Double {
        get { gradeShadowAmount ?? 0 }
        set { gradeShadowAmount = newValue == 0 ? nil : newValue }
    }
    var gradeMidHueValue: Double {
        get { gradeMidHue ?? 30 }
        set { gradeMidHue = newValue == 30 ? nil : newValue }
    }
    var gradeMidAmountValue: Double {
        get { gradeMidAmount ?? 0 }
        set { gradeMidAmount = newValue == 0 ? nil : newValue }
    }
    var gradeHighlightHueValue: Double {
        get { gradeHighlightHue ?? 45 }
        set { gradeHighlightHue = newValue == 45 ? nil : newValue }
    }
    var gradeHighlightAmountValue: Double {
        get { gradeHighlightAmount ?? 0 }
        set { gradeHighlightAmount = newValue == 0 ? nil : newValue }
    }
    var curveHighlightsValue: Double {
        get { curveHighlights ?? 0 }
        set { curveHighlights = newValue == 0 ? nil : newValue }
    }
    var curveLightsValue: Double {
        get { curveLights ?? 0 }
        set { curveLights = newValue == 0 ? nil : newValue }
    }
    var curveDarksValue: Double {
        get { curveDarks ?? 0 }
        set { curveDarks = newValue == 0 ? nil : newValue }
    }
    var curveShadowsValue: Double {
        get { curveShadows ?? 0 }
        set { curveShadows = newValue == 0 ? nil : newValue }
    }
    var highlightRecoveryValue: Double {
        get { highlightRecovery ?? 0 }
        set { highlightRecovery = newValue == 0 ? nil : newValue }
    }
    var rawBlackPointValue: Double {
        get { rawBlackPoint ?? 0 }
        set { rawBlackPoint = newValue == 0 ? nil : newValue }
    }
    /// The film's RAW develop keeps `recoveryHeadroom` stops for the highlights (applied
    /// after the develop instead), so nothing clips at its white: with Highlight Recovery, and
    /// with Sky Exposure, which darkens the sky before the film. Without it a bright sky is
    /// clipped to colourless white in the develop, and darkening it only gives flat grey (the
    /// owner: "sky just goes grey instead of getting its color back").
    /// A protected stack (`rawHeadroom`) always keeps it. People or Foreground below 0 keep it
    /// too (darkening a bright shirt or deck brings back what the develop would have clipped);
    /// lifting them never needs it: what's under the develop's white stays under it until the
    /// film's own shoulder takes it, so a lift alone develops exactly as before.
    var recoversHighlights: Bool {
        film != nil && (highlightRecoveryValue > 0 || skyExposureValue != 0 || rawHeadroom == true
                        || peopleExposureValue < 0 || foregroundExposureValue < 0
                        || maskList.contains { $0.isActive && $0.adjustments.darkensHighlights })
    }

    var localToneValue: Double {
        get { localTone ?? 0 }
        set { localTone = newValue == 0 ? nil : newValue }
    }
    var appleToneValue: Bool {
        get { appleTone ?? false }
        set { appleTone = newValue ? true : nil }
    }
    /// The classic Apple Tone: the film look prints Apple's rendering of the RAW, not plain
    /// scene light: the RAW develops with Apple's tone settings and goes in display-referred.
    /// Needs engine 2's measured un-render (engine 1's guessed one never saw a RAW). Only for
    /// edits made with the switch (no strength set).
    var printsAppleRender: Bool { appleTone == true && appleToneStrength == nil && (film?.renderEngine ?? 0) >= 2 }

    var appleToneStrengthValue: Double {
        get { appleToneStrength ?? 0 }
        set { appleToneStrength = newValue <= 0 ? nil : min(newValue, 100) }
    }
    /// The film look's develop gets Apple's local tone mapping as a gain map
    /// (`AppleToneMap`), at `appleToneStrength`.
    var usesAppleToneMap: Bool { film != nil && !printsAppleRender && appleToneStrengthValue > 0 }
    /// The Apple Tone slider under a film look. A classic Apple Tone edit shows 100 (Apple's
    /// full local tone mapping, the nearest the new model has); moving the slider moves it to
    /// the new model: the strength is set and the classic switch cleared.
    var appleToneSlider: Double {
        get { printsAppleRender ? 100 : appleToneStrengthValue }
        set {
            appleTone = nil
            appleToneStrengthValue = newValue
        }
    }

    /// Apple Tone's switch under the looks strip (the owner, 2026-12: "it should be Apple tone
    /// on off and then a slider for it ... like the old control. The old control used to
    /// work, the new control does not"). Film looks: on prints Apple's own rendering of the
    /// RAW (`printsAppleRender`, the classic switch); an edit made with the gain-map strength
    /// reads as on. Original: Apple's local tone mapping in the develop (`rawLocalTone` > 0;
    /// turning it on again restores the camera's amount, `EditSession.setAppleTone`).
    var appleToneOn: Bool {
        get { film != nil ? (appleTone == true || appleToneStrengthValue > 0) : rawLocalTone > 0 }
        set {
            if film != nil {
                appleTone = newValue ? true : nil
                appleToneStrength = nil
                appleToneMix = nil
            } else if !newValue {
                rawLocalTone = 0
            }
        }
    }

    /// Apple Tone's Amount, shown while it's on. Film looks: from the plain photo (0) to Apple's
    /// rendering through the film (100), `appleToneMix`. It used to be Apple's local tone
    /// mapping inside that render (`rawLocalTone`), so 0 was still Apple's render, never the
    /// photo with Apple Tone off, and on a Bayer RAW (no local tone mapping in Core Image) it
    /// did nothing at all. A gain-map edit shows its strength until this moves, which puts it
    /// on the switch's render. Original: Apple's local tone mapping in the develop, whose 0
    /// is already the photo with it off.
    var appleToneAmount: Double {
        get {
            guard film != nil else { return rawLocalTone }
            return appleTone != true && appleToneStrengthValue > 0 ? appleToneStrengthValue : appleToneMixValue
        }
        set {
            let v = min(max(newValue, 0), 100)
            if film != nil {
                appleTone = true
                appleToneStrength = nil
                appleToneMix = v >= 100 ? nil : v
            } else {
                rawLocalTone = v
            }
        }
    }
    var appleToneMixValue: Double { min(max(appleToneMix ?? 100, 0), 100) }
    /// The film photo is a blend of Apple Tone off and on (Amount under 100).
    var blendsAppleTone: Bool { printsAppleRender && appleToneMixValue < 100 }
    /// The same edit with Apple Tone off: the plain develop the Amount blends from.
    var withoutAppleTone: EditRecipe {
        var r = self
        r.appleTone = nil
        r.appleToneStrength = nil
        r.appleToneMix = nil
        return r
    }

    var dehazeValue: Double {
        get { dehaze ?? 0 }
        set { dehaze = newValue == 0 ? nil : newValue }
    }
    var skyExposureValue: Double {
        get { skyExposure ?? 0 }
        set { skyExposure = newValue == 0 ? nil : newValue }
    }
    var skySaturationValue: Double {
        get { skySaturation ?? 0 }
        set { skySaturation = newValue == 0 ? nil : newValue }
    }
    var peopleExposureValue: Double {
        get { peopleExposure ?? 0 }
        set { peopleExposure = newValue == 0 ? nil : newValue }
    }
    var foregroundExposureValue: Double {
        get { foregroundExposure ?? 0 }
        set { foregroundExposure = newValue == 0 ? nil : newValue }
    }
    /// People or Foreground is on: the shot's people masks are needed (`PeopleMask.masks`).
    var usesPeopleMasks: Bool { peopleExposureValue != 0 || foregroundExposureValue != 0 }
    var subjectExposureValue: Double {
        get { subjectExposure ?? 0 }
        set { subjectExposure = newValue == 0 ? nil : newValue }
    }
    var subjectSaturationValue: Double {
        get { subjectSaturation ?? 0 }
        set { subjectSaturation = newValue == 0 ? nil : newValue }
    }
    var filmPrinterWarm: Double {
        get { film?.printerWarm ?? 0 }
        set { film?.printerWarm = newValue == 0 ? nil : newValue }
    }
    var filmPrinterMagenta: Double {
        get { film?.printerMagenta ?? 0 }
        set { film?.printerMagenta = newValue == 0 ? nil : newValue }
    }
    var filmPush: Double {
        get { film?.push ?? 0 }
        set { film?.push = newValue == 0 ? nil : newValue }
    }
    var filmFlash: Double {
        get { film?.flash ?? 0 }
        set { film?.flash = newValue == 0 ? nil : newValue }
    }
    var filmSilver: Double {
        get { film?.silver ?? 0 }
        set { film?.silver = newValue == 0 ? nil : newValue }
    }
    var filmGrainColor: Double {
        get { film?.grainColor ?? 0 }
        set { film?.grainColor = newValue == 0 ? nil : newValue }
    }
    var filmHalationSize: Double {
        get { film?.halationSize ?? 100 }
        set { film?.halationSize = newValue == 100 ? nil : newValue }
    }
    var filmHalationColor: Double {
        get { film?.halationColor ?? 0 }
        set { film?.halationColor = newValue == 0 ? nil : newValue }
    }

    var brillianceValue: Double {
        get { brilliance ?? 0 }
        set { brilliance = newValue == 0 ? nil : newValue }
    }

    var grainSizeValue: Double {
        get { grainSize ?? 100 }
        set { grainSize = newValue == 100 ? nil : newValue }
    }
    var grainTextureValue: Double {
        get { grainTexture ?? 0 }
        set { grainTexture = newValue == 0 ? nil : newValue }
    }
    var grainBlurValue: Double {
        get { grainBlur ?? 0 }
        set { grainBlur = newValue == 0 ? nil : newValue }
    }
    var glowValue: Double {
        get { glow ?? 0 }
        set { glow = newValue == 0 ? nil : min(max(newValue, 0), 100) }
    }
    var glowWarmthValue: Double {
        get { glowWarmth ?? 0 }
        set { glowWarmth = newValue == 0 ? nil : min(max(newValue, -100), 100) }
    }
    var glowSaturationValue: Double {
        get { glowSaturation ?? 0 }
        set { glowSaturation = newValue == 0 ? nil : min(max(newValue, -100), 100) }
    }
    var focusBlurValue: Double {
        get { focusBlur ?? 0 }
        set { focusBlur = newValue <= 0 ? nil : min(newValue, 100) }
    }
    var focusDepthValue: Double {
        get { focusDepth ?? 65 }
        set { focusDepth = min(max(newValue, 0), 100) }
    }
    var focusRangeValue: Double {
        get { focusRange ?? 30 }
        set { focusRange = newValue == 30 ? nil : min(max(newValue, 0), 100) }
    }

    /// The grade without grain: what the viewfinder and the LOOK strip's thumbnails show.
    /// Grain is for the photo; live, it only crawls over the picture and hides focus and
    /// detail (the owner: "def don't show grain in the viewer").
    var withoutGrain: EditRecipe {
        var r = self
        r.grain = 0
        return r
    }
    var contrastPivotValue: Double {
        get { contrastPivot ?? FilmControls.defaultPivot }
        set { contrastPivot = newValue == FilmControls.defaultPivot ? nil : newValue }
    }

    /// The film's tone and colour controls for this edit, as its engine renders them.
    var filmControls: FilmControls {
        let engine = film?.renderEngine ?? FilmRecipe.currentEngine
        return FilmControls(contrast: contrast / 100, saturation: saturation / 100,
                            crossover: (film?.crossover ?? 0) / 100,
                            highlights: highlights / 100, shadows: shadows / 100,
                            subtractiveSaturation: engine >= 3, strongTone: engine >= 4,
                            toneRegions: engine >= 5,
                            pivot: engine >= 5 ? FilmControls.pivotStops(contrastPivotValue) : 0,
                            recovery: highlightRecoveryValue / 100)
            .withFilmTool(film)
    }

    /// The colour grade and tone curve (parametric + Lightroom-style point curves) for
    /// `ExtraGrades.applyGrade`.
    var gradeParams: ExtraGrades.GradeParams {
        ExtraGrades.GradeParams(
            curve: [curveHighlightsValue, curveLightsValue, curveDarksValue, curveShadowsValue].map { $0 / 100 },
            tints: [gradeShadowHueValue, gradeShadowAmountValue / 100, gradeMidHueValue, gradeMidAmountValue / 100,
                    gradeHighlightHueValue, gradeHighlightAmountValue / 100],
            pointRGB: ToneCurveMath.isIdentity(pointCurveRGB) ? nil : pointCurveRGB,
            pointR: ToneCurveMath.isIdentity(pointCurveR) ? nil : pointCurveR,
            pointG: ToneCurveMath.isIdentity(pointCurveG) ? nil : pointCurveG,
            pointB: ToneCurveMath.isIdentity(pointCurveB) ? nil : pointCurveB)
    }

    func pointCurve(for channel: ToneCurveChannel) -> [CurvePoint] {
        let raw: [CurvePoint]?
        switch channel {
        case .rgb: raw = pointCurveRGB
        case .red: raw = pointCurveR
        case .green: raw = pointCurveG
        case .blue: raw = pointCurveB
        }
        guard let raw, raw.count >= 2 else { return ToneCurveMath.defaultPoints }
        return ToneCurveMath.normalized(raw)
    }

    mutating func setPointCurve(_ points: [CurvePoint]?, for channel: ToneCurveChannel) {
        let cleaned = points.flatMap { ToneCurveMath.isIdentity($0) ? nil : ToneCurveMath.normalized($0) }
        switch channel {
        case .rgb: pointCurveRGB = cleaned
        case .red: pointCurveR = cleaned
        case .green: pointCurveG = cleaned
        case .blue: pointCurveB = cleaned
        }
    }

    func hasPointCurve(for channel: ToneCurveChannel) -> Bool {
        switch channel {
        case .rgb: !ToneCurveMath.isIdentity(pointCurveRGB)
        case .red: !ToneCurveMath.isIdentity(pointCurveR)
        case .green: !ToneCurveMath.isIdentity(pointCurveG)
        case .blue: !ToneCurveMath.isIdentity(pointCurveB)
        }
    }

    var hasAnyPointCurve: Bool {
        ToneCurveChannel.allCases.contains { hasPointCurve(for: $0) }
    }

    var hasParametricCurve: Bool {
        curveHighlightsValue != 0 || curveLightsValue != 0 || curveDarksValue != 0 || curveShadowsValue != 0
    }

    /// Always-24-values view of the mixer, for key-path based sliders.
    var mixerValues: [Double] {
        get { mixer ?? Array(repeating: 0, count: ColorBand.allCases.count * 3) }
        set { mixer = newValue.allSatisfy { $0 == 0 } ? nil : newValue }
    }

    var colorPointList: [ColorMixerPoint] {
        get { colorPoints ?? [] }
        set { colorPoints = newValue.isEmpty ? nil : newValue }
    }

    /// True if either any classic band or any custom picked color point has non-zero H/S/L adjustments.
    var hasActiveMixer: Bool {
        (mixer?.contains { $0 != 0 } == true) || (colorPoints?.contains(where: \.isActive) == true)
    }

    var maskList: [EditMask] {
        get { masks ?? [] }
        set { masks = newValue.isEmpty ? nil : newValue }
    }

    /// True if at least one enabled mask has non-zero adjustments.
    var hasActiveMasks: Bool {
        masks?.contains(where: \.isActive) ?? false
    }

    /// True if any mask or Focus Blur exists on this recipe (needs semantic/depth assets when rendered).
    var usesMaskAssets: Bool {
        !(masks?.isEmpty ?? true) || focusBlurValue > 0
    }

    /// Decodes a saved edit from any app version: fields it lacks take their defaults
    /// (including inside `film`), unknown ones are ignored. Never use plain JSONDecoder for
    /// stored recipes without falling back to `TolerantJSON`: synthesized `Decodable` fails
    /// on the first missing non-optional key.
    static func decodeSaved(_ data: Data) -> EditRecipe? {
        // Fast path: recipes written by the current schema decode directly without the
        // `JSONSerialization` parse → merge → re-serialize round-trip. Every optional field
        // defaults to `nil`, so if direct decoding succeeds all required keys were present
        // and the result is identical to the tolerant merge.
        if let fast = try? JSONDecoder().decode(EditRecipe.self, from: data) {
            return fast
        }
        return TolerantJSON.decode(EditRecipe.self, from: data, defaults: EditRecipe()) { saved in
            var saved = saved
            if var film = saved["film"] as? [String: Any], let base = TolerantJSON.object(FilmRecipe()) {
                // A pinned tuning from an older app version may lack fields stocks gained
                // since: take those from the current stock of the same id, except fields
                // whose absence means "off" (hue twists, dye saturation): filling those
                // from today's stock would change how the older photo looks.
                if let tuning = film["tuning"] as? [String: Any],
                   var current = TolerantJSON.object(FilmStock.namedOrRetired((tuning["id"] as? String) ?? (film["stock"] as? String))) {
                    for key in FilmStock.offWhenMissing { current.removeValue(forKey: key) }
                    film["tuning"] = TolerantJSON.merging(tuning, over: current)
                }
                saved["film"] = TolerantJSON.merging(film, over: base)
            }
            if let lut = saved["lut"] as? [String: Any], let base = TolerantJSON.object(ColorLUTRecipe(id: "")) {
                saved["lut"] = TolerantJSON.merging(lut, over: base)
            }
            // Masks are an array, which `TolerantJSON.merging` doesn't look inside: fill each
            // mask's missing keys from its own defaults, so a mask field added later can't
            // fail the whole recipe (every slider, look and crop of the photo).
            if let masks = saved["masks"] as? [[String: Any]] {
                saved["masks"] = EditMask.tolerant(masks)
            }
            if let points = saved["colorPoints"] as? [[String: Any]] {
                saved["colorPoints"] = ColorMixerPoint.tolerant(points)
            }
            return saved
        }
    }

    /// Pins the film stock's current tuning into the recipe (no-op if already pinned or
    /// not a film look). Called when an edit is baked or saved.
    mutating func freezeFilmTuning() {
        guard var f = film, f.tuning == nil else { return }
        f.tuning = FilmStock.resolved(for: self)
        // No engine means it was made before versioning, with engine 1's math (rendering
        // reads nil as 1). Pin that, never the current engine, or re-saving would change it.
        if f.engine == nil { f.engine = 1 }
        film = f
    }

    /// The tuning to render with: the pinned one, else the one the edit was made with.
    var filmStock: FilmStock? { FilmStock.resolved(for: self) }

    var isGeometryIdentity: Bool {
        crop == CGRect(x: 0, y: 0, width: 1, height: 1) && straighten == 0 && quarterTurns % 4 == 0 && !flipped
    }

    /// Where the photo is cropped, straightened, turned and flipped: what Reset Crop undoes
    /// (and its Undo puts back), leaving the grade alone.
    struct Geometry: Equatable {
        var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
        var straighten: Double = 0
        var quarterTurns = 0
        var flipped = false
        /// The whole photo, upright and unflipped.
        static let original = Geometry()
    }

    var geometry: Geometry {
        get { Geometry(crop: crop, straighten: straighten, quarterTurns: quarterTurns, flipped: flipped) }
        set {
            crop = newValue.crop
            straighten = newValue.straighten
            quarterTurns = newValue.quarterTurns
            flipped = newValue.flipped
        }
    }

    /// This recipe's look (tone, color, detail, effects) on top of `target`'s crop and RAW
    /// settings — for pasting an edit onto another photo.
    /// This edit with a look picked: tone and colour reset to the look's, crop and RAW
    /// develop kept (the editor's Looks tool, and Apply Look on several photos).
    func withLook(_ look: Look) -> EditRecipe {
        var r = self
        r.resetTone()
        look.apply(&r)
        r.look = look.id == "none" ? nil : look.id
        return r
    }

    func look(appliedTo target: EditRecipe) -> EditRecipe {
        var r = self
        r.crop = target.crop
        r.straighten = target.straighten
        r.quarterTurns = target.quarterTurns
        r.flipped = target.flipped
        r.masks = target.masks
        r.focusBlur = target.focusBlur
        r.focusDepth = target.focusDepth
        r.focusRange = target.focusRange
        r.focusPoint = target.focusPoint
        r.useRAW = target.useRAW
        r.rawInitialized = target.rawInitialized
        r.rawNoiseReduction = target.rawNoiseReduction
        r.rawLocalTone = target.rawLocalTone
        r.rawBoost = target.rawBoost
        // A film look's develop exposure depends on the target's RAW type: left for the
        // target to settle (`withFilmDevelopExposure`).
        if r.film != nil {
            r.rawFilmExposure = nil
        } else {
            r.rawFilmExposure = target.rawFilmExposure
        }
        return r
    }

    /// Clears tone & color (used before applying a Look), keeping geometry and RAW settings.
    /// This grade as the one new shots start with: the look and every slider, without
    /// anything that belongs to one photo (crop, rotation, its RAW develop settings).
    var asDefaultGrade: EditRecipe {
        var r = self
        r.crop = CGRect(x: 0, y: 0, width: 1, height: 1)
        r.straighten = 0
        r.quarterTurns = 0
        r.flipped = false
        r.masks = nil
        r.focusBlur = nil
        r.focusDepth = nil
        r.focusRange = nil
        r.focusPoint = nil
        r.useRAW = true
        r.rawInitialized = false
        // A film look's develop exposure depends on each new shot's RAW type: settled per shot.
        r.rawFilmExposure = nil
        let fresh = EditRecipe()
        r.rawNoiseReduction = fresh.rawNoiseReduction
        r.rawLocalTone = fresh.rawLocalTone
        r.rawBoost = fresh.rawBoost
        return r
    }

    mutating func resetTone() {
        let keep = self
        self = EditRecipe()
        crop = keep.crop
        straighten = keep.straighten
        quarterTurns = keep.quarterTurns
        flipped = keep.flipped
        useRAW = keep.useRAW
        rawInitialized = keep.rawInitialized
        rawNoiseReduction = keep.rawNoiseReduction
        rawLocalTone = keep.rawLocalTone
        rawBoost = keep.rawBoost
        rawFilmExposure = keep.rawFilmExposure
        // How the RAW is developed, like the settings above: it stays as the look changes.
        appleTone = keep.appleTone
        // Apple Tone sits under the looks strip: it's the light the look prints, so trying
        // another look keeps it.
        appleToneStrength = keep.appleToneStrength
        appleToneMix = keep.appleToneMix
        // Black Point is part of the RAW develop too: it stays as the look changes.
        rawBlackPoint = keep.rawBlackPoint
        // Local masks and Focus Blur belong to the photo's scene/depth, so trying another look keeps them.
        masks = keep.masks
        focusBlur = keep.focusBlur
        focusDepth = keep.focusDepth
        focusRange = keep.focusRange
        focusPoint = keep.focusPoint
        // Local Tone has no slider any more (like Subject): a look change or a reset clears it.
    }
}

/// Settings of the film emulation that have no ordinary-edit equivalent.
struct FilmRecipe: Codable, Equatable {
    /// Which film stock (`FilmStock.all`). nil = Print (edits saved before stocks existed).
    var stock: String?
    /// The stock's full tuning, pinned when the look is picked (a few KB). Rendering uses it
    /// instead of the stock's current tuning in code, so retuning a look later never
    /// changes an older photo, even when it's reopened and re-saved in the editor.
    /// nil = an edit from before tunings were pinned: `FilmStock.resolved(for:)` finds the
    /// exact tuning it was made with in the frozen history (`FilmStock.Legacy`).
    /// Picking the look again pins its current tuning: how a photo moves to the newest.
    var tuning: FilmStock?
    /// The film math's version when the tuning was pinned (`FilmRecipe.currentEngine`).
    /// nil = before versioning. A future change to the film *math* (not just a stock's
    /// numbers) that would alter older photos must keep the old behaviour for older engines.
    /// 1: the original math (also nil). 2: display-referred input (processed photos, the
    /// viewfinder) un-rendered with Apple's measured curve and saturation, exposure after.
    /// 3: engine 2 plus a subtractive Saturation slider (richer is darker, like the dyes).
    var engine: Int?

    static let currentEngine = FilmLUT.currentEngine
    /// The engine an edit renders with: nil means it predates versioning, i.e. engine 1.
    var renderEngine: Int { engine ?? 1 }
    /// 0…100; 50 = the look as designed.
    var halation: Double = 50
    /// -100…100; 0 = the look's own color crossover (warm highlights, cool shadows),
    /// -100 = none, +100 = double.
    var crossover: Double = 0

    // The Film tool (nil = off; older edits decode, untouched sliders change nothing).
    /// Printer lights: warm/cool and magenta/green, −100…100 (±2 printer points).
    var printerWarm: Double?
    var printerMagenta: Double?
    /// Push/pull, −100…100 = −2…+2 stops of development.
    var push: Double?
    /// Flashing, 0…100 (a pre-exposure up to 8% of grey's).
    var flash: Double?
    /// Silver retention (bleach bypass), 0…100.
    var silver: Double?
    /// Grain colour, −100 (monochrome) … 0 (the look's) … 100 (strongly coloured).
    var grainColor: Double?
    /// Halation spread in percent (25…300, nil = 100) and colour (−100 red … 100 warm white).
    var halationSize: Double?
    var halationColor: Double?
    /// Style Strength, 0…100 (nil = 100, full look; blends color/tone independently of grain).
    var strength: Double?
    /// Grain one pixel across at any size (Chromagraph's "Force Pixel Size Grain"). nil = off.
    var pixelGrain: Bool?

    /// Grain amount the look starts with (EditRecipe.grain, 0…200; 50 = as designed).
    static let defaultGrain: Double = 50
}

/// Copy an edit from one photo, paste it on the next.
enum EditClipboard {
    static var recipe: EditRecipe?
}

enum ColorBand: Int, CaseIterable, Identifiable {
    case red, orange, yellow, green, aqua, blue, purple, magenta
    var id: Int { rawValue }

    var name: String {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .aqua: "Aqua"
        case .blue: "Blue"
        case .purple: "Purple"
        case .magenta: "Magenta"
        }
    }

    /// Center hue in degrees.
    var hue: Double {
        switch self {
        case .red: 0
        case .orange: 30
        case .yellow: 60
        case .green: 120
        case .aqua: 180
        case .blue: 240
        case .purple: 270
        case .magenta: 300
        }
    }
}

struct Adjustment: Identifiable {
    let id: String
    let name: String
    let range: ClosedRange<Double>
    let keyPath: WritableKeyPath<EditRecipe, Double>
    /// How the value reads (nil: a whole number, signed when the slider is bipolar).
    var format: ((Double) -> String)? = nil

    var isBipolar: Bool { range.lowerBound < 0 }

    func label(_ value: Double) -> String {
        if let format { return format(value) }
        let i = Int(value.rounded())
        return isBipolar && i > 0 ? "+\(i)" : "\(i)"
    }

    /// Exposure is stored 50 per stop: ±6 stops, like Chromagraph's.
    static func stops(_ v: Double) -> String { String(format: "%+.1f", v / 50) }
    /// Chromagraph's scales, so numbers can be compared slider for slider: Contrast ±4.00
    /// (our +100 measured like its S-Curve 4.00), Highlights/Shadows ±1.00, grain amplitude
    /// 0…5.00 (our 50 = its 1.25).
    static func contrastScale(_ v: Double) -> String { String(format: "%+.2f", v / 25) }
    static func unitScale(_ v: Double) -> String { String(format: "%+.2f", v / 100) }
    static func grainScale(_ v: Double) -> String { String(format: "%.2f", v / 40) }

    static let tune: [Adjustment] = [
        .init(id: "exposure", name: "Exposure", range: -300...300, keyPath: \.exposure, format: Adjustment.stops),
        .init(id: "brilliance", name: "Brilliance", range: -100...100, keyPath: \.brillianceValue),
        .init(id: "contrast", name: "Contrast", range: -100...100, keyPath: \.contrast, format: Adjustment.contrastScale),
        .init(id: "pivot", name: "Pivot", range: 0...100, keyPath: \.contrastPivotValue,
              format: { String(format: "%.2f", $0 / 100) }),
        .init(id: "highlights", name: "Highlights", range: -100...100, keyPath: \.highlights, format: Adjustment.unitScale),
        .init(id: "shadows", name: "Shadows", range: -100...100, keyPath: \.shadows, format: Adjustment.unitScale),
        .init(id: "whites", name: "Whites", range: -100...100, keyPath: \.whites),
        .init(id: "blacks", name: "Blacks", range: -100...100, keyPath: \.blacks),
        .init(id: "saturation", name: "Saturation", range: -100...100, keyPath: \.saturation),
        .init(id: "vibrance", name: "Vibrance", range: -100...100, keyPath: \.vibrance),
        .init(id: "warmth", name: "Warmth", range: -100...100, keyPath: \.warmth),
        .init(id: "tint", name: "Tint", range: -100...100, keyPath: \.tint),
    ]

    static let details: [Adjustment] = [
        .init(id: "structure", name: "Structure", range: -100...100, keyPath: \.structure),
        .init(id: "sharpen", name: "Sharpening", range: 0...100, keyPath: \.sharpen),
        .init(id: "glow", name: "Glow", range: 0...100, keyPath: \.glowValue),
        .init(id: "glowWarmth", name: "Glow Warmth", range: -100...100, keyPath: \.glowWarmthValue),
        .init(id: "glowSaturation", name: "Glow Saturation", range: -100...100, keyPath: \.glowSaturationValue),
        .init(id: "focusBlur", name: "Focus Blur", range: 0...100, keyPath: \.focusBlurValue, format: LensBlur.apertureLabel),
        .init(id: "focusDepth", name: "Focal Plane", range: 0...100, keyPath: \.focusDepthValue,
              format: { v in v < 20 ? "Far \(Int(v.rounded()))" : v > 80 ? "Near \(Int(v.rounded()))" : "\(Int(v.rounded()))" }),
        .init(id: "focusRange", name: "Focus Range", range: 0...100, keyPath: \.focusRangeValue),
        .init(id: "fade", name: "Fade", range: 0...100, keyPath: \.fade),
        .init(id: "grain", name: "Grain", range: 0...200, keyPath: \.grain, format: Adjustment.grainScale),
        .init(id: "grainSize", name: "Grain Size", range: 25...300, keyPath: \.grainSizeValue,
              format: { String(format: "%.2f×", $0 / 100) }),
        .init(id: "grainTexture", name: "Grain Texture", range: 0...100, keyPath: \.grainTextureValue),
        .init(id: "grainBlur", name: "Grain Blur", range: 0...100, keyPath: \.grainBlurValue),
        .init(id: "vignette", name: "Vignette", range: -100...100, keyPath: \.vignette),
    ]

    /// Details for a film look: the film's own grain and halation come first.
    static let filmDetails: [Adjustment] = [
        .init(id: "grain", name: "Grain", range: 0...200, keyPath: \.grain, format: Adjustment.grainScale),
        .init(id: "grainSize", name: "Grain Size", range: 25...300, keyPath: \.grainSizeValue,
              format: { String(format: "%.2f×", $0 / 100) }),
        .init(id: "grainTexture", name: "Grain Texture", range: 0...100, keyPath: \.grainTextureValue),
        .init(id: "grainBlur", name: "Grain Blur", range: 0...100, keyPath: \.grainBlurValue),
        .init(id: "halation", name: "Halation", range: 0...100, keyPath: \.filmHalation),
        .init(id: "crossover", name: "Crossover", range: -100...100, keyPath: \.filmCrossover),
        .init(id: "structure", name: "Structure", range: -100...100, keyPath: \.structure),
        .init(id: "sharpen", name: "Sharpening", range: 0...100, keyPath: \.sharpen),
        .init(id: "glow", name: "Glow", range: 0...100, keyPath: \.glowValue),
        .init(id: "glowWarmth", name: "Glow Warmth", range: -100...100, keyPath: \.glowWarmthValue),
        .init(id: "glowSaturation", name: "Glow Saturation", range: -100...100, keyPath: \.glowSaturationValue),
        .init(id: "focusBlur", name: "Focus Blur", range: 0...100, keyPath: \.focusBlurValue, format: LensBlur.apertureLabel),
        .init(id: "focusDepth", name: "Focal Plane", range: 0...100, keyPath: \.focusDepthValue,
              format: { v in v < 20 ? "Far \(Int(v.rounded()))" : v > 80 ? "Near \(Int(v.rounded()))" : "\(Int(v.rounded()))" }),
        .init(id: "focusRange", name: "Focus Range", range: 0...100, keyPath: \.focusRangeValue),
        .init(id: "fade", name: "Fade", range: 0...100, keyPath: \.fade),
        .init(id: "vignette", name: "Vignette", range: -100...100, keyPath: \.vignette),
    ]

    /// Hue / Saturation / Luminance for one color band.
    static func mixer(_ band: ColorBand) -> [Adjustment] {
        let base = band.rawValue * 3
        return [
            .init(id: "mix\(base)", name: "\(band.name) Hue", range: -100...100, keyPath: \.mixerValues[base]),
            .init(id: "mix\(base + 1)", name: "\(band.name) Saturation", range: -100...100, keyPath: \.mixerValues[base + 1]),
            .init(id: "mix\(base + 2)", name: "\(band.name) Luminance", range: -100...100, keyPath: \.mixerValues[base + 2]),
        ]
    }

    /// Every slider by id (the editor's sub-tabs pick from these).
    static let catalog: [String: Adjustment] = {
        var out: [String: Adjustment] = [:]
        for a in tune + filmDetails + details + raw + filmTool + extras + [lookStrength] where out[a.id] == nil { out[a.id] = a }
        return out
    }()

    /// Unified Style Strength for every film & 3D LUT look (0…100%, matching Snapseed's Style Strength).
    static let lookStrength = Adjustment(id: "lookStrength", name: "Strength", range: 0...100, keyPath: \.lookStrengthValue)

    static func degrees(_ v: Double) -> String { "\(Int(v.rounded()))°" }
    static func times(_ v: Double) -> String { String(format: "%.2f×", v / 100) }

    /// The Film tool (film looks only).
    static let filmTool: [Adjustment] = [
        .init(id: "printerWarm", name: "Warm / Cool", range: -100...100, keyPath: \.filmPrinterWarm),
        .init(id: "printerMagenta", name: "Magenta / Green", range: -100...100, keyPath: \.filmPrinterMagenta),
        .init(id: "push", name: "Push / Pull", range: -100...100, keyPath: \.filmPush, format: Adjustment.stops),
        .init(id: "flash", name: "Flashing", range: 0...100, keyPath: \.filmFlash),
        .init(id: "silver", name: "Silver Retention", range: 0...100, keyPath: \.filmSilver),
        .init(id: "grainColor", name: "Grain Colour", range: -100...100, keyPath: \.filmGrainColor),
        .init(id: "halationSize", name: "Halation Size", range: 25...300, keyPath: \.filmHalationSize, format: Adjustment.times),
        .init(id: "halationColor", name: "Halation Colour", range: -100...100, keyPath: \.filmHalationColor),
    ]

    /// Colour grading, tone curve, dehaze, Apple Tone (film looks), Highlight Recovery, the
    /// people and foreground masks (Tone → Light) and the sky mask.
    static let extras: [Adjustment] = [
        .init(id: "gradeShadowHue", name: "Shadows Hue", range: 0...360, keyPath: \.gradeShadowHueValue, format: Adjustment.degrees),
        .init(id: "gradeShadowAmount", name: "Shadows Tint", range: 0...100, keyPath: \.gradeShadowAmountValue),
        .init(id: "gradeMidHue", name: "Midtones Hue", range: 0...360, keyPath: \.gradeMidHueValue, format: Adjustment.degrees),
        .init(id: "gradeMidAmount", name: "Midtones Tint", range: 0...100, keyPath: \.gradeMidAmountValue),
        .init(id: "gradeHighlightHue", name: "Highlights Hue", range: 0...360, keyPath: \.gradeHighlightHueValue, format: Adjustment.degrees),
        .init(id: "gradeHighlightAmount", name: "Highlights Tint", range: 0...100, keyPath: \.gradeHighlightAmountValue),
        .init(id: "curveHighlights", name: "Curve Highlights", range: -100...100, keyPath: \.curveHighlightsValue),
        .init(id: "curveLights", name: "Curve Lights", range: -100...100, keyPath: \.curveLightsValue),
        .init(id: "curveDarks", name: "Curve Darks", range: -100...100, keyPath: \.curveDarksValue),
        .init(id: "curveShadows", name: "Curve Shadows", range: -100...100, keyPath: \.curveShadowsValue),
        .init(id: "dehaze", name: "Dehaze", range: -100...100, keyPath: \.dehazeValue),
        .init(id: "appleTone", name: "Apple Tone", range: 0...100, keyPath: \.appleToneSlider),
        .init(id: "highlightRecovery", name: "Highlight Recovery", range: 0...100, keyPath: \.highlightRecoveryValue),
        .init(id: "rawBlack", name: "Black Point", range: 0...100, keyPath: \.rawBlackPointValue),
        .init(id: "peopleExposure", name: "People", range: -100...100, keyPath: \.peopleExposureValue, format: Adjustment.stops),
        .init(id: "foregroundExposure", name: "Foreground", range: -100...100, keyPath: \.foregroundExposureValue,
              format: Adjustment.stops),
        .init(id: "skyExposure", name: "Sky Exposure", range: -100...100, keyPath: \.skyExposureValue, format: Adjustment.stops),
        .init(id: "skySaturation", name: "Sky Saturation", range: -100...100, keyPath: \.skySaturationValue),
    ]

    /// Apple Tone on Original: Apple's own local tone mapping in the RAW develop
    /// (`rawLocalTone`; its default is the camera's). Same id as the film one (one ⓘ entry).
    static let appleToneOriginal = Adjustment(id: "appleTone", name: "Apple Tone", range: 0...100, keyPath: \.rawLocalTone)
    /// Apple Tone's Amount (under its switch, every look): Apple's local tone mapping.
    static let appleToneAmount = Adjustment(id: "appleToneAmount", name: "Amount", range: 0...100, keyPath: \.appleToneAmount)
    /// A classic Apple Tone edit (`printsAppleRender`): the film slider, labelled so.
    static let appleToneClassic = Adjustment(id: "appleTone", name: "Apple Tone · Classic", range: 0...100, keyPath: \.appleToneSlider)

    /// The RAW develop's own settings. Tone → RAW (Apple Local Tone, Film Contrast) left the
    /// editor in 2026-12: `rawLocalTone` is Original's Apple Tone, `rawBoost` stays at the
    /// camera's default; older edits keep their values and render as before.
    static let raw: [Adjustment] = [
        .init(id: "rawNR", name: "Noise Reduction", range: 0...100, keyPath: \.rawNoiseReduction),
        .init(id: "exposure", name: "Exposure", range: -300...300, keyPath: \.exposure, format: Adjustment.stops),
        .init(id: "warmth", name: "Temperature", range: -100...100, keyPath: \.warmth),
        .init(id: "tint", name: "Tint", range: -100...100, keyPath: \.tint),
    ]
}

/// Named sets of looks, so whole families can be tried side by side: the camera's LOOK
/// picker and the editor's Looks tool show one set (or all), and the guide groups by set.
/// Stored by id (`CameraSettings.lookSet`), so an unknown id just means "all".
enum LookSet: String, CaseIterable, Identifiable {
    case essentials, stocks, golden, movie, grades
    case snapseed, snapseedClassic, snapseedLooks, snapseedNoir, snapseedVintage, snapseedRetrolux, snapseedBW
    var id: String { rawValue }

    var name: String {
        switch self {
        case .essentials: "Essentials"
        case .stocks: "Film Stocks"
        case .golden: "Golden 200"
        case .movie: "Movie"
        case .grades: "Grades"
        case .snapseed: "Snapseed Film"
        case .snapseedClassic: "Snapseed Classic"
        case .snapseedLooks: "Snapseed Looks"
        case .snapseedNoir: "Snapseed Noir"
        case .snapseedVintage: "Snapseed Vintage"
        case .snapseedRetrolux: "Snapseed Retrolux"
        case .snapseedBW: "Snapseed B&W"
        }
    }

    /// What the set is, for the picker and the guide's section header.
    var detail: String {
        switch self {
        case .essentials: "Phromagraph, Punch and Noir."
        case .stocks: "Real film stocks: each renders skin, foliage and skies its own way, with dense blacks and dye-dense color."
        case .golden: "Golden 200, matched to a real roll, and its variations: the same film on a neutral scanner, two stops over, pushed, and its 400-speed sibling."
        case .movie: "Movie grades built like film: Technicolor, teal and orange, tungsten night, bleach bypass."
        case .grades: "An earlier pass at movie grades, kept to compare: neon night, seventies slide and a gritty bleach bypass."
        case .snapseed: "Exact 17³ 3D color LUTs captured from Snapseed 4.2.6's 11 flagship film emulsions (KP1–TC1), with matching 4-axis grain."
        case .snapseedClassic: "All 20 classic Snapseed Grainy Film styles (Y01–X05) captured as exact 17³ 3D color LUTs."
        case .snapseedLooks: "All 15 Snapseed 4.2.6 signature Looks (Pop, Portrait, Smooth, Bright, Faded/Golden/Vintage Glow, Venice ‘76, Cinematic Film, Silhouette) with matched color LUTs, Optical Glow, structure and grain."
        case .snapseedNoir: "All 14 Snapseed Noir black-and-white film styles (S01–H03) with washed shadows and organic grain."
        case .snapseedVintage: "All 12 Snapseed Vintage color styles (1–12) with classic warm/faded shifts and soft corner vignette."
        case .snapseedRetrolux: "All 13 Snapseed Retrolux color styles (1–13) with de-vignetted color LUTs and matched vignette."
        case .snapseedBW: "All 6 Snapseed Black & White presets (Neutral through Darken Sky) with built-in channel filtering."
        }
    }

    /// The looks in this set, in order (Original isn't in any set; pickers add it).
    var looks: [Look] { Look.all.filter { $0.set == self && $0.id != "none" } }

    static func named(_ id: String?) -> LookSet? { id.flatMap(LookSet.init(rawValue:)) }
}

struct Look: Identifiable {
    let id: String
    let name: String
    /// One or two plain sentences shown in the look guide.
    let detail: String
    /// The named set the pickers group it under.
    var set: LookSet = .essentials
    /// The camera shoots Bayer RAW for this look (Print). Other looks work on whatever
    /// the camera's processing setting produces, and develop from RAW when there is one.
    var capturesRAW = false
    let apply: (inout EditRecipe) -> Void

    /// A film-stock look: the stock (FilmStock+Stocks.swift) does tone, color, halation
    /// and grain; `extra` adds ordinary adjustments on top (B&W, vignette, texture).
    private static func film(_ stock: String, _ extra: @escaping (inout EditRecipe) -> Void = { _ in })
        -> (inout EditRecipe) -> Void {
        { r in
            // Pin the stock's tuning as it is right now (see FilmRecipe.tuning). The RAW
            // develop's exposure depends on the photo's RAW type: left for it to settle.
            r.film = FilmRecipe(stock: stock, tuning: FilmStock.named(stock), engine: FilmRecipe.currentEngine)
            r.rawFilmExposure = nil
            r.grain = FilmRecipe.defaultGrain
            extra(&r)
        }
    }

    /// A 3D color-table look (our second film/style model: `ColorLUT.swift`). Renders
    /// through a 17³ sRGB LUT with `strength` (0…100%) plus optional 4-axis grain & spatial
    /// defaults (`structure`, `vignette`), keeping every standard editor control active.
    private static func lut(_ id: String, strength: Double = 100,
                            _ extra: @escaping (inout EditRecipe) -> Void = { _ in })
        -> (inout EditRecipe) -> Void {
        { r in
            r.lut = ColorLUTRecipe(id: id, strength: strength)
            extra(&r)
        }
    }

    static func named(_ id: String?) -> Look? {
        guard let id else { return nil }
        return all.first { $0.id == id && $0.id != "none" }
    }

    /// A fresh recipe containing just this look.
    var recipe: EditRecipe {
        var r = EditRecipe()
        apply(&r)
        r.look = id == "none" ? nil : id
        return r
    }

    static let all: [Look] = [
        Look(id: "none", name: "Original", detail: "No look: the RAW developed close to how the Camera app would, with no film rendering.") { _ in },
        // Print is no longer offered (2026-11-24, `Look.printLook`); Phromagraph is the same
        // rendering, fitted to Chromagraph.
        // Fitted to Chromagraph Camera's own renders of its RAWs (scripts/phromagraph.py),
        // separate from Print: Print is our film model tuned by eye; Phromagraph is the
        // measured match. Grain starts off, as in Chromagraph; the Grain slider at 50
        // gives Chromagraph's grain 1.25.
        Look(id: "phromagraph", name: "Phromagraph", detail: "Matched to Chromagraph's own renders: creamy highlights, teal-leaning mid-tones, dense soft blacks and a faint glow. Grain off; add it with the Grain slider.",
             capturesRAW: true, apply: film("phromagraph") { $0.grain = 0 }),
        Look(id: "punch", name: "Punch", detail: "Vivid color negative pushed hard: maximum color, bold contrast, bright and clean, with extra crunch.",
             apply: film("punch") { $0.structure = 15 }),
        Look(id: "noir", name: "Noir", detail: "Pushed black and white: inky cold-toned blacks, hard contrast, heavy grain, glow and a deep vignette.",
             apply: film("noir") { $0.mono = true; $0.vignette = 34 }),
        // The rest are film stocks too (scripts/film-looks.json), in named sets (`LookSet`)
        // so whole families can be compared on the phone. Film Stocks and Movie are built
        // on structure, not tint: each has its own color rendering by hue
        // (`FilmStock.hueTwists`: emerald greens, a slide film's deep skies, teal and orange
        // with skin locked), dye saturation in density (saturated colors get darker, as
        // with dyes), its own tone curve and crossover, real blacks, halation and grain.
        // The looks they replaced (Natural, Warm 400, Skin, Cool Air, Cine, Chrome, Faded,
        // Mono 400, Silver) are retired: photos made with them keep rendering from their
        // pinned tuning or `FilmStock.Legacy` (see `Look.retired`).
        Look(id: "portrait400", name: "Portrait 400", detail: "Portrait negative: soft contrast into real blacks, warm luminous skin, olive-leaning greens, pale cyan skies and a long, forgiving highlight roll-off.",
             set: .stocks, apply: film("portrait400") { $0.structure = -6 }),
        // The owner liked Portrait 400 at Exposure −1 for its highlights, but not how dark it
        // made the rest (2026-12-09). Measured: −1 cut the share near white from 14% to 5%
        // and brought back highlight colour; Highlight Recovery 60 at 0 EV does the same
        // (4.6%) and leaves shadows and mid-tones where they were. Same stock.
        Look(id: "portrait400plus", name: "Portrait 400+", detail: "Portrait 400 with its highlights held back: skies, clouds and bright skin keep their colour and detail, and shadows and mid-tones stay just as bright.",
             set: .stocks, apply: film("portrait400") { $0.structure = -6; $0.highlightRecovery = 60 }),
        Look(id: "evergreen", name: "Evergreen", detail: "Fuji-style negative: cool and crisp, emerald greens, pink-leaning skin, magenta highlights over green shadows.",
             set: .stocks, apply: film("evergreen") { $0.vignette = 8 }),
        Look(id: "classicslide", name: "Slide", detail: "Classic slide film: dense blacks, hard contrast, intense reds and golden yellows against muted olive greens and deep blue skies.",
             set: .stocks, apply: film("classicslide") { $0.vignette = 12 }),
        Look(id: "lush", name: "Lush", detail: "Vivid landscape slide: lush greens, deep violet-leaning skies, warm colors pushed toward red and a hard white clip.",
             set: .stocks, apply: film("lush") { $0.vignette = 14; $0.structure = 8 }),
        // Designed from the stocks' datasheet curves (gamma per layer, latitude, spectral
        // sensitivities) and how each is known to render, on Golden 200's lab rendering
        // (docs/film-looks.md §1⅞). Names avoid the films' trademarks, like the rest.
        Look(id: "vivid100", name: "Vivid 100", detail: "Fine-grain vivid negative: punchy, saturated reds and deep blue skies, neutral greys and dense blacks.",
             set: .stocks, apply: film("vivid100") { $0.vignette = 8 }),
        Look(id: "metro400", name: "Metro 400", detail: "Consumer 400 negative, Fuji-style: lime-to-emerald greens, cool cyan-blue highlights over warmer shadows, soft blacks.",
             set: .stocks, apply: film("metro400") { $0.vignette = 10 }),
        Look(id: "mint400", name: "Mint 400", detail: "Pastel pro negative: airy and soft, mint greens, pink skin, pale cool skies.",
             set: .stocks, apply: film("mint400") { $0.vignette = 6 }),
        Look(id: "glow800", name: "Glow 800T", detail: "Tungsten movie film without its anti-halation layer: cool and teal by day, warm lights glowing red, soft contrast into deep blacks.",
             set: .stocks, apply: film("glow800") { $0.vignette = 15 }),
        // Snapseed 4.2.6 exact 17³ 3D color LUTs (Model 2: ColorLUT.swift, packed by
        // scripts/snapseed-pack-luts.py from Hald CLUT captures and cross-validated against
        // 20 full-res RAW scenes: zero-shot Oklab ΔE 0.0020–0.0057 across all 31 films).
        // 1) Flagship Grainy Film Emulsions (11: KP1–TC1) — exact Snapseed defaults
        //    (Style Strength 80, Grain 25, measured Size/Texture; Grain Blur 0 = crisp by default)
        Look(id: "snap_kp1", name: "Studio 400", detail: "Snapseed KP1 (400-speed portrait negative): creamy highlights, warm natural skin, gentle contrast and soft organic grain.",
             set: .snapseed, apply: lut("snap_kp1", strength: 80) { $0.grain = 25; $0.grainSize = 149; $0.grainTexture = 50 }),
        Look(id: "snap_kp2", name: "Studio 160", detail: "Snapseed KP2 (160-speed portrait negative): muted cyan-grey skies, rich teal foliage, fine grain and warm skin tones.",
             set: .snapseed, apply: lut("snap_kp2", strength: 80) { $0.grain = 25; $0.grainSize = 108; $0.grainTexture = 45 }),
        Look(id: "snap_kg1", name: "Sunburst 200", detail: "Snapseed KG1 (200-speed consumer negative): golden sunlit warmth, lively yellows and olive greens, crisp cyan sky.",
             set: .snapseed, apply: lut("snap_kg1", strength: 80) { $0.grain = 25; $0.grainSize = 135; $0.grainTexture = 45 }),
        Look(id: "snap_ke1", name: "Amber 200", detail: "Snapseed KE1 (200-speed slide): punchy amber-orange warmth, lifted cyan skies and bold color contrast.",
             set: .snapseed, apply: lut("snap_ke1", strength: 80) { $0.grain = 25; $0.grainSize = 135; $0.grainTexture = 45 }),
        Look(id: "snap_fs1", name: "Emerald 200", detail: "Snapseed FS1 (200-speed cool negative): crisp cool shadows, subtle rose highlights and deep blue skies.",
             set: .snapseed, apply: lut("snap_fs1", strength: 80) { $0.grain = 25; $0.grainSize = 135; $0.grainTexture = 45 }),
        Look(id: "snap_fs2", name: "Nightfall 800", detail: "Snapseed FS2 (800-speed fast negative): deep inky cool shadows, punchy midtones and coarser 800-speed grain.",
             set: .snapseed, apply: lut("snap_fs2", strength: 80) { $0.grain = 25; $0.grainSize = 163; $0.grainTexture = 55 }),
        Look(id: "snap_fp1", name: "Airy 400", detail: "Snapseed FP1 (400-speed pastel pro negative): clean whites, vivid cyan-blue skies and open balanced tones.",
             set: .snapseed, apply: lut("snap_fp1", strength: 80) { $0.grain = 25; $0.grainSize = 149; $0.grainTexture = 50 }),
        Look(id: "snap_ag1", name: "Optima 200", detail: "Snapseed AG1 (200-speed European color negative): warm balanced contrast, classic skin and clean greens.",
             set: .snapseed, apply: lut("snap_ag1", strength: 80) { $0.grain = 25; $0.grainSize = 135; $0.grainTexture = 50 }),
        Look(id: "snap_as1", name: "Scala 200", detail: "Snapseed AS1 (200-speed B&W reversal slide): crisp silver monochrome with rich midtone separation and medium grain.",
             set: .snapseed, apply: lut("snap_as1", strength: 100) { $0.grain = 25; $0.grainSize = 135; $0.grainTexture = 50 }),
        Look(id: "snap_pd1", name: "Instant 600", detail: "Snapseed PD1 (instant pack film): lifted olive-brown blacks, dusty slate skies and creamy low-contrast highlights.",
             set: .snapseed, apply: lut("snap_pd1", strength: 80) { $0.grain = 25; $0.grainSize = 94; $0.grainTexture = 45 }),
        Look(id: "snap_tc1", name: "Dye Transfer", detail: "Snapseed TC1 (three-strip cinema): bold saturated primaries, crimson reds and deep cyan skies.",
             set: .snapseed, apply: lut("snap_tc1", strength: 80) { $0.grain = 25; $0.grainSize = 149; $0.grainTexture = 50 }),
        // 2) Classic Grainy Film Styles (20: Y01–X05 — exact Snapseed default Grain 25, Size 25 -> 94)
        Look(id: "snap_y01", name: "Film Y01", detail: "Snapseed Classic Grainy Film Y01: soft pastel cyan highlights and warm lifted shadows.",
             set: .snapseedClassic, apply: lut("snap_y01", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_y02", name: "Film Y02", detail: "Snapseed Classic Grainy Film Y02: deep teal-amber contrast with warm golden highlights.",
             set: .snapseedClassic, apply: lut("snap_y02", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_a01", name: "Film A01", detail: "Snapseed Classic Grainy Film A01: warm neutral negative with subtle amber skin and clean shadows.",
             set: .snapseedClassic, apply: lut("snap_a01", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_a02", name: "Film A02", detail: "Snapseed Classic Grainy Film A02: vivid warm reds and deep punchy shadow contrast.",
             set: .snapseedClassic, apply: lut("snap_a02", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_a03", name: "Film A03", detail: "Snapseed Classic Grainy Film A03: golden rose tint with softened matte blacks.",
             set: .snapseedClassic, apply: lut("snap_a03", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_a04", name: "Film A04", detail: "Snapseed Classic Grainy Film A04: cool violet-tinted shadows and crisp bright whites.",
             set: .snapseedClassic, apply: lut("snap_a04", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_b01", name: "Film B01", detail: "Snapseed Classic Grainy Film B01: understated cool daylight film with clean neutral skin.",
             set: .snapseedClassic, apply: lut("snap_b01", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_b02", name: "Film B02", detail: "Snapseed Classic Grainy Film B02: crisp cyan-blue tint with rich natural foliage.",
             set: .snapseedClassic, apply: lut("snap_b02", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_b03", name: "Film B03", detail: "Snapseed Classic Grainy Film B03: muted dusty rose midtones over cool shadows.",
             set: .snapseedClassic, apply: lut("snap_b03", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_b04", name: "Film B04", detail: "Snapseed Classic Grainy Film B04: cool desaturated film with slate skies and soft highlights.",
             set: .snapseedClassic, apply: lut("snap_b04", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_l01", name: "Film L01", detail: "Snapseed Classic Grainy Film L01: soft luminous low-contrast film with warm cream highlights.",
             set: .snapseedClassic, apply: lut("snap_l01", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_l02", name: "Film L02", detail: "Snapseed Classic Grainy Film L02: bright green-cyan cross-processed vintage tones.",
             set: .snapseedClassic, apply: lut("snap_l02", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_l03", name: "Film L03", detail: "Snapseed Classic Grainy Film L03: warm peach highlights over soft faded shadows.",
             set: .snapseedClassic, apply: lut("snap_l03", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_l04", name: "Film L04", detail: "Snapseed Classic Grainy Film L04: punchy warm-cool split tone with crisp contrast.",
             set: .snapseedClassic, apply: lut("snap_l04", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_l05", name: "Film L05", detail: "Snapseed Classic Grainy Film L05: dreamy pastel matte finish with gentle lifted blacks.",
             set: .snapseedClassic, apply: lut("snap_l05", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_x01", name: "Film X01", detail: "Snapseed Classic Grainy Film X01: balanced modern film grade with rich deep shadows.",
             set: .snapseedClassic, apply: lut("snap_x01", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_x02", name: "Film X02", detail: "Snapseed Classic Grainy Film X02: bold cyan-green shadows and warm sunlit skin.",
             set: .snapseedClassic, apply: lut("snap_x02", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_x03", name: "Film X03", detail: "Snapseed Classic Grainy Film X03: deep emerald greens and dramatic high-contrast highlights.",
             set: .snapseedClassic, apply: lut("snap_x03", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_x04", name: "Film X04", detail: "Snapseed Classic Grainy Film X04: warm magenta-gold cast with vibrant street-photo color.",
             set: .snapseedClassic, apply: lut("snap_x04", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_x05", name: "Film X05", detail: "Snapseed Classic Grainy Film X05: nostalgic cool olive fade with restrained saturation.",
             set: .snapseedClassic, apply: lut("snap_x05", strength: 80) { $0.grain = 25; $0.grainSize = 94 }),
        // 3) Snapseed Looks (all 15 Snapseed 4.2.6 Looks: 7 clean + 8 Glow & Community Looks)
        Look(id: "snap_look_portrait", name: "Portrait", detail: "Snapseed Look Portrait: soft optical glamour glow with gentle desaturation and a subtle portrait vignette.",
             set: .snapseedLooks, apply: lut("snap_look_portrait", strength: 100) { $0.glow = 27; $0.glowSaturation = -14; $0.vignette = 32 }),
        Look(id: "snap_look_smooth", name: "Smooth", detail: "Snapseed Look Smooth: dreamy neutral optical diffusion that softens skin and blooms highlights.",
             set: .snapseedLooks, apply: lut("snap_look_smooth", strength: 100) { $0.glow = 50 }),
        Look(id: "snap_look_pop", name: "Pop", detail: "Snapseed Look Pop: punchy saturation, bright midtones and crisp contrast.",
             set: .snapseedLooks, apply: lut("snap_look_pop", strength: 100)),
        Look(id: "snap_look_accentuate", name: "Accentuate", detail: "Snapseed Look Accentuate: richer color depth and warm micro-contrast.",
             set: .snapseedLooks, apply: lut("snap_look_accentuate", strength: 100)),
        Look(id: "snap_look_faded_glow", name: "Faded Glow", detail: "Snapseed Look Faded Glow: cool desaturated optical glow over a faded vintage matte grade and soft corner vignette.",
             set: .snapseedLooks, apply: lut("snap_look_faded_glow", strength: 100) { $0.glow = 39; $0.glowWarmth = -20; $0.glowSaturation = -18; $0.vignette = 37 }),
        Look(id: "snap_look_morning", name: "Morning", detail: "Snapseed Look Morning: warm sunlit tint with open shadows and crisp local structure.",
             set: .snapseedLooks, apply: lut("snap_look_morning", strength: 100) { $0.structure = 16 }),
        Look(id: "snap_look_bright", name: "Bright", detail: "Snapseed Look Bright: airy high-key lift with warm golden diffusion and open bright edges.",
             set: .snapseedLooks, apply: lut("snap_look_bright", strength: 100) { $0.glow = 31; $0.glowWarmth = 41; $0.glowSaturation = -9; $0.vignette = -12 }),
        Look(id: "snap_look_fine_art", name: "Fine Art", detail: "Snapseed Look Fine Art: crisp sculptural black and white with rich micro-contrast.",
             set: .snapseedLooks, apply: lut("snap_look_fine_art", strength: 100) { $0.structure = 10 }),
        Look(id: "snap_look_push", name: "Push", detail: "Snapseed Look Push: high-contrast monochrome pushed for dramatic tonal punch.",
             set: .snapseedLooks, apply: lut("snap_look_push", strength: 100)),
        Look(id: "snap_look_structure", name: "Structure", detail: "Snapseed Look Structure: gritty tonal black and white emphasizing fine texture.",
             set: .snapseedLooks, apply: lut("snap_look_structure", strength: 100) { $0.structure = 12 }),
        Look(id: "snap_look_silhouette", name: "Silhouette", detail: "Snapseed Look Silhouette: stark ink-black shadows and bright high-key monochrome.",
             set: .snapseedLooks, apply: lut("snap_look_silhouette", strength: 100) { $0.structure = -20 }),
        Look(id: "snap_look_golden_glow", name: "Golden Glow", detail: "Snapseed Look Golden Glow: sunlit amber bloom over a warm lifted film curve and fine organic grain.",
             set: .snapseedLooks, apply: lut("snap_look_golden_glow", strength: 100) { $0.glow = 49; $0.glowWarmth = 58; $0.glowSaturation = -33; $0.grain = 25; $0.grainSize = 108; $0.grainTexture = 45 }),
        Look(id: "snap_look_vintage_glow", name: "Vintage Glow", detail: "Snapseed Look Vintage Glow: heavy nostalgic diffusion, warm desaturated halo and deep vintage vignette.",
             set: .snapseedLooks, apply: lut("snap_look_vintage_glow", strength: 100) { $0.glow = 58; $0.glowWarmth = 27; $0.glowSaturation = -49; $0.vignette = 49 }),
        Look(id: "snap_look_venice_76", name: "Venice ‘76", detail: "Snapseed Look Venice ‘76: retro 1970s sunlit film tones with medium organic grain and subtle optical glow.",
             set: .snapseedLooks, apply: lut("snap_look_venice_76", strength: 100) { $0.glow = 29; $0.grain = 40; $0.grainSize = 149; $0.grainTexture = 50 }),
        Look(id: "snap_look_cinematic_film", name: "Cinematic Film", detail: "Snapseed Look Cinematic Film: deep theatrical film contrast, warm highlight bloom, vignette and classic grain.",
             set: .snapseedLooks, apply: lut("snap_look_cinematic_film", strength: 100) { $0.glow = 26; $0.glowWarmth = 25; $0.vignette = 24; $0.grain = 25; $0.grainSize = 135; $0.grainTexture = 45 }),
        // 4) Snapseed Noir (14 B&W film noir styles — exact Snapseed default Grain 25, Size 25 -> 94)
        Look(id: "snap_noir_s01", name: "Noir S01", detail: "Snapseed Noir S01: warm soft silver monochrome with gentle shadow wash.",
             set: .snapseedNoir, apply: lut("snap_noir_s01", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_s02", name: "Noir S02", detail: "Snapseed Noir S02: dark moody warm-toned monochrome with deep blacks.",
             set: .snapseedNoir, apply: lut("snap_noir_s02", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_s03", name: "Noir S03", detail: "Snapseed Noir S03: antique sepia-washed noir with soft highlights.",
             set: .snapseedNoir, apply: lut("snap_noir_s03", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_s04", name: "Noir S04", detail: "Snapseed Noir S04: bold silver-gelatin contrast with neutral blacks.",
             set: .snapseedNoir, apply: lut("snap_noir_s04", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_c01", name: "Noir C01", detail: "Snapseed Noir C01: cool cyan-tinted film noir with crisp highlight roll-off.",
             set: .snapseedNoir, apply: lut("snap_noir_c01", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_c02", name: "Noir C02", detail: "Snapseed Noir C02: atmospheric blue-steel monochrome with open midtones.",
             set: .snapseedNoir, apply: lut("snap_noir_c02", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_c03", name: "Noir C03", detail: "Snapseed Noir C03: slate-blue faded noir with gentle lifted shadows.",
             set: .snapseedNoir, apply: lut("snap_noir_c03", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_f01", name: "Noir F01", detail: "Snapseed Noir F01: classic faded darkroom monochrome with soft matte blacks.",
             set: .snapseedNoir, apply: lut("snap_noir_f01", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_f02", name: "Noir F02", detail: "Snapseed Noir F02: charcoal low-key faded noir with smooth tonal steps.",
             set: .snapseedNoir, apply: lut("snap_noir_f02", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_f03", name: "Noir F03", detail: "Snapseed Noir F03: smoky neutral monochrome with lifted shadow detail.",
             set: .snapseedNoir, apply: lut("snap_noir_f03", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_f04", name: "Noir F04", detail: "Snapseed Noir F04: bright airy faded noir with silky highlights.",
             set: .snapseedNoir, apply: lut("snap_noir_f04", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_h01", name: "Noir H01", detail: "Snapseed Noir H01: punchy high-contrast street noir with crisp blacks.",
             set: .snapseedNoir, apply: lut("snap_noir_h01", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_h02", name: "Noir H02", detail: "Snapseed Noir H02: hard-edged graphic noir with glowing whites.",
             set: .snapseedNoir, apply: lut("snap_noir_h02", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        Look(id: "snap_noir_h03", name: "Noir H03", detail: "Snapseed Noir H03: intense dramatic silver noir with deep shadow crush.",
             set: .snapseedNoir, apply: lut("snap_noir_h03", strength: 100) { $0.grain = 25; $0.grainSize = 94 }),
        // 5) Snapseed Vintage (12 classic vintage color styles)
        Look(id: "snap_vintage_01", name: "Vintage 1", detail: "Snapseed Vintage Style 1: warm amber highlights with soft faded vignette.",
             set: .snapseedVintage, apply: lut("snap_vintage_01", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_02", name: "Vintage 2", detail: "Snapseed Vintage Style 2: dusty rose and pale golden vintage wash.",
             set: .snapseedVintage, apply: lut("snap_vintage_02", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_03", name: "Vintage 3", detail: "Snapseed Vintage Style 3: muted olive shadows and nostalgic warm tones.",
             set: .snapseedVintage, apply: lut("snap_vintage_03", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_04", name: "Vintage 4", detail: "Snapseed Vintage Style 4: soft cool-cyan shadows with creamy highlights.",
             set: .snapseedVintage, apply: lut("snap_vintage_04", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_05", name: "Vintage 5", detail: "Snapseed Vintage Style 5: mellow golden-brown print patina.",
             set: .snapseedVintage, apply: lut("snap_vintage_05", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_06", name: "Vintage 6", detail: "Snapseed Vintage Style 6: soft green-tinted retro print with gentle contrast.",
             set: .snapseedVintage, apply: lut("snap_vintage_06", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_07", name: "Vintage 7", detail: "Snapseed Vintage Style 7: cool slate shadows and warm paper whites.",
             set: .snapseedVintage, apply: lut("snap_vintage_07", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_08", name: "Vintage 8", detail: "Snapseed Vintage Style 8: warm faded peach highlights with nostalgic contrast.",
             set: .snapseedVintage, apply: lut("snap_vintage_08", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_09", name: "Vintage 9", detail: "Snapseed Vintage Style 9: sunlit yellow-green vintage color shift.",
             set: .snapseedVintage, apply: lut("snap_vintage_09", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_10", name: "Vintage 10", detail: "Snapseed Vintage Style 10: subtle rose-magenta tint over balanced shadows.",
             set: .snapseedVintage, apply: lut("snap_vintage_10", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_11", name: "Vintage 11", detail: "Snapseed Vintage Style 11: cool muted teal cast with retro print curve.",
             set: .snapseedVintage, apply: lut("snap_vintage_11", strength: 100) { $0.vignette = 30 }),
        Look(id: "snap_vintage_12", name: "Vintage 12", detail: "Snapseed Vintage Style 12: deep rich vintage warmth with crisp corner vignette.",
             set: .snapseedVintage, apply: lut("snap_vintage_12", strength: 100) { $0.vignette = 30 }),
        // 6) Snapseed Retrolux (13 color styles with de-vignetted LUT + matched vignette)
        Look(id: "snap_retrolux_01", name: "Retrolux 1", detail: "Snapseed Retrolux Style 1: warm amber-rose retro shift with soft contrast.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_01", strength: 100) { $0.vignette = 20 }),
        Look(id: "snap_retrolux_02", name: "Retrolux 2", detail: "Snapseed Retrolux Style 2: dreamy lavender-blue retro highlights.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_02", strength: 100) { $0.vignette = 23 }),
        Look(id: "snap_retrolux_03", name: "Retrolux 3", detail: "Snapseed Retrolux Style 3: vintage golden-green cast with dark corners.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_03", strength: 100) { $0.vignette = 28 }),
        Look(id: "snap_retrolux_04", name: "Retrolux 4", detail: "Snapseed Retrolux Style 4: cross-processed lime-gold highlights and deep vignette.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_04", strength: 100) { $0.vignette = 29 }),
        Look(id: "snap_retrolux_05", name: "Retrolux 5", detail: "Snapseed Retrolux Style 5: warm sunset peach glow with retro fade.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_05", strength: 100) { $0.vignette = 20 }),
        Look(id: "snap_retrolux_06", name: "Retrolux 6", detail: "Snapseed Retrolux Style 6: rich nostalgic amber warmth and lifted shadows.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_06", strength: 100) { $0.vignette = 22 }),
        Look(id: "snap_retrolux_07", name: "Retrolux 7", detail: "Snapseed Retrolux Style 7: dusty magenta-pink retro film wash.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_07", strength: 100) { $0.vignette = 23 }),
        Look(id: "snap_retrolux_08", name: "Retrolux 8", detail: "Snapseed Retrolux Style 8: warm crimson-rose vintage grade with bold vignette.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_08", strength: 100) { $0.vignette = 27 }),
        Look(id: "snap_retrolux_09", name: "Retrolux 9", detail: "Snapseed Retrolux Style 9: toasted caramel warmth with soft highlight fade.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_09", strength: 100) { $0.vignette = 25 }),
        Look(id: "snap_retrolux_10", name: "Retrolux 10", detail: "Snapseed Retrolux Style 10: vivid cyan-aqua retro cross-process.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_10", strength: 100) { $0.vignette = 21 }),
        Look(id: "snap_retrolux_11", name: "Retrolux 11", detail: "Snapseed Retrolux Style 11: moody earthy sepia-olive retro grade.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_11", strength: 100) { $0.vignette = 33 }),
        Look(id: "snap_retrolux_12", name: "Retrolux 12", detail: "Snapseed Retrolux Style 12: deep rustic bronze retro shadows with strong vignette.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_12", strength: 100) { $0.vignette = 33 }),
        Look(id: "snap_retrolux_13", name: "Retrolux 13", detail: "Snapseed Retrolux Style 13: soft cool desaturated retro film.",
             set: .snapseedRetrolux, apply: lut("snap_retrolux_13", strength: 100) { $0.vignette = 22 }),
        // 7) Snapseed Black & White (6 presets)
        Look(id: "snap_bw_neutral", name: "B&W Neutral", detail: "Snapseed Black & White Neutral: clean balanced monochrome conversion.",
             set: .snapseedBW, apply: lut("snap_bw_neutral", strength: 100)),
        Look(id: "snap_bw_contrast", name: "B&W Contrast", detail: "Snapseed Black & White Contrast: crisp deep blacks and bright whites.",
             set: .snapseedBW, apply: lut("snap_bw_contrast", strength: 100)),
        Look(id: "snap_bw_bright", name: "B&W Bright", detail: "Snapseed Black & White Bright: luminous high-key monochrome with open shadows.",
             set: .snapseedBW, apply: lut("snap_bw_bright", strength: 100)),
        Look(id: "snap_bw_dark", name: "B&W Dark", detail: "Snapseed Black & White Dark: moody low-key monochrome with rich shadow weight.",
             set: .snapseedBW, apply: lut("snap_bw_dark", strength: 100)),
        Look(id: "snap_bw_film", name: "B&W Film", detail: "Snapseed Black & White Film: punchy darkroom contrast with classic 400-speed grain.",
             set: .snapseedBW, apply: lut("snap_bw_film", strength: 100) { $0.grain = 65 }),
        Look(id: "snap_bw_darken_sky", name: "B&W Darken Sky", detail: "Snapseed Black & White Darken Sky: built-in red-filter response that turns blue skies dramatic dark.",
             set: .snapseedBW, apply: lut("snap_bw_darken_sky", strength: 100) { $0.grain = 35 }),
        // Matched to the owner's roll of consumer 200 film, lab-scanned (2026-12-08): no RAWs,
        // so it was fitted to the scans' own statistics (scripts/roll-match.py). The rest of
        // its set are variations designed over it (2026-12-09).
        Look(id: "golden200", name: "Golden 200", detail: "Consumer daylight negative, lab-scanned: golden skin and hot yellows, colour that lives in the mid-tones and fades to cream in the highlights, pale cyan skies, open olive shadows and a top end that never clips.",
             set: .golden, apply: film("golden200") { $0.vignette = 10 }),
        Look(id: "goldenneutral", name: "Golden Neutral", detail: "Golden 200 on a neutral lab scanner: flatter, more highlight detail, less olive in the shadows, truer reds and greens.",
             set: .golden, apply: film("goldenneutral") { $0.vignette = 10 }),
        Look(id: "goldenover", name: "Golden +2", detail: "Golden 200 shot two stops over: airy and pastel, open shadows, soft cream highlights, finer grain.",
             set: .golden, apply: film("goldenover") { $0.vignette = 8 }),
        Look(id: "goldenpush", name: "Golden Pushed", detail: "Golden 200 a stop under, pushed a stop: more contrast, thin green-cyan shadows, punchy mid-tones, more grain.",
             set: .golden, apply: film("goldenpush") { $0.vignette = 14 }),
        Look(id: "golden400", name: "Golden 400", detail: "Golden 200's 400-speed sibling: a longer top end, less gold, bluer skies, strong reds and more grain.",
             set: .golden, apply: film("golden400") { $0.vignette = 10 }),
        Look(id: "threestrip", name: "Three-Strip", detail: "Dye-transfer Technicolor: high key, pure dense primaries, rosy skin, warm light and solid blacks.",
             set: .movie, apply: film("threestrip") { $0.vignette = 10 }),
        Look(id: "blockbuster", name: "Blockbuster", detail: "Teal and orange done like a colorist: skin locked and warmed, greens and skies turned teal, purples muted, blacks kept clean.",
             set: .movie, apply: film("blockbuster") { $0.vignette = 18; $0.structure = 10 }),
        Look(id: "night800", name: "Night 800", detail: "Tungsten 800 after dark: cyan shadows under amber light, a red glow around every light, pushed contrast and grain.",
             set: .movie, apply: film("night800") { $0.vignette = 22 }),
        Look(id: "bleachbypass", name: "Bleach Bypass", detail: "Silver left in the print: drained color, hard contrast, inky blacks and gritty grain.",
             set: .movie, apply: film("bleachbypass") { $0.structure = 20; $0.vignette = 12 }),
        // Grades: the first cinematic pass (PR #35), kept to compare against the two sets
        // above. Same ids, tunings and extras as it shipped, so its photos and saved
        // choices keep meaning the same look; only its Slide and Bleach Bypass are renamed
        // (Slide 70s, Bleach Grit) next to the new ones (classicslide, bleachbypass). Its
        // Desert, Pastel, Amber Haze and Sodium are retired (`Look.retired`).
        // Never reuse an id for a different look.
        Look(id: "neon", name: "Neon Night", detail: "Neon-lit romance: saturated reds against green shadows, crushed blacks and a strong red glow around lights.",
             set: .grades, apply: film("neon") { $0.vignette = 26 }),
        Look(id: "slide", name: "Slide 70s", detail: "Seventies slide film: rich reds, deep blue skies, dense blacks, warm light and hard contrast.",
             set: .grades, apply: film("slide") { $0.vignette = 12 }),
        Look(id: "bleach", name: "Bleach Grit", detail: "Silver left in the print: hard contrast, drained color, metallic highlights and gritty grain.",
             set: .grades, apply: film("bleach") { $0.structure = 20; $0.vignette = 12 }),
    ]

    /// Looks that are no longer offered, by id: their names, so a photo made with one can
    /// still say which look it has, and the look a saved camera choice moves to (nil =
    /// Original). Their photos render exactly as before (pinned tuning or
    /// `FilmStock.Legacy`); only the camera's choice and the pickers move on.
    static let retired: [String: (name: String, successor: String?)] = [
        printID: ("Print", "phromagraph"),
        "natural": ("Natural", nil), "warm400": ("Warm 400", nil), "portrait": ("Skin", "portrait400"),
        "cool": ("Cool Air", "evergreen"), "cine": ("Cine", "blockbuster"), "chrome": ("Chrome", "classicslide"),
        "faded": ("Faded", nil), "mono400": ("Mono 400", "noir"), "silver": ("Silver", "noir"),
        // PR #35's softer Grades (2026-11-24, the owner: "remove desert through sodium looks").
        // Their stocks stay generated, out of `FilmStock.all` (`FilmStock.retiredStocks`).
        "desert": ("Desert", "portrait400"), "pastel": ("Pastel", "portrait400"),
        "amber": ("Amber Haze", nil), "sodium": ("Sodium", "night800"),
    ]

    static let printID = "print"

    /// Print, the first film look: a cinema negative printed to print film (FilmModel.swift),
    /// retired from the pickers (2026-11-24, the owner: "remove print as a main mode and as a
    /// look") since Phromagraph is the same rendering fitted to Chromagraph. Photos made
    /// with it render from their pinned tuning and are still called Print. This builds the
    /// recipe picking it did (tests, and edits that need a Print recipe); `FilmStock.printLook`
    /// stays the default stock and the base of the others.
    static let printLook = Look(id: printID, name: "Print", detail: "Film from the sensor: a cinema negative printed to print film. Dense blacks, soft highlights, warm-over-cool color, halation and fine grain. Shoots RAW.",
                                capturesRAW: true) { r in
        // Pin Print's tuning as it is right now (see FilmRecipe.tuning).
        r.film = FilmRecipe(stock: FilmStock.printLook.id, tuning: FilmStock.printLook,
                            engine: FilmRecipe.currentEngine)
        r.rawFilmExposure = nil   // settled per photo, by its RAW type
        r.grain = FilmRecipe.defaultGrain
    }

    /// A default grade on a look that's no longer offered, moved on like the camera's
    /// choice: its successor as designed, or nil (no default grade: new shots start from
    /// the look as designed). A current look, or none, comes back unchanged.
    static func movingOffRetired(_ grade: EditRecipe) -> EditRecipe? {
        guard let id = grade.look, id != "none", named(id) == nil else { return grade }
        guard let next = retired[id]?.successor.flatMap({ named($0) }) else { return nil }
        return grade.withLook(next).asDefaultGrade
    }

    /// The name to show for a recipe's look id, retired looks included (nil = no look).
    static func displayName(_ id: String?) -> String? {
        guard let id else { return nil }
        return named(id)?.name ?? retired[id]?.name
    }
}

/// The crop tool's aspect presets, as Photos offers them (plus 2.39 scope for
/// cinematographers). Only the editor holds the choice; nothing stores it.
enum CropAspect: String, CaseIterable, Identifiable {
    case free, original, square, sixteenNine, tenEight, sevenFive, fourThree, fiveThree, threeTwo, scope
    var id: String { rawValue }
    var label: String {
        switch self {
        case .free: "Freeform"
        case .original: "Original"
        case .square: "Square"
        case .sixteenNine: "16:9"
        case .tenEight: "10:8"
        case .sevenFive: "7:5"
        case .fourThree: "4:3"
        case .fiveThree: "5:3"
        case .threeTwo: "3:2"
        case .scope: "2.39"
        }
    }
    /// Has a portrait and a landscape way round.
    var hasOrientation: Bool { self != .free && self != .square }
    /// width / height of the box, nil for Freeform. `imageAspect` is the photo's own
    /// (Original); `portrait` turns the ratio upright.
    func ratio(imageAspect: CGFloat, portrait: Bool) -> CGFloat? {
        let landscape: CGFloat
        switch self {
        case .free: return nil
        case .original: landscape = max(imageAspect, 1 / max(imageAspect, 0.0001))
        case .square: return 1
        case .sixteenNine: landscape = 16.0 / 9.0
        case .tenEight: landscape = 10.0 / 8.0
        case .sevenFive: landscape = 7.0 / 5.0
        case .fourThree: landscape = 4.0 / 3.0
        case .fiveThree: landscape = 5.0 / 3.0
        case .threeTwo: landscape = 3.0 / 2.0
        case .scope: landscape = 2.39
        }
        return portrait ? 1 / landscape : landscape
    }
}

extension FilmStock {
    /// The tuning an edit renders with (nil = not a film look): its pinned tuning, or, for
    /// edits saved before tunings were pinned, the exact one it was made with. The stocks
    /// changed exactly once in that time (Print's grain, 0.012 → 0.008 in #20):
    /// - a stock id (the film-stock filters, #15+) → the stocks as shipped from #15/#20;
    /// - no stock id: Print, which never stored one. #9's Print set 15% luminance noise
    ///   reduction (kept in the recipe); from #20 the baker floors it at 50. So under 50 →
    ///   Print as shipped in #9, otherwise Print as shipped from #20.
    static func resolved(for recipe: EditRecipe) -> FilmStock? {
        guard let film = recipe.film else { return nil }
        if let pinned = film.tuning { return pinned }
        if let id = film.stock { return Legacy.v2[id] ?? namedOrRetired(id) }
        return recipe.rawNoiseReduction < EditRecipe.filmMinimumNoiseReduction
            ? Legacy.printV1 : (Legacy.v2[printLook.id] ?? printLook)
    }

    /// The stock for an id, including retired looks' stocks as they last shipped (generated
    /// in `retiredStocks`, or the frozen history for the looks retired before pinning). For
    /// filling gaps in an older pinned tuning, never for picking.
    static func namedOrRetired(_ id: String?) -> FilmStock {
        if let id, all[id] == nil, let retired = retiredStocks[id] ?? Legacy.v2[id] { return retired }
        return named(id)
    }
}

// FilmModel.swift stays Foundation-only (parity compiles it alone), so the recipe →
// controls glue lives here.
extension FilmControls {
    /// These controls with the Film tool's settings from a photo's film recipe.
    func withFilmTool(_ f: FilmRecipe?) -> FilmControls {
        guard let f else { return self }
        var c = self
        (c.printerR, c.printerG, c.printerB) = FilmControls.printerLights(warm: (f.printerWarm ?? 0) / 100,
                                                                          magenta: (f.printerMagenta ?? 0) / 100)
        c.push = (f.push ?? 0) / 50
        c.flash = 0.08 * (f.flash ?? 0) / 100
        c.silver = (f.silver ?? 0) / 100
        return c
    }
}
