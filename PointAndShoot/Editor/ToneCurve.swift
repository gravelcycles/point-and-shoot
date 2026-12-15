import CoreGraphics
import Foundation

/// A single control point on a Lightroom-style tone curve, in normalized 0…1 coordinates
/// (`x` = input brightness, `y` = output brightness, both sRGB-encoded).
struct CurvePoint: Codable, Equatable, Hashable {
    var x: Double
    var y: Double

    static let zero = CurvePoint(x: 0, y: 0)
    static let one = CurvePoint(x: 1, y: 1)
}

/// Which channel the interactive tone curve edits.
enum ToneCurveChannel: String, CaseIterable, Identifiable {
    case rgb, red, green, blue
    var id: String { rawValue }

    var label: String {
        switch self {
        case .rgb: "RGB"
        case .red: "R"
        case .green: "G"
        case .blue: "B"
        }
    }
}

/// Pure Fritsch–Carlson monotone cubic Hermite spline and point-list editing for the
/// Lightroom-style tone curve. Kept Foundation-only so unit tests can exercise it directly.
enum ToneCurveMath {
    static let defaultPoints: [CurvePoint] = [.zero, .one]
    /// Minimum horizontal gap between neighbouring control points so segments never fold.
    static let minSpacing: Double = 0.02
    /// Cap on interior points (endpoints + up to 14 interior points, matching Lightroom's feel).
    static let maxPoints = 16

    /// True when the curve does nothing (nil, fewer than 2 points, or the identity endpoints).
    static func isIdentity(_ points: [CurvePoint]?) -> Bool {
        guard let pts = points, pts.count >= 2 else { return true }
        guard pts.count == 2 else { return false }
        return abs(pts[0].x) < 1e-4 && abs(pts[0].y) < 1e-4
            && abs(pts[1].x - 1) < 1e-4 && abs(pts[1].y - 1) < 1e-4
    }

    /// Cleans a point list: clamped to 0…1, sorted by `x`, with strictly increasing `x`.
    static func normalized(_ raw: [CurvePoint]) -> [CurvePoint] {
        guard raw.count >= 2 else { return defaultPoints }
        let sorted = raw
            .map { CurvePoint(x: min(max($0.x, 0), 1), y: min(max($0.y, 0), 1)) }
            .sorted { $0.x < $1.x }
        var out: [CurvePoint] = []
        out.reserveCapacity(sorted.count)
        for p in sorted {
            if let last = out.last, p.x - last.x < 1e-4 {
                out[out.count - 1].y = p.y
            } else {
                out.append(p)
            }
        }
        return out.count >= 2 ? out : defaultPoints
    }

    /// Precomputed Fritsch–Carlson tangents for fast repeated evaluation.
    struct Spline {
        let points: [CurvePoint]
        let tangents: [Double]

        init(points raw: [CurvePoint]) {
            let pts = ToneCurveMath.normalized(raw)
            self.points = pts
            let n = pts.count
            if n == 2 {
                let dx = max(pts[1].x - pts[0].x, 1e-6)
                let m = (pts[1].y - pts[0].y) / dx
                self.tangents = [m, m]
                return
            }

            // Secant slopes between consecutive points.
            var d = [Double](repeating: 0, count: n - 1)
            for i in 0..<(n - 1) {
                let dx = max(pts[i + 1].x - pts[i].x, 1e-6)
                d[i] = (pts[i + 1].y - pts[i].y) / dx
            }

            // Initial tangents: average of adjacent secants, zeroed at local extrema.
            var m = [Double](repeating: 0, count: n)
            m[0] = d[0]
            m[n - 1] = d[n - 2]
            for i in 1..<(n - 1) {
                if d[i - 1] * d[i] <= 0 {
                    m[i] = 0
                } else {
                    m[i] = (d[i - 1] + d[i]) * 0.5
                }
            }

            // Fritsch–Carlson monotonicity constraint: keep α² + β² ≤ 9 so segments never
            // overshoot past neighbouring control points (the same feel as Lightroom's curve).
            for i in 0..<(n - 1) {
                if abs(d[i]) < 1e-9 {
                    m[i] = 0
                    m[i + 1] = 0
                } else {
                    let alpha = m[i] / d[i]
                    let beta = m[i + 1] / d[i]
                    let mag = alpha * alpha + beta * beta
                    if mag > 9 {
                        let tau = 3.0 / mag.squareRoot()
                        m[i] = tau * alpha * d[i]
                        m[i + 1] = tau * beta * d[i]
                    }
                }
            }
            self.tangents = m
        }

