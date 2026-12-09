import AVFoundation

/// Every capture decision `CameraController.makePhotoSettings` makes, as a pure function of
/// the settings and what the hardware offers, so each combination can be unit-tested
/// without a camera. AVFoundation throws an uncatchable exception (an instant crash) on an
/// invalid `AVCapturePhotoSettings` combination, so these rules are load-bearing:
/// - Every photo is a RAW (ProRAW by default, Bayer when chosen); a processed photo only
///   where the lens offers no RAW it can shoot right now.
/// - Bayer RAW is never requested while zoomed (crashed on device, #18): ProRAW stands in.
/// - Bayer RAW always uses `.speed` and 12 MP dimensions.
/// - Bursts never use RAW or flash.
/// - With ProRAW on in the output only for Stacked RAW's comparison, Bayer-mode shots stay
///   Bayer: the RAW is always picked here, never inferred from what the output offers.
struct PhotoDecision: Equatable {
    enum RAW: Equatable { case none, bayer, proRAW }

    var raw: RAW = .bayer
    /// Format of a processed-only photo (no RAW available).
    var heif = true
    var prioritization: AVCapturePhotoOutput.QualityPrioritization = .speed
    var flash = false
    /// 12 MP-class dimensions instead of the sensor's maximum.
    var standardDimensions = true
    var fallbackNote: String?
    /// Frames to stack (Bayer RAW, one exposure, merged into one DNG); 0 = a single frame.
    var stackFrames = 0
    /// After the stack's frames, one ordinary ProRAW of the same moment, saved as its own
    /// shot to compare (`CameraSettings.stackComparesProRAW`; its settings: `comparison`).
    var compareProRAW = false
    /// Stops every stack frame is underexposed by (Protect highlights, `HighlightProtect`).
    var protectStops = 0
}

/// How many frames a stacked photo can merge.
enum RawStackFrames {
    static let choices = [4, 8, 16]
    static func clamp(_ n: Int) -> Int { min(max(n, 2), 16) }

    /// Splits `frames` into brackets of at most `max` (the photo output's bracket limit),
    /// as even as possible: 8 at 3 → 3, 3, 2 (a bracket of one only for an odd count at 2).
    static func brackets(frames: Int, max limit: Int) -> [Int] {
        guard limit >= 2, frames >= 2 else { return [] }
        let count = (frames + limit - 1) / limit
        let base = frames / count, extra = frames % count
        return (0..<count).map { $0 < extra ? base + 1 : base }
    }
}

enum PhotoPlanner {
    /// What the current lens and photo output can do.
    struct Capabilities: Equatable {
        var bayerRAW = true
        var proRAW = true
        var hevc = true
        var flash = true
        /// The device's videoZoomFactor is above 1 (pinch zoom or a cropped lens).
        var zoomed = false
        /// Frames one bracketed capture can hold (0: no bracketing on this lens/format).
        var bracketMax = 0
    }

    /// `protect`: the stops Protect highlights asks for (`HighlightProtect.stops`); a stack
    /// takes them, with more frames to pay the noise back (`HighlightProtect.frames`).
    static func decide(_ s: CameraSettings, burst: Bool, caps: Capabilities, protect: Int = 0) -> PhotoDecision {
        var d = PhotoDecision()
        d.heif = caps.hevc
        // Stacked RAW: identical Bayer frames in brackets. Bayer needs 1×; brackets refuse
        // flash; bursts never use RAW. Otherwise the usual rules below, with a note why.
        if s.rawStack && !burst {
            let flashWanted = caps.flash && s.flash != .off
            if caps.bayerRAW && !caps.zoomed && caps.bracketMax >= 2 && !flashWanted {
                d.raw = .bayer
                d.protectStops = min(max(protect, 0), HighlightProtect.maxStops)
                d.stackFrames = HighlightProtect.frames(chosen: s.rawStackFrames, stops: d.protectStops)
                d.prioritization = .speed
                d.standardDimensions = true
                d.flash = false
                d.compareProRAW = s.stackComparesProRAW && caps.proRAW
                return d
            }
            // No brackets while ProRAW is on in the output for the comparison: the ProRAW is
            // still the moment, so it's the shot (rather than one noisy Bayer frame).
            if s.stackComparesProRAW && caps.proRAW && caps.bayerRAW && !caps.zoomed && !flashWanted {
                d = comparison(s, caps: caps)
                d.fallbackNote = "No brackets with ProRAW on: saved the ProRAW only, not stacked"
                return d
            }
            let why = flashWanted ? "Flash is on" : caps.zoomed ? "Zoomed in (stacking needs 1×)"
                : !caps.bayerRAW ? "No Bayer RAW on this lens" : "This lens can't bracket"
            d.fallbackNote = "\(why): one frame, not stacked"
        }
        if burst {
            d.raw = .none
        } else if s.shootsProRAW && caps.proRAW {
            d.raw = .proRAW
        } else if caps.bayerRAW && !caps.zoomed {
            d.raw = .bayer
            if s.shootsProRAW { d.fallbackNote = d.fallbackNote ?? "No ProRAW on this lens, so this shot is Bayer RAW" }
        } else if caps.proRAW {
            d.raw = .proRAW
            d.fallbackNote = caps.zoomed ? "Zoomed in: Bayer RAW needs 1×, so this shot is ProRAW"
                                         : "No Bayer RAW on this lens, so this shot is ProRAW"
        } else {
            d.raw = .none
            d.fallbackNote = caps.bayerRAW
                ? "Zoomed in: this lens's RAW needs 1×, so this shot is \(caps.hevc ? "HEIF" : "JPEG")"
                : "No RAW on this lens, so this shot is \(caps.hevc ? "HEIF" : "JPEG")"
        }

        switch d.raw {
        case .bayer:
            // Bayer RAW can't go through multi-frame fusion; ask for the honest single frame.
            d.prioritization = .speed
            d.standardDimensions = true
        case .proRAW:
            d.prioritization = .quality
            d.standardDimensions = s.resolution == .standard
        case .none:
            d.prioritization = burst ? .speed : .balanced
            d.standardDimensions = burst || s.resolution == .standard
        }
        d.flash = !burst && caps.flash && s.flash != .off
        return d
    }

    /// The ProRAW a stacked press adds to compare: what an ordinary ProRAW shot asks for
    /// (`.quality`, the chosen resolution), never flash (a stack only runs without it).
    static func comparison(_ s: CameraSettings, caps: Capabilities) -> PhotoDecision {
        var d = PhotoDecision()
        d.heif = caps.hevc
        d.raw = .proRAW
        d.prioritization = .quality
        d.standardDimensions = s.resolution == .standard
        d.flash = false
        return d
    }
}
