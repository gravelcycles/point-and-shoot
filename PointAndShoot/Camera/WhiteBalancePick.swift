import Foundation

/// White balance from a tapped neutral (the WB dial's eyedropper): pure gain math.
///
/// The live frame already carries the camera's current white balance gains, and Apple's
/// processing keeps neutrals neutral, so a grey that reads (r, g, b) in linear light needs
/// red × g/r and blue × g/b on top of today's gains. The device gains go into the RAW too:
/// they're its As Shot white balance, so the pick follows the photo into the develop.
enum WhiteBalancePick {
    struct Gains: Equatable {
        var red: Float
        var green: Float
        var blue: Float
    }

    enum Problem: Equatable {
        /// Too dark to trust its colour.
        case tooDark
        /// A channel at white: its ratio is a lie.
        case blown
    }

    /// Why a sampled patch can't be used, if it can't (linear 0…1).
    static func problem(r: Double, g: Double, b: Double) -> Problem? {
        if max(r, g, b) >= 0.92 { return .blown }
        if 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.012 { return .tooDark }
        return nil
    }

    /// Today's gains corrected so the sample turns neutral, normalized so the smallest gain
    /// is 1 (AVFoundation's rule) and clamped to the device's maximum.
    static func corrected(_ current: Gains, r: Double, g: Double, b: Double, maxGain: Float) -> Gains {
        let floor = 1e-4
        var out = Gains(red: current.red * Float(g / max(r, floor)),
                        green: current.green,
                        blue: current.blue * Float(g / max(b, floor)))
        let smallest = min(out.red, out.green, out.blue)
        if smallest > 0 {
            out.red /= smallest
            out.green /= smallest
            out.blue /= smallest
        }
        func clamp(_ v: Float) -> Float { max(1, min(v, maxGain)) }
        return Gains(red: clamp(out.red), green: clamp(out.green), blue: clamp(out.blue))
    }

    /// How far from neutral a sample still is: the larger of |r/g − 1| and |b/g − 1|.
    static func residual(r: Double, g: Double, b: Double) -> Double {
        guard g > 0 else { return .infinity }
        return max(abs(r / g - 1), abs(b / g - 1))
    }

    /// Good enough: under this the pick stops refining.
    static let tolerance = 0.025
}