        func evaluate(_ x: Double) -> Double {
            guard let first = points.first, let last = points.last else { return min(max(x, 0), 1) }
            if x <= first.x { return min(max(first.y, 0), 1) }
            if x >= last.x { return min(max(last.y, 0), 1) }

            // Binary search for segment [lo, lo + 1] containing x.
            var lo = 0
            var hi = points.count - 1
            while hi - lo > 1 {
                let mid = (lo + hi) >> 1
                if points[mid].x <= x { lo = mid } else { hi = mid }
            }

            let p0 = points[lo], p1 = points[lo + 1]
            let h = max(p1.x - p0.x, 1e-6)
            let t = (x - p0.x) / h
            let t2 = t * t
            let t3 = t2 * t
            let h00 = 2 * t3 - 3 * t2 + 1
            let h10 = t3 - 2 * t2 + t
            let h01 = -2 * t3 + 3 * t2
            let h11 = t3 - t2
            let y = h00 * p0.y + h10 * h * tangents[lo] + h01 * p1.y + h11 * h * tangents[lo + 1]
            return min(max(y, 0), 1)
        }
    }

    /// Evaluates the curve at `x` (0…1).
    static func evaluate(_ x: Double, points: [CurvePoint]?) -> Double {
        guard !isIdentity(points), let points else { return min(max(x, 0), 1) }
        return Spline(points: points).evaluate(x)
    }

    /// Samples the curve at `count` evenly spaced points across 0…1.
    static func table(points: [CurvePoint]?, count: Int) -> [Double] {
        guard count > 1 else { return [0] }
        let step = 1.0 / Double(count - 1)
        guard !isIdentity(points), let points else {
            return (0..<count).map { Double($0) * step }
        }
        let spline = Spline(points: points)
        return (0..<count).map { spline.evaluate(Double($0) * step) }
    }

    /// Inserts a new control point (clamped away from existing points' `x` by `minSpacing`)
    /// and returns the updated array and its index. If the curve is already at `maxPoints`
    /// or there is no room, returns the nearest existing point's index.
    static func insert(_ point: CurvePoint, into current: [CurvePoint]) -> (points: [CurvePoint], index: Int) {
        var pts = normalized(current)
        let clampedY = min(max(point.y, 0), 1)
        let clampedX = min(max(point.x, 0), 1)

        // If very close horizontally to an existing point, select/move it rather than crowding.
        if let existing = pts.enumerated().min(by: { abs($0.element.x - clampedX) < abs($1.element.x - clampedX) }),
           abs(existing.element.x - clampedX) < minSpacing {
            return (pts, existing.offset)
        }
        guard pts.count < maxPoints else {
            let nearest = pts.enumerated().min(by: { abs($0.element.x - clampedX) < abs($1.element.x - clampedX) })?.offset ?? 0
            return (pts, nearest)
        }
        let insertIdx = pts.firstIndex(where: { $0.x > clampedX }) ?? pts.count
        // Only insert interior points (endpoints always stay index 0 and count - 1).
        if insertIdx == 0 {
            pts[0] = CurvePoint(x: clampedX, y: clampedY)
            return (pts, 0)
        }
        if insertIdx == pts.count {
            pts[pts.count - 1] = CurvePoint(x: clampedX, y: clampedY)
            return (pts, pts.count - 1)
        }
        let lo = pts[insertIdx - 1].x + minSpacing
        let hi = pts[insertIdx].x - minSpacing
        guard lo <= hi else {
            let nearest = abs(pts[insertIdx - 1].x - clampedX) < abs(pts[insertIdx].x - clampedX) ? insertIdx - 1 : insertIdx
            return (pts, nearest)
        }
        let x = min(max(clampedX, lo), hi)
        pts.insert(CurvePoint(x: x, y: clampedY), at: insertIdx)
        return (pts, insertIdx)
    }

    /// Moves point at `index` toward `target`, keeping strict `x` order against neighbours.
    /// Endpoints can move along both axes (vertical = fade/cap, horizontal = black/white clip).
    static func move(at index: Int, to target: CurvePoint, in current: [CurvePoint]) -> [CurvePoint] {
        var pts = normalized(current)
        guard pts.indices.contains(index) else { return pts }
        let y = min(max(target.y, 0), 1)
        let lo: Double = index == 0 ? 0 : pts[index - 1].x + minSpacing
        let hi: Double = index == pts.count - 1 ? 1 : pts[index + 1].x - minSpacing
        let x = min(max(target.x, lo), hi)
        pts[index] = CurvePoint(x: x, y: y)
        return pts
    }

    /// Removes an interior point, or resets an endpoint back to `(0, 0)` / `(1, 1)`.
    static func removeOrReset(at index: Int, in current: [CurvePoint]) -> [CurvePoint] {
        var pts = normalized(current)
        guard pts.indices.contains(index) else { return pts }
        if index == 0 {
            pts[0] = .zero
        } else if index == pts.count - 1 {
            pts[pts.count - 1] = .one
        } else {
            pts.remove(at: index)
        }
        return pts
    }
}
