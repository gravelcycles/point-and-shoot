import Foundation

/// Spots a subject closer than the lens can focus: autofocus runs the lens to its nearest
/// position (lens position 0) and rests there. Apple's Camera then quietly switches from the
/// telephoto to the main camera cropped to the same framing; here the camera offers that
/// switch, since the crop has less detail. Pure, so the thresholds are unit-tested.
struct NearFocusWatch {
    /// At or below this, the lens is at its nearest.
    static let nearest: Float = 0.03
    /// The lens has to come back past this before it counts as away (no flicker in between).
    static let away: Float = 0.1
    /// How long autofocus rests at its nearest before the subject counts as too close
    /// (continuous autofocus passes through it while hunting).
    static let dwell: TimeInterval = 0.6

    private(set) var since: Date?
    private(set) var tooClose = false

    enum Event: Equatable {
        /// Autofocus just reached the lens's nearest point (worth one log line).
        case reachedNearest
        /// It has rested there for `dwell`: the subject is closer than this lens focuses.
        case tooClose
        /// The lens focused farther again, or stopped being watched.
        case cleared
    }

    /// One autofocus reading. `lensPosition` is nil while there's nothing to watch (manual
    /// focus, switching lenses).
    mutating func update(lensPosition: Float?, now: Date) -> Event? {
        guard let p = lensPosition, p < Self.away else {
            let wasTooClose = tooClose
            since = nil
            tooClose = false
            return wasTooClose ? .cleared : nil
        }
        guard let start = since else {
            guard p <= Self.nearest else { return nil }
            since = now
            return .reachedNearest
        }
        if !tooClose, now.timeIntervalSince(start) >= Self.dwell {
            tooClose = true
            return .tooClose
        }
        return nil
    }
}
