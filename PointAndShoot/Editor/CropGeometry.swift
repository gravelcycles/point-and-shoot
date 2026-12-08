import Foundation

// The geometry behind the Photos-style crop tool, pure (Foundation only) so it's unit-tested:
// fitting the crop box to the canvas, mapping between the view, the straightened frame and
// the photo, clamping, aspect-locked resizing, pinch about a point, quarter turns and flips,
// and composing the viewer's zoom-to-crop with an existing crop.
//
// Coordinates (all y-down, like UIKit):
// - **frame**: the photo after quarter turns, flip and straighten (with the pipeline's
//   auto-fill scale), `EditPipeline.orient`'s output. `EditRecipe.crop` is normalized in it
//   (0…1, top-left origin). The straightened photo always covers the whole frame, so any
//   crop inside the unit square is valid.
// - **base**: the photo after quarter turns and flip, before straighten: what the crop tool
//   draws (the canvas rotates and scales it itself, so straightening never re-renders).
//   Normalized 0…1. Frame and base share their centre and size (aspect `A` = width/height).
// - **view**: points on the canvas. The frame is drawn as the rect `frame`; the crop box is
//   `frame.origin + crop × frame.size`.

/// The crop's part of a grade: the crop rect, straighten (degrees, clockwise), quarter turns
/// (clockwise) and the horizontal flip. Stored in `EditRecipe` exactly as before.
struct CropState: Equatable {
    var crop = CropGeometry.full
    var straighten: Double = 0
    var quarterTurns = 0
    var flipped = false

    static let original = CropState()

    var turns: Int { ((quarterTurns % 4) + 4) % 4 }
    /// Nothing differs from the full, upright, unflipped photo (Photos shows Reset otherwise).
    var isOriginal: Bool {
        turns == 0 && !flipped && abs(straighten) < 0.001 && CropGeometry.isFull(crop)
    }
}

/// A rotation or reflection by multiples of 90°: the 2×2 integer matrix [[a, b], [c, d]]
/// acting on (x, y) with y down, so `rotateCW` turns right into down.
struct QuarterMap: Equatable {
    var a: Int, b: Int, c: Int, d: Int

    static let identity = QuarterMap(a: 1, b: 0, c: 0, d: 1)
    /// 90° clockwise on screen (`CIImage.oriented(.right)`, one `quarterTurns` step).
    static let rotateCW = QuarterMap(a: 0, b: -1, c: 1, d: 0)
    static let rotateCCW = QuarterMap(a: 0, b: 1, c: -1, d: 0)
    /// Mirror left ↔ right (`.upMirrored`, `flipped`).
    static let mirror = QuarterMap(a: -1, b: 0, c: 0, d: 1)

    /// `other` applied after `self`.
    func then(_ o: QuarterMap) -> QuarterMap {
        QuarterMap(a: o.a * a + o.b * c, b: o.a * b + o.b * d,
                   c: o.c * a + o.d * c, d: o.c * b + o.d * d)
    }
    /// Orthogonal, so the inverse is the transpose.
    var inverse: QuarterMap { QuarterMap(a: a, b: c, c: b, d: d) }
    var det: Int { a * d - b * c }
    /// Width and height trade places (a quarter turn).
    var swapsAxes: Bool { a == 0 }
    /// As R(φ)·diag(det, 1): φ in degrees (−90, 0, 90 or 180), with R clockwise on screen.
    var angle: Double {
        // M·diag(det, 1) = R(φ) = [[cos, −sin], [sin, cos]].
        let ma = Double(a * det), mc = Double(c * det)
        return atan2(mc, ma) * 180 / .pi
    }
    func apply(_ p: CGPoint) -> CGPoint {
        CGPoint(x: CGFloat(a) * p.x + CGFloat(b) * p.y, y: CGFloat(c) * p.x + CGFloat(d) * p.y)
    }
    func apply(_ s: CGSize) -> CGSize {
        swapsAxes ? CGSize(width: s.height, height: s.width) : s
    }
}

/// Where the canvas draws the base image: its centre lands on `center`, rotated by `angle`
/// (radians, clockwise on screen), `sx`/`sy` view points per unit of the base's height
/// (negative `sx` mirrors). The canvas's affine transform is built from this.
struct CropPlacement: Equatable {
    var center: CGPoint
    var angle: Double
    var sx: CGFloat
    var sy: CGFloat

