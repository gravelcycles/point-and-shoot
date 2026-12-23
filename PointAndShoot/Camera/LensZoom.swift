import CoreGraphics
import Foundation

/// Lens labels as zoom relative to the main camera, like the built-in Camera app: the
/// ultra wide is 0.5, the main lens 1×, its 2× crop or a 2× telephoto 2, then 2.5, 3, 5.
/// Pure, so the rounding is unit-tested.
enum LensZoom {
    /// The numbers iPhone lenses are known by.
    static let marketing: [CGFloat] = [0.5, 1, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10]

    /// A lens's zoom relative to the main lens, from their 35 mm-equivalent focal lengths,
    /// snapped to the nearest marketing value when within 12% (13 / 26 mm → 0.5,
    /// 77 / 26 mm → 3, 120 / 24 mm → 5), otherwise to a tenth.
    static func relative(focalLength: Int, mainFocalLength: Int) -> CGFloat {
        guard focalLength > 0, mainFocalLength > 0 else { return 1 }
        let ratio = CGFloat(focalLength) / CGFloat(mainFocalLength)
        if let near = marketing.min(by: { abs(log($0 / ratio)) < abs(log($1 / ratio)) }),
           abs(near - ratio) / near < 0.12 {
            return near
        }
        return (ratio * 10).rounded() / 10
    }

    /// Tapping the chosen lens chip goes back to that lens's own zoom when a pinch moved
    /// it (1.5× on the 1× lens → 1×, 2.5 on the 2 → 2), like the Camera app. At the lens's
    /// own zoom already, the tap does nothing.
    static func tapResets(zoomFactor: CGFloat, lensZoom: CGFloat) -> Bool {
        abs(zoomFactor - lensZoom) > 0.01
    }

    /// Which lens a pinch to `zoom` (relative to the main lens) belongs on, given the lenses'
    /// own numbers (`lensZooms`, ascending) and the one in use: the longest lens at or below
    /// `zoom`. Going up waits until 3% past a lens's number, so a pinch resting right at 2×
    /// doesn't flip between the 1× crop and the telephoto; going down switches as soon as the
    /// lens in use can't zoom out that far. `maxSwitchZoom`, when set (after switching off a
    /// telephoto that couldn't focus close), keeps pinches from jumping back up to lenses
    /// above that zoom.
    static func lensIndex(for zoom: CGFloat, lensZooms: [CGFloat], current: Int,
                          maxSwitchZoom: CGFloat? = nil) -> Int {
        guard !lensZooms.isEmpty else { return 0 }
        let current = min(max(current, 0), lensZooms.count - 1)
        if zoom < lensZooms[current] - 0.001 {
            return lensZooms.lastIndex { $0 <= zoom + 0.001 } ?? 0
        }
        let up = lensZooms.lastIndex { z in
            z * 1.03 <= zoom && (maxSwitchZoom.map { z <= $0 } ?? true)
        } ?? current
        return max(up, current)
    }

    /// A pinch's zoom kept between the widest lens and 5× past the longest (at least 10×).
    static func clampPinch(_ zoom: CGFloat, lensZooms: [CGFloat]) -> CGFloat {
        let low = lensZooms.min() ?? 1
        let high = max(10, (lensZooms.max() ?? 1) * 5)
        return min(max(zoom, low), high)
    }

    /// "0.5", "1", "2.5", "1.4": no trailing zeros, one decimal at most.
    static func label(_ zoom: CGFloat) -> String {
        let tenths = (zoom * 10).rounded() / 10
        if tenths == tenths.rounded() { return String(Int(tenths)) }
        return String(format: "%.1f", Double(tenths))
    }
}
