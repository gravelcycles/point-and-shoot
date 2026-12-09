import Foundation

/// Stacked RAW's "Protect highlights" (Google HDR+'s approach): every frame of the stack is
/// underexposed by k stops, so bright things (a window, the sky) stay under the sensor's
/// clipping point, and the merge pays back the noise the darker frames cost. The DNG's
/// BaselineExposure is raised by k (`DNGPatcher.withBaselineExposure`), so every develop
/// brings the photo back to normal brightness, with the highlights intact underneath.
///
/// Pure rules, unit-tested; `CameraController.captureStack` applies them.
enum HighlightProtect {
    /// The setting (`CameraSettings.rawStackProtect`): Auto, or a fixed number of stops.
    static let auto = -1
    static let choices = [auto, 0, 1, 2, 3]
    static let maxStops = 3

    static func label(_ setting: Int) -> String {
        switch setting {
        case auto: "Auto"
        case ...0: "Off"
        default: "\(min(setting, maxStops))"
        }
    }

    /// Auto: stops from the live view's blown share (`LiveExposureStats.clipped`, the pre-look
    /// video frame with any channel ≥ 250/255). Conservative: the video's tone mapping hides
    /// highlights the RAW still clips, so these are a starting point for tuning on the phone
    /// (each choice is logged with its input).
    /// Below 0.1% → 0 (a stray specular), below 2% → 1, below 8% → 2, else 3.
    static let autoThresholds: [Double] = [0.001, 0.02, 0.08]

    static func autoStops(blown: Double) -> Int {
        autoThresholds.filter { blown >= $0 }.count
    }

    /// The stops a stacked press underexposes by: Auto's pick from the live view, or the fixed
    /// setting (clamped to 0…3).
    static func stops(setting: Int, blown: Double?) -> Int {
        setting == auto ? autoStops(blown: blown ?? 0) : min(max(setting, 0), maxStops)
    }

    /// Frames for a stack k stops under: darker frames need more of them to pay the noise
    /// back (at least 8 for 1 stop, 16 for 2 or more), never over 16. k = 0: as chosen.
    static func frames(chosen: Int, stops k: Int) -> Int {
        let n = RawStackFrames.clamp(chosen)
        switch k {
        case ...0: return n
        case 1: return min(max(n, 8), 16)
        default: return 16
        }
    }

    /// One frame's exposure k stops under the metered one: the shutter first (shorter is
    /// sharper), then the ISO once the shutter is at its limit, within the device's ranges.
    /// `achieved` is the stops actually taken off (less than k at the limits), which is what
    /// the DNG's baseline gets back.
    static func split(duration: Double, iso: Double, stops k: Double,
                      minDuration: Double, minISO: Double) -> (duration: Double, iso: Double, achieved: Double) {
        guard k > 0, duration > 0, iso > 0 else { return (duration, iso, 0) }
        let factor = pow(2, -k)
        let shutter = max(duration * factor, min(minDuration, duration))
        let rest = factor * duration / shutter          // ≤ 1: what the shutter couldn't take
        let gain = max(iso * rest, min(minISO, iso))
        let achieved = log2((duration * iso) / (shutter * gain))
        return (shutter, gain, max(0, (achieved * 100).rounded() / 100))
    }

    /// A Highlight Recovery for a protected stack whose film grade has none (settled at its
    /// first develop, `ShotRenderer.prepare`): 1 stop → 30, 2 → 50, 3 → 70.
    static func startingRecovery(stops k: Double) -> Double? {
        guard k > 0.05 else { return nil }
        return min(max((10 + 20 * k).rounded(), 30), 70)
    }

    /// "−2 EV" (or "−1.7 EV" when a limit cut it short), for the viewer's badge.
    static func badge(_ k: Double) -> String {
        let r = (k * 10).rounded() / 10
        return r == r.rounded() ? "−\(Int(r)) EV" : String(format: "−%.1f EV", r)
    }
}