    /// A base-normalized point (0…1, top-left origin) in view points, for a base of `aspect`.
    func map(_ p: CGPoint, aspect: CGFloat) -> CGPoint {
        let x = (p.x - 0.5) * aspect * sx, y = (p.y - 0.5) * sy
        let c = CGFloat(cos(angle)), s = CGFloat(sin(angle))
        return CGPoint(x: center.x + x * c - y * s, y: center.y + x * s + y * c)
    }

    static func lerp(_ a: CropPlacement, _ b: CropPlacement, _ t: CGFloat) -> CropPlacement {
        CropPlacement(center: CropGeometry.lerp(a.center, b.center, t),
                      angle: a.angle + (b.angle - a.angle) * Double(t),
                      sx: a.sx + (b.sx - a.sx) * t, sy: a.sy + (b.sy - a.sy) * t)
    }
}

/// The crop box on screen: four corners (top left, top right, bottom right, bottom left).
/// A rect at rest; any quadrilateral while a quarter turn or flip animates.
struct CropQuad: Equatable {
    var points: [CGPoint]

    init(points: [CGPoint]) { self.points = points }
    init(rect r: CGRect) {
        points = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                  CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
    }

    var boundingRect: CGRect {
        let xs = points.map(\.x), ys = points.map(\.y)
        guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return .zero }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// An upright rect (within a hair), so it gets handles and a grid.
    var isAxisAligned: Bool {
        guard points.count == 4 else { return false }
        let r = boundingRect
        return CropQuad(rect: r).points.allSatisfy { p in points.contains { abs($0.x - p.x) < 0.5 && abs($0.y - p.y) < 0.5 } }
    }

    static func lerp(_ a: CropQuad, _ b: CropQuad, _ t: CGFloat) -> CropQuad {
        CropQuad(points: zip(a.points, b.points).map { CropGeometry.lerp($0, $1, t) })
    }
}

/// Where a crop drag grabbed the box: a corner or a whole edge.
enum CropHandle: String, CaseIterable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    var movesLeft: Bool { self == .topLeft || self == .left || self == .bottomLeft }
    var movesRight: Bool { self == .topRight || self == .right || self == .bottomRight }
    var movesTop: Bool { self == .topLeft || self == .top || self == .topRight }
    var movesBottom: Bool { self == .bottomLeft || self == .bottom || self == .bottomRight }
    var isCorner: Bool { (movesLeft || movesRight) && (movesTop || movesBottom) }

    var name: String {
        switch self {
        case .topLeft: "Top left corner"
        case .top: "Top edge"
        case .topRight: "Top right corner"
        case .right: "Right edge"
        case .bottomRight: "Bottom right corner"
        case .bottom: "Bottom edge"
        case .bottomLeft: "Bottom left corner"
        case .left: "Left edge"
        }
    }
}

enum CropGeometry {
    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)

    static func isFull(_ r: CGRect, tolerance: CGFloat = 1e-4) -> Bool {
        abs(r.minX) < tolerance && abs(r.minY) < tolerance
            && abs(r.width - 1) < tolerance && abs(r.height - 1) < tolerance
    }

    static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
    static func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        CGPoint(x: lerp(a.x, b.x, t), y: lerp(a.y, b.y, t))
    }
    static func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: lerp(a.minX, b.minX, t), y: lerp(a.minY, b.minY, t),
               width: lerp(a.width, b.width, t), height: lerp(a.height, b.height, t))
    }

    // MARK: Canvas

    /// Where an image of aspect `aspect` (w/h) lands when aspect-fit into `area`.
    static func aspectFit(_ aspect: CGFloat, in area: CGRect) -> CGRect {
        guard aspect > 0, area.width > 0, area.height > 0 else { return area }
        var w = area.width, h = area.width / aspect
        if h > area.height { h = area.height; w = h * aspect }
        return CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h)
    }

    /// The crop's shape on screen (w/h) for a frame of aspect `aspect`.
    static func pixelAspect(of crop: CGRect, aspect: CGFloat) -> CGFloat {
        crop.height > 0 ? crop.width * aspect / crop.height : 1
    }

    /// The crop box in view points, for the frame drawn at `frame`.
    static func box(crop c: CGRect, frame f: CGRect) -> CGRect {
        CGRect(x: f.minX + c.minX * f.width, y: f.minY + c.minY * f.height,
               width: c.width * f.width, height: c.height * f.height)
    }

    /// The frame that puts crop `c` exactly in `box`.
    static func frame(box b: CGRect, crop c: CGRect) -> CGRect {
        guard c.width > 0, c.height > 0 else { return b }
        let w = b.width / c.width, h = b.height / c.height
        return CGRect(x: b.minX - c.minX * w, y: b.minY - c.minY * h, width: w, height: h)
    }

    /// The crop that `box` covers of the frame drawn at `frame`.
    static func crop(box b: CGRect, frame f: CGRect) -> CGRect {
        guard f.width > 0, f.height > 0 else { return full }
        return CGRect(x: (b.minX - f.minX) / f.width, y: (b.minY - f.minY) / f.height,
                      width: b.width / f.width, height: b.height / f.height)
    }

    /// Photos' resting state: the frame placed so the crop box sits centred in `area` (the
    /// canvas less its margins), as large as it fits.
    static func fittedFrame(crop c: CGRect, aspect: CGFloat, in area: CGRect) -> CGRect {
        frame(box: aspectFit(pixelAspect(of: c, aspect: aspect), in: area), crop: c)
    }

    /// A view point as frame-normalized coordinates, and back.
    static func framePoint(fromView p: CGPoint, frame f: CGRect) -> CGPoint {
        CGPoint(x: (p.x - f.minX) / max(f.width, 1e-9), y: (p.y - f.minY) / max(f.height, 1e-9))
    }
    static func viewPoint(fromFrame p: CGPoint, frame f: CGRect) -> CGPoint {
        CGPoint(x: f.minX + p.x * f.width, y: f.minY + p.y * f.height)
    }

    // MARK: Straighten

    /// The pipeline's auto-fill: how much a frame of `aspect` grows when rotated by
    /// `degrees` so no empty corner shows (`EditPipeline.orient`).
    static func fillScale(degrees: Double, aspect: CGFloat) -> CGFloat {
        let a = CGFloat(abs(degrees) * .pi / 180)
        let w = aspect, h: CGFloat = 1
        return max((w * cos(a) + h * sin(a)) / w, (w * sin(a) + h * cos(a)) / h)
    }

    /// The canvas placement that draws the base so the frame lands on `frame`.
    static func placement(frame f: CGRect, straighten: Double, aspect: CGFloat) -> CropPlacement {
        let s = fillScale(degrees: straighten, aspect: aspect) * f.height
        return CropPlacement(center: CGPoint(x: f.midX, y: f.midY), angle: straighten * .pi / 180, sx: s, sy: s)
    }

    /// A frame-normalized point as a base-normalized one (undoing straighten and its fill).
    static func basePoint(fromFrame p: CGPoint, straighten: Double, aspect: CGFloat) -> CGPoint {
        let s = fillScale(degrees: straighten, aspect: aspect)
        let x = (p.x - 0.5) * aspect / s, y = (p.y - 0.5) / s
        let t = -straighten * .pi / 180
        let c = CGFloat(cos(t)), sn = CGFloat(sin(t))
        return CGPoint(x: (x * c - y * sn) / aspect + 0.5, y: x * sn + y * c + 0.5)
    }

    /// Straighten `from` → `to` with the box held still on screen: the photo turns (and
    /// grows by the fill) about the box's centre, like Photos. The pipeline turns about the
    /// frame's centre, so the crop's centre moves to the same piece of photo; its size in
    /// the frame stays (the photo zooms in under it), then it's kept inside the frame.
    static func straightened(_ c: CGRect, from t0: Double, to t1: Double, aspect: CGFloat) -> CGRect {
        let k = fillScale(degrees: t1, aspect: aspect) / fillScale(degrees: t0, aspect: aspect)
        let px = (c.midX - 0.5) * aspect, py = c.midY - 0.5
        let a = (t1 - t0) * .pi / 180
        let co = CGFloat(cos(a)), si = CGFloat(sin(a))
        let qx = (px * co - py * si) * k, qy = (px * si + py * co) * k
        let mid = CGPoint(x: qx / aspect + 0.5, y: qy + 0.5)
        return clamped(CGRect(x: mid.x - c.width / 2, y: mid.y - c.height / 2, width: c.width, height: c.height))
    }

    // MARK: Quarter turns and flips

    /// Upright photo → base: turned by `quarterTurns` (clockwise), then mirrored.
    static func baseMap(_ s: CropState) -> QuarterMap {
        var m = QuarterMap.identity
        for _ in 0..<s.turns { m = m.then(.rotateCW) }
        return s.flipped ? m.then(.mirror) : m
    }

    /// How a point of `from`'s base moves to `to`'s base (centred coordinates).
    static func mapping(from s0: CropState, to s1: CropState) -> QuarterMap {
        baseMap(s0).inverse.then(baseMap(s1))
    }

    /// A frame-normalized rect carried through `m` (a frame of `aspect`): the rect the same
    /// piece of photo occupies after the turn or flip.
    static func transform(crop c: CGRect, by m: QuarterMap, aspect: CGFloat) -> CGRect {
        let size0 = CGSize(width: aspect, height: 1)
        let size1 = m.apply(size0)
        let corners = CropQuad(rect: c).points.map { p -> CGPoint in
            let q = m.apply(CGPoint(x: (p.x - 0.5) * size0.width, y: (p.y - 0.5) * size0.height))
            return CGPoint(x: q.x / size1.width + 0.5, y: q.y / size1.height + 0.5)
        }
        return CropQuad(points: corners).boundingRect
    }

    /// Photos' rotate button: the whole picture (crop and tilt included) a quarter turn
    /// counter-clockwise. Mirrored photos turn the other way in their own stored turns.
    static func rotatedCounterClockwise(_ s: CropState, aspect: CGFloat) -> CropState {
        var r = s
        r.quarterTurns = (((s.flipped ? s.turns + 1 : s.turns - 1) % 4) + 4) % 4
        r.crop = clamped(transform(crop: s.crop, by: .rotateCCW, aspect: aspect))
        return r
    }

    /// Photos' flip: the whole picture mirrored left ↔ right, so its tilt mirrors too.
    static func flippedHorizontally(_ s: CropState, aspect: CGFloat) -> CropState {
        var r = s
        r.flipped.toggle()
        r.straighten = s.straighten == 0 ? 0 : -s.straighten
        r.crop = clamped(transform(crop: s.crop, by: .mirror, aspect: aspect))
        return r
    }

    /// The base aspect after `m` (quarter turns trade width and height).
    static func aspect(_ aspect: CGFloat, after m: QuarterMap) -> CGFloat {
        m.swapsAxes ? 1 / aspect : aspect
    }

    /// The placement that draws the *old* base where `newPlacement` draws the new one, so a
    /// turn or flip can animate on the old image and swap to the new one invisibly.
    /// `m` carries the old base to the new; `oldAspect` is the old base's aspect.
    static func equivalentPlacement(_ p: CropPlacement, map m: QuarterMap, oldAspect: CGFloat) -> CropPlacement {
        // view = c + R(angle)·s·x_new, and x_new = m·x_old / h1 (the new base's height in old
        // units), with m = R(φ)·diag(det, 1) and sx = sy = s.
        let h1: CGFloat = m.swapsAxes ? oldAspect : 1
        let s = p.sy / h1
        return CropPlacement(center: p.center, angle: p.angle + m.angle * .pi / 180,
                             sx: s * CGFloat(m.det), sy: s)
    }

    /// The crop box of state `s` (frame aspect `aspect`) drawn through any placement of its base.
    static func quad(crop c: CGRect, straighten: Double, aspect: CGFloat, through p: CropPlacement) -> CropQuad {
        CropQuad(points: CropQuad(rect: c).points.map {
            p.map(basePoint(fromFrame: $0, straighten: straighten, aspect: aspect), aspect: aspect)
        })
    }

    /// A frame-normalized point of state `s` as a point of the upright, unrotated photo
    /// (normalized), for a photo of `originalAspect`. Tests check turns and flips against it.
    static func originalPoint(fromFrame p: CGPoint, state s: CropState, originalAspect: CGFloat) -> CGPoint {
        let m = baseMap(s)
        let a = aspect(originalAspect, after: m)
        let b = basePoint(fromFrame: p, straighten: s.straighten, aspect: a)
        let baseSize = CGSize(width: a, height: 1)
        let q = m.inverse.apply(CGPoint(x: (b.x - 0.5) * baseSize.width, y: (b.y - 0.5) * baseSize.height))
        let size = m.inverse.apply(baseSize)
        return CGPoint(x: q.x / size.width + 0.5, y: q.y / size.height + 0.5)
    }

    // MARK: Constraints

    /// `r` inside `bounds`: shrunk about its centre to fit (keeping its shape), then moved in.
    static func clamped(_ r: CGRect, within b: CGRect = full) -> CGRect {
        guard r.width > 0, r.height > 0 else { return b }
        // Inside already: exactly as it was (recomputing it would move it by a rounding
        // error, and a stored crop must never change just by being looked at).
        if r.minX >= b.minX, r.minY >= b.minY, r.maxX <= b.maxX, r.maxY <= b.maxY { return r }
        let k = min(1, b.width / r.width, b.height / r.height)
        var w = r.width * k, h = r.height * k
        // Floating point: never a hair over.
        w = min(w, b.width); h = min(h, b.height)
        let x = min(max(r.midX - w / 2, b.minX), b.maxX - w)
        let y = min(max(r.midY - h / 2, b.minY), b.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// The largest rect of normalized aspect `na` (normalized w / normalized h) inside `r`,
    /// centred on it: picking an aspect preset.
    static func centered(aspect na: CGFloat, in r: CGRect) -> CGRect {
        guard na > 0, r.width > 0, r.height > 0 else { return r }
        var w = r.width, h = r.width / na
        if h > r.height { h = r.height; w = h * na }
        return CGRect(x: r.midX - w / 2, y: r.midY - h / 2, width: w, height: h)
    }

    /// Dragging `handle` by (dx, dy) (frame-normalized) from `start`: the opposite corner or
    /// edge stays put, the box stays inside `bounds` and at least `minSize`, and with a
    /// normalized aspect `na` its shape is locked (a corner follows the finger's larger
    /// move; an edge resizes the other way about the box's centre line, like Photos).
    static func resize(_ start: CGRect, handle h: CropHandle, dx: CGFloat, dy: CGFloat,
                       aspect na: CGFloat?, bounds b: CGRect, minSize m: CGSize) -> CGRect {
        // Bounds must at least hold the start (it may be a hair outside after float math).
        let b = b.union(start)
        guard let na, na > 0 else {
            var x0 = start.minX, x1 = start.maxX, y0 = start.minY, y1 = start.maxY
            if h.movesLeft { x0 = min(max(start.minX + dx, b.minX), x1 - m.width) }
            if h.movesRight { x1 = max(min(start.maxX + dx, b.maxX), x0 + m.width) }
            if h.movesTop { y0 = min(max(start.minY + dy, b.minY), y1 - m.height) }
            if h.movesBottom { y1 = max(min(start.maxY + dy, b.maxY), y0 + m.height) }
            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }
        let minW = max(m.width, m.height * na)
        if h.isCorner {
            let ax = h.movesLeft ? start.maxX : start.minX
            let ay = h.movesTop ? start.maxY : start.minY
            let sx: CGFloat = h.movesLeft ? -1 : 1, sy: CGFloat = h.movesTop ? -1 : 1
            let px = (h.movesLeft ? start.minX : start.maxX) + dx
            let py = (h.movesTop ? start.minY : start.maxY) + dy
            var w = max((px - ax) * sx, 0), hh = max((py - ay) * sy, 0)
            if hh == 0 || w / hh > na { hh = w / na } else { w = hh * na }
            let maxW = sx > 0 ? b.maxX - ax : ax - b.minX
            let maxH = sy > 0 ? b.maxY - ay : ay - b.minY
            if w > maxW { w = maxW; hh = w / na }
            if hh > maxH { hh = maxH; w = hh * na }
            if w < minW { w = min(minW, maxW, maxH * na); hh = w / na }
            return CGRect(x: sx > 0 ? ax : ax - w, y: sy > 0 ? ay : ay - hh, width: w, height: hh)
        }
        if h.movesLeft || h.movesRight {
            let ax = h.movesLeft ? start.maxX : start.minX
            let sx: CGFloat = h.movesLeft ? -1 : 1
            var w = max(start.width + dx * sx, 0)
            let maxW = min(sx > 0 ? b.maxX - ax : ax - b.minX,
                           2 * min(start.midY - b.minY, b.maxY - start.midY) * na)
            w = min(max(w, min(minW, maxW)), maxW)
            let hh = w / na
            return CGRect(x: sx > 0 ? ax : ax - w, y: start.midY - hh / 2, width: w, height: hh)
        }
        let ay = h.movesTop ? start.maxY : start.minY
        let sy: CGFloat = h.movesTop ? -1 : 1
        var hh = max(start.height + dy * sy, 0)
        let maxH = min(sy > 0 ? b.maxY - ay : ay - b.minY,
                       2 * min(start.midX - b.minX, b.maxX - start.midX) / na)
        hh = min(max(hh, min(minW / na, maxH)), maxH)
        let w = hh * na
        return CGRect(x: start.midX - w / 2, y: sy > 0 ? ay : ay - hh, width: w, height: hh)
    }

    // MARK: Pan and zoom inside the box

    /// The frame zoomed by `k` (> 1 magnifies the photo, so the crop gets tighter) keeping
    /// the photo under `anchor` (view points) where it is.
    static func zoomed(frame f: CGRect, by k: CGFloat, about anchor: CGPoint) -> CGRect {
        CGRect(x: anchor.x - (anchor.x - f.minX) * k, y: anchor.y - (anchor.y - f.minY) * k,
               width: f.width * k, height: f.height * k)
    }

    /// Past a limit, movement meets more and more resistance (like UIScrollView's bounce);
    /// never more than `limit` beyond the range. Same curve as `ZoomMath.rubberBand`.
    static func rubberBand(_ value: CGFloat, in range: ClosedRange<CGFloat>, limit: CGFloat) -> CGFloat {
        guard limit > 0 else { return min(max(value, range.lowerBound), range.upperBound) }
        func band(_ over: CGFloat) -> CGFloat { (1 - 1 / (over * 0.55 / limit + 1)) * limit }
        if value > range.upperBound { return range.upperBound + band(value - range.upperBound) }
        if value < range.lowerBound { return range.lowerBound - band(range.lowerBound - value) }
        return value
    }

    /// The smallest crop a pinch may zoom to (of the frame's width or height).
    static let minimumCrop: CGFloat = 0.04

    /// A crop the photo was panned or pinched to under a fixed box, rubber-banded where it
    /// would show past the photo's edge (or zoom out past the whole photo): what the
    /// screen shows while the fingers are down. `clamped` is where it springs back to.
    static func rubberBanded(_ c: CGRect) -> CGRect {
        guard c.width > 0, c.height > 0 else { return full }
        // Size first (zooming out past the photo, or in past the minimum), in log space.
        let over = max(c.width, c.height)
        let under = min(c.width, c.height)
        var k: CGFloat = 1
        if over > 1 {
            k = exp(rubberBand(log(over), in: -10...0, limit: log(1.25))) / over
        } else if under < minimumCrop {
            k = exp(rubberBand(log(under), in: log(minimumCrop)...0, limit: log(1.25))) / under
        }
        let w = c.width * k, h = c.height * k
        var x = c.midX - w / 2, y = c.midY - h / 2
        let lx = max(0.12 * min(w, 1), 0.02), ly = max(0.12 * min(h, 1), 0.02)
        x = rubberBand(x, in: min(0, 1 - w)...max(0, 1 - w), limit: lx)
        y = rubberBand(y, in: min(0, 1 - h)...max(0, 1 - h), limit: ly)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Where a panned or pinched crop settles: no bigger than the photo, no smaller than the
    /// minimum, inside it.
    static func settled(_ c: CGRect) -> CGRect {
        var r = clamped(c)
        let under = min(r.width, r.height)
        if under < minimumCrop, under > 0 {
            let k = minimumCrop / under
            r = clamped(CGRect(x: r.midX - r.width * k / 2, y: r.midY - r.height * k / 2,
                               width: r.width * k, height: r.height * k))
        }
        return r
    }

    // MARK: Viewer zoom-to-crop

    /// The viewer's visible `region` (normalized in the photo as shown, i.e. already
    /// cropped) as a crop of the frame. Crops are always in the turned, flipped and
    /// straightened frame, which is what the viewer shows, so they simply nest.
    static func composed(_ crop: CGRect, region: CGRect) -> CGRect {
        let r = clamped(region)
        return clamped(CGRect(x: crop.minX + r.minX * crop.width, y: crop.minY + r.minY * crop.height,
                              width: r.width * crop.width, height: r.height * crop.height))
    }

    // MARK: Motion

    /// A damped spring's progress (0 → 1) at time `t` seconds, like SwiftUI's
    /// `.spring(response:dampingFraction:)`.
    static func spring(_ t: Double, response: Double, damping: Double) -> Double {
        guard t > 0 else { return 0 }
        let w = 2 * .pi / max(response, 0.01)
        if damping >= 1 { return 1 - (1 + w * t) * exp(-w * t) }
        let wd = w * sqrt(1 - damping * damping)
        return 1 - exp(-damping * w * t) * (cos(wd * t) + damping * w / wd * sin(wd * t))
    }

    /// How long that spring takes to come within 0.1% of rest.
    static func springDuration(response: Double, damping: Double) -> Double {
        let w = 2 * .pi / max(response, 0.01)
        return log(1000) / (min(max(damping, 0.05), 1) * w)
    }
}
