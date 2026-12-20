import XCTest
@testable import PointAndShoot

/// The Photos-style crop tool's geometry (`CropGeometry`): fitting the box to the canvas,
/// mapping between view, frame and photo, clamping, aspect-locked resizing, pinch about a
/// point, quarter turns and flips, straighten, and the viewer's zoom-to-crop.
final class CropGeometryTests: XCTestCase {
    private let eps: CGFloat = 1e-6

    private func assertRect(_ a: CGRect, _ b: CGRect, accuracy: CGFloat = 1e-6,
                            _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.minX, b.minX, accuracy: accuracy, "minX \(message)", file: file, line: line)
        XCTAssertEqual(a.minY, b.minY, accuracy: accuracy, "minY \(message)", file: file, line: line)
        XCTAssertEqual(a.width, b.width, accuracy: accuracy, "width \(message)", file: file, line: line)
        XCTAssertEqual(a.height, b.height, accuracy: accuracy, "height \(message)", file: file, line: line)
    }

    private func assertPoint(_ a: CGPoint, _ b: CGPoint, accuracy: CGFloat = 1e-6,
                             _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: accuracy, "x \(message)", file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: accuracy, "y \(message)", file: file, line: line)
    }

    private func inside(_ r: CGRect, _ b: CGRect = CropGeometry.full, tolerance: CGFloat = 1e-9) -> Bool {
        r.minX >= b.minX - tolerance && r.minY >= b.minY - tolerance
            && r.maxX <= b.maxX + tolerance && r.maxY <= b.maxY + tolerance
    }

    // MARK: Canvas

    /// Reset Crop (the viewer's ⋯ menu) brings back the whole, upright, unflipped photo and
    /// leaves the grade alone; its Undo puts the crop back exactly.
    func testResettingTheCropKeepsTheGrade() {
        var r = EditRecipe()
        r.exposure = 30
        r.vignette = 20
        r.look = "phromagraph"
        r.crop = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.6)
        r.straighten = 3.5
        r.quarterTurns = 1
        r.flipped = true
        XCTAssertFalse(r.isGeometryIdentity)
        let cropped = r.geometry

        var reset = r
        reset.geometry = .original
        XCTAssertTrue(reset.isGeometryIdentity, "Reset Crop left some of the crop")
        XCTAssertEqual(reset.exposure, 30)
        XCTAssertEqual(reset.vignette, 20)
        XCTAssertEqual(reset.look, "phromagraph")

        var undone = reset
        undone.geometry = cropped
        XCTAssertEqual(undone, r, "Undo didn't put the crop back exactly")
        XCTAssertEqual(EditRecipe().geometry, .original, "a new edit isn't uncropped")
    }

    func testFittedFrameCentresTheBoxAsLargeAsItFits() {
        let area = CGRect(x: 20, y: 20, width: 350, height: 460)
        let aspect: CGFloat = 4.0 / 3.0
        let crop = CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.6)
        let frame = CropGeometry.fittedFrame(crop: crop, aspect: aspect, in: area)
        let box = CropGeometry.box(crop: crop, frame: frame)
        // Centred in the area, touching it on one axis, the crop's shape on screen.
        XCTAssertEqual(box.midX, area.midX, accuracy: 1e-9)
        XCTAssertEqual(box.midY, area.midY, accuracy: 1e-9)
        XCTAssertTrue(abs(box.width - area.width) < 1e-9 || abs(box.height - area.height) < 1e-9)
        XCTAssertLessThanOrEqual(box.width, area.width + 1e-9)
        XCTAssertLessThanOrEqual(box.height, area.height + 1e-9)
        XCTAssertEqual(box.width / box.height, crop.width * aspect / crop.height, accuracy: 1e-9)
        // The frame keeps the photo's own shape.
        XCTAssertEqual(frame.width / frame.height, aspect, accuracy: 1e-9)
    }

    func testFullCropFitsLikeAspectFit() {
        let area = CGRect(x: 0, y: 0, width: 390, height: 500)
        let frame = CropGeometry.fittedFrame(crop: CropGeometry.full, aspect: 1.5, in: area)
        assertRect(frame, CGRect(x: 0, y: 250 - 130, width: 390, height: 260), accuracy: 1e-9)
    }

    func testBoxFrameAndCropRoundTrip() {
        let frame = CGRect(x: -120, y: 33, width: 900, height: 675)
        for crop in [CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4), CropGeometry.full,
                     CGRect(x: 0.5, y: 0, width: 0.5, height: 1)] {
            let box = CropGeometry.box(crop: crop, frame: frame)
            assertRect(CropGeometry.crop(box: box, frame: frame), crop)
            assertRect(CropGeometry.frame(box: box, crop: crop), frame, accuracy: 1e-6)
        }
    }

    func testViewAndFramePointsRoundTrip() {
        let frame = CGRect(x: 15, y: -40, width: 300, height: 450)
        for p in [CGPoint(x: 0, y: 0), CGPoint(x: 0.3, y: 0.9), CGPoint(x: 1.2, y: -0.1)] {
            let v = CropGeometry.viewPoint(fromFrame: p, frame: frame)
            assertPoint(CropGeometry.framePoint(fromView: v, frame: frame), p)
        }
    }

    // MARK: Placement (what the canvas draws)

    func testStandardPlacementDrawsTheFrameOnItsRect() {
        let frame = CGRect(x: 10, y: 20, width: 400, height: 300)
        let aspect: CGFloat = 4.0 / 3.0
        let p = CropGeometry.placement(frame: frame, straighten: 0, aspect: aspect)
        assertPoint(p.map(CGPoint(x: 0, y: 0), aspect: aspect), CGPoint(x: frame.minX, y: frame.minY))
        assertPoint(p.map(CGPoint(x: 1, y: 1), aspect: aspect), CGPoint(x: frame.maxX, y: frame.maxY))
        // Every frame point lands where the frame rect says, at any straighten.
        for angle in [-30.0, -3.5, 0, 7, 45] {
            let q = CropGeometry.placement(frame: frame, straighten: angle, aspect: aspect)
            for fp in [CGPoint(x: 0.25, y: 0.75), CGPoint(x: 0.9, y: 0.1), CGPoint(x: 0.5, y: 0.5)] {
                let base = CropGeometry.basePoint(fromFrame: fp, straighten: angle, aspect: aspect)
                assertPoint(q.map(base, aspect: aspect), CropGeometry.viewPoint(fromFrame: fp, frame: frame),
                            accuracy: 1e-6, "at \(angle)°")
            }
        }
    }

    func testStraightenedFrameCornersStayInsideThePhoto() {
        // The auto-fill: every frame corner maps inside the base (no empty corner).
        for aspect: CGFloat in [4.0 / 3.0, 0.75, 1, 16.0 / 9.0] {
            for angle in stride(from: -45.0, through: 45.0, by: 2.5) {
                for corner in CropQuad(rect: CropGeometry.full).points {
                    let b = CropGeometry.basePoint(fromFrame: corner, straighten: angle, aspect: aspect)
                    XCTAssertTrue(b.x > -1e-9 && b.x < 1 + 1e-9 && b.y > -1e-9 && b.y < 1 + 1e-9,
                                  "corner \(corner) at \(angle)° (aspect \(aspect)) falls outside: \(b)")
                }
            }
        }
        XCTAssertEqual(CropGeometry.fillScale(degrees: 0, aspect: 1.5), 1, accuracy: 1e-12)
        XCTAssertEqual(CropGeometry.fillScale(degrees: 10, aspect: 1.5),
                       CropGeometry.fillScale(degrees: -10, aspect: 1.5), accuracy: 1e-12)
        // Width and height trade places under a quarter turn: same fill.
        XCTAssertEqual(CropGeometry.fillScale(degrees: 12, aspect: 1.5),
                       CropGeometry.fillScale(degrees: 12, aspect: 1 / 1.5), accuracy: 1e-12)
    }

    // MARK: Clamping

    func testClampedKeepsShapeAndStaysInside() {
        assertRect(CropGeometry.clamped(CGRect(x: -0.2, y: 0.5, width: 0.5, height: 0.7)),
                   CGRect(x: 0, y: 0.3, width: 0.5, height: 0.7))
        // Too big: shrinks about its centre, same shape, then moves in.
        let big = CropGeometry.clamped(CGRect(x: -0.5, y: 0.2, width: 2, height: 1))
        XCTAssertTrue(inside(big))
        XCTAssertEqual(big.width / big.height, 2, accuracy: 1e-9)
        XCTAssertEqual(big.width, 1, accuracy: 1e-9)
        // Inside already: untouched.
        let r = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        XCTAssertEqual(CropGeometry.clamped(r), r, "an inside crop must come back bit for bit")
        XCTAssertEqual(CropGeometry.settled(r), r)
        XCTAssertEqual(CropGeometry.clamped(CropGeometry.full), CropGeometry.full)
    }

    func testCenteredAspectIsTheLargestInsideTheCrop() {
        let crop = CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.5)
        let square = CropGeometry.centered(aspect: 1, in: crop)
        assertRect(square, CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.5))
        let wide = CropGeometry.centered(aspect: 4, in: crop)
        assertRect(wide, CGRect(x: 0.1, y: 0.35, width: 0.8, height: 0.2))
    }

    // MARK: Resizing

    private let minSize = CGSize(width: 0.1, height: 0.1)

    func testFreeCornerDragMovesOnlyThatCorner() {
        let s = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        let r = CropGeometry.resize(s, handle: .topLeft, dx: 0.1, dy: -0.05, aspect: nil,
                                    bounds: CropGeometry.full, minSize: minSize)
        assertRect(r, CGRect(x: 0.3, y: 0.15, width: 0.5, height: 0.65))
        // The opposite corner never moves.
        XCTAssertEqual(r.maxX, s.maxX, accuracy: eps)
        XCTAssertEqual(r.maxY, s.maxY, accuracy: eps)
    }

    func testEdgeDragMovesOnlyThatEdge() {
        let s = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        let r = CropGeometry.resize(s, handle: .right, dx: 0.1, dy: 0.3, aspect: nil,
                                    bounds: CropGeometry.full, minSize: minSize)
        assertRect(r, CGRect(x: 0.2, y: 0.2, width: 0.7, height: 0.6))
        let t = CropGeometry.resize(s, handle: .top, dx: 0.4, dy: 0.1, aspect: nil,
                                    bounds: CropGeometry.full, minSize: minSize)
        assertRect(t, CGRect(x: 0.2, y: 0.3, width: 0.6, height: 0.5))
    }

    func testDragsStopAtThePhotosEdgeAndTheMinimumSize() {
        let s = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        // Outward past the photo: stops at its edge (this is "uncrop").
        let out = CropGeometry.resize(s, handle: .bottomRight, dx: 0.9, dy: 0.9, aspect: nil,
                                      bounds: CropGeometry.full, minSize: minSize)
        assertRect(out, CGRect(x: 0.2, y: 0.2, width: 0.8, height: 0.8))
        // Inward past the other side: stops at the minimum, never flips.
        let tiny = CropGeometry.resize(s, handle: .left, dx: 2, dy: 0, aspect: nil,
                                       bounds: CropGeometry.full, minSize: minSize)
        XCTAssertEqual(tiny.width, minSize.width, accuracy: eps)
        XCTAssertEqual(tiny.maxX, s.maxX, accuracy: eps)
        // Tighter bounds (the canvas's edge) also hold.
        let canvas = CGRect(x: 0.1, y: 0.1, width: 0.85, height: 0.85)
        let held = CropGeometry.resize(s, handle: .topLeft, dx: -1, dy: -1, aspect: nil,
                                       bounds: canvas, minSize: minSize)
        XCTAssertEqual(held.minX, 0.1, accuracy: eps)
        XCTAssertEqual(held.minY, 0.1, accuracy: eps)
    }

    func testAspectLockedCornerKeepsShapeAndAnchor() {
        let na: CGFloat = 1.5
        let s = CropGeometry.centered(aspect: na, in: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6))
        for (dx, dy) in [(CGFloat(0.1), CGFloat(0.02)), (-0.05, 0.2), (0.3, 0.3), (-1, -1), (2, 2)] {
            for handle in CropHandle.allCases where handle.isCorner {
                let r = CropGeometry.resize(s, handle: handle, dx: dx, dy: dy, aspect: na,
                                            bounds: CropGeometry.full, minSize: minSize)
                XCTAssertEqual(r.width / r.height, na, accuracy: 1e-6, "\(handle) by \(dx), \(dy)")
                XCTAssertTrue(inside(r), "\(handle) by \(dx), \(dy) left the photo: \(r)")
                XCTAssertGreaterThanOrEqual(r.width, minSize.width - eps)
                XCTAssertGreaterThanOrEqual(r.height, minSize.height - eps)
                // The opposite corner stays put.
                let ax = handle.movesLeft ? s.maxX : s.minX, ay = handle.movesTop ? s.maxY : s.minY
                XCTAssertEqual(handle.movesLeft ? r.maxX : r.minX, ax, accuracy: eps)
                XCTAssertEqual(handle.movesTop ? r.maxY : r.minY, ay, accuracy: eps)
            }
        }
    }

    func testAspectLockedEdgeResizesAboutTheCentreLine() {
        let na: CGFloat = 1
        let s = CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
        let r = CropGeometry.resize(s, handle: .right, dx: 0.1, dy: 0, aspect: na,
                                    bounds: CropGeometry.full, minSize: minSize)
        assertRect(r, CGRect(x: 0.3, y: 0.25, width: 0.5, height: 0.5))
        // Bounded by the photo on the other axis too.
        let far = CropGeometry.resize(s, handle: .bottom, dx: 0, dy: 5, aspect: na,
                                      bounds: CropGeometry.full, minSize: minSize)
        XCTAssertTrue(inside(far))
        XCTAssertEqual(far.width / far.height, na, accuracy: 1e-6)
        XCTAssertEqual(far.minY, s.minY, accuracy: eps)
        XCTAssertEqual(far.midX, s.midX, accuracy: eps)
    }

    // MARK: Pan and pinch inside the box

    func testPinchKeepsThePhotoUnderTheFingers() {
        let frame = CGRect(x: -50, y: 40, width: 500, height: 375)
        let anchor = CGPoint(x: 180, y: 260)
        let before = CropGeometry.framePoint(fromView: anchor, frame: frame)
        for k in [CGFloat(0.5), 0.9, 1.3, 2.7] {
            let z = CropGeometry.zoomed(frame: frame, by: k, about: anchor)
            assertPoint(CropGeometry.framePoint(fromView: anchor, frame: z), before, accuracy: 1e-9, "×\(k)")
            XCTAssertEqual(z.width / z.height, frame.width / frame.height, accuracy: 1e-9)
        }
        // Zooming in under a fixed box makes the crop tighter, about the anchor.
        let box = CGRect(x: 100, y: 150, width: 200, height: 200)
        let crop0 = CropGeometry.crop(box: box, frame: frame)
        let crop1 = CropGeometry.crop(box: box, frame: CropGeometry.zoomed(frame: frame, by: 2, about: CGPoint(x: box.midX, y: box.midY)))
        XCTAssertEqual(crop1.width, crop0.width / 2, accuracy: 1e-9)
        XCTAssertEqual(crop1.midX, crop0.midX, accuracy: 1e-9)
        XCTAssertEqual(crop1.midY, crop0.midY, accuracy: 1e-9)
    }

    func testRubberBandResistsAndSettlesBack() {
        // Panned past the left edge: shows less than it was pushed, and settles at the edge.
        let pushed = CGRect(x: -0.3, y: 0.2, width: 0.5, height: 0.5)
        let banded = CropGeometry.rubberBanded(pushed)
        XCTAssertLessThan(banded.minX, 0)
        XCTAssertGreaterThan(banded.minX, pushed.minX)
        assertRect(CropGeometry.settled(banded), CGRect(x: 0, y: 0.2, width: 0.5, height: 0.5))
        // Zoomed out past the whole photo: resists, then settles to the whole photo's width.
        let out = CGRect(x: -0.5, y: -0.25, width: 2, height: 1.5)
        let outBanded = CropGeometry.rubberBanded(out)
        XCTAssertLessThan(max(outBanded.width, outBanded.height), 1.25 + 1e-9)
        XCTAssertGreaterThan(max(outBanded.width, outBanded.height), 1)
        let settled = CropGeometry.settled(outBanded)
        XCTAssertTrue(inside(settled))
        XCTAssertEqual(max(settled.width, settled.height), 1, accuracy: 1e-9)
        // Inside: untouched.
        let r = CGRect(x: 0.2, y: 0.3, width: 0.4, height: 0.3)
        assertRect(CropGeometry.rubberBanded(r), r)
        // Zoomed in past the minimum: settles back at it.
        let tiny = CropGeometry.settled(CGRect(x: 0.5, y: 0.5, width: 0.01, height: 0.02))
        XCTAssertEqual(min(tiny.width, tiny.height), CropGeometry.minimumCrop, accuracy: 1e-9)
    }

    // MARK: Straighten

    func testStraightenKeepsTheBoxCentresPieceOfPhoto() {
        let aspect: CGFloat = 4.0 / 3.0
        let crop = CGRect(x: 0.3, y: 0.35, width: 0.3, height: 0.3)
        for (t0, t1) in [(0.0, 5.0), (3.0, -4.0), (-10.0, -12.5)] {
            let moved = CropGeometry.straightened(crop, from: t0, to: t1, aspect: aspect)
            let before = CropGeometry.basePoint(fromFrame: CGPoint(x: crop.midX, y: crop.midY), straighten: t0, aspect: aspect)
            let after = CropGeometry.basePoint(fromFrame: CGPoint(x: moved.midX, y: moved.midY), straighten: t1, aspect: aspect)
            assertPoint(after, before, accuracy: 1e-9, "\(t0)° → \(t1)°")
            XCTAssertEqual(moved.width, crop.width, accuracy: 1e-12)
            XCTAssertTrue(inside(moved))
        }
        // A crop at the frame's edge stays inside it.
        let edge = CropGeometry.straightened(CGRect(x: 0.6, y: 0, width: 0.4, height: 0.4), from: 0, to: 20, aspect: aspect)
        XCTAssertTrue(inside(edge))
    }

    // MARK: Quarter turns and flips

    func testRotatingFourTimesAndFlippingTwiceComeBack() {
        let aspect: CGFloat = 4.0 / 3.0
        for flipped in [false, true] {
            let s0 = CropState(crop: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.5), straighten: 6,
                               quarterTurns: 1, flipped: flipped)
            var s = s0
            var a = aspect
            for _ in 0..<4 {
                let next = CropGeometry.rotatedCounterClockwise(s, aspect: a)
                XCTAssertEqual(CropGeometry.mapping(from: s, to: next), .rotateCCW, "a turn is a quarter turn counter-clockwise on screen")
                a = 1 / a
                s = next
            }
            XCTAssertEqual(s.turns, s0.turns)
            XCTAssertEqual(s.flipped, s0.flipped)
            XCTAssertEqual(s.straighten, s0.straighten)
            assertRect(s.crop, s0.crop, accuracy: 1e-9)

            let f1 = CropGeometry.flippedHorizontally(s0, aspect: aspect)
            XCTAssertEqual(CropGeometry.mapping(from: s0, to: f1), .mirror)
            XCTAssertEqual(f1.straighten, -6)
            let f2 = CropGeometry.flippedHorizontally(f1, aspect: aspect)
            XCTAssertEqual(f2.turns, s0.turns)
            XCTAssertEqual(f2.flipped, s0.flipped)
            XCTAssertEqual(f2.straighten, s0.straighten)
            assertRect(f2.crop, s0.crop, accuracy: 1e-9)
        }
    }

    /// A turn or a flip moves the crop with the picture: the same piece of the upright photo
    /// stays in the box, with or without straighten and an earlier flip.
    func testTurnsAndFlipsKeepTheSamePieceOfPhotoInTheCrop() {
        let originalAspect: CGFloat = 3.0 / 2.0
        let states = [
            CropState(crop: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.5)),
            CropState(crop: CGRect(x: 0.5, y: 0.1, width: 0.4, height: 0.3), straighten: 8, quarterTurns: 1),
            CropState(crop: CGRect(x: 0.2, y: 0.4, width: 0.5, height: 0.5), straighten: -5, quarterTurns: 3, flipped: true),
        ]
        for s in states {
            let a = CropGeometry.aspect(originalAspect, after: CropGeometry.baseMap(s))
            for next in [CropGeometry.rotatedCounterClockwise(s, aspect: a), CropGeometry.flippedHorizontally(s, aspect: a)] {
                let before = Set(CropQuad(rect: s.crop).points.map {
                    let p = CropGeometry.originalPoint(fromFrame: $0, state: s, originalAspect: originalAspect)
                    return "\((p.x * 1e6).rounded()),\((p.y * 1e6).rounded())"
                })
                let after = Set(CropQuad(rect: next.crop).points.map {
                    let p = CropGeometry.originalPoint(fromFrame: $0, state: next, originalAspect: originalAspect)
                    return "\((p.x * 1e6).rounded()),\((p.y * 1e6).rounded())"
                })
                XCTAssertEqual(before, after, "\(s) → \(next)")
            }
        }
    }

    func testOriginalPointOfTheUntouchedPhotoIsIdentity() {
        for p in [CGPoint(x: 0.2, y: 0.7), CGPoint(x: 1, y: 0)] {
            assertPoint(CropGeometry.originalPoint(fromFrame: p, state: .original, originalAspect: 1.5), p)
        }
        // One turn clockwise: the frame's top-left is the photo's bottom-left.
        let turned = CropState(quarterTurns: 1)
        assertPoint(CropGeometry.originalPoint(fromFrame: CGPoint(x: 0, y: 0), state: turned, originalAspect: 1.5),
                    CGPoint(x: 0, y: 1))
        // Mirrored: left and right trade.
        let mirrored = CropState(flipped: true)
        assertPoint(CropGeometry.originalPoint(fromFrame: CGPoint(x: 0.2, y: 0.3), state: mirrored, originalAspect: 1.5),
                    CGPoint(x: 0.8, y: 0.3))
    }

    /// The turn and flip animations play on the old image and swap to the new one: the old
    /// image drawn with the equivalent placement must land exactly where the new one does.
    func testEquivalentPlacementDrawsTheOldImageWhereTheNewOneLands() {
        let area = CGRect(x: 22, y: 20, width: 346, height: 420)
        let originalAspect: CGFloat = 4.0 / 3.0
        let states = [
            CropState(crop: CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.5), straighten: 7),
            CropState(crop: CGRect(x: 0.3, y: 0.1, width: 0.5, height: 0.7), straighten: -3, quarterTurns: 1, flipped: true),
        ]
        for s0 in states {
            let a0 = CropGeometry.aspect(originalAspect, after: CropGeometry.baseMap(s0))
            for s1 in [CropGeometry.rotatedCounterClockwise(s0, aspect: a0), CropGeometry.flippedHorizontally(s0, aspect: a0), .original] {
                let m = CropGeometry.mapping(from: s0, to: s1)
                let a1 = CropGeometry.aspect(a0, after: m)
                let f1 = CropGeometry.fittedFrame(crop: s1.crop, aspect: a1, in: area)
                let p1 = CropGeometry.placement(frame: f1, straighten: s1.straighten, aspect: a1)
                let eq = CropGeometry.equivalentPlacement(p1, map: m, oldAspect: a0)
                // A point of the upright photo, through each base, lands at the same spot.
                for o in [CGPoint(x: 0.2, y: 0.3), CGPoint(x: 0.85, y: 0.6), CGPoint(x: 0.5, y: 0.5)] {
                    let oldBase = basePoint(fromOriginal: o, state: s0, originalAspect: originalAspect)
                    let newBase = basePoint(fromOriginal: o, state: s1, originalAspect: originalAspect)
                    assertPoint(eq.map(oldBase, aspect: a0), p1.map(newBase, aspect: a1), accuracy: 1e-6, "\(s0) → \(s1)")
                }
                // And the old crop, carried through it, is the new box.
                if s1 != .original {
                    let q = CropGeometry.quad(crop: s0.crop, straighten: s0.straighten, aspect: a0, through: eq)
                    assertRect(q.boundingRect, CropGeometry.box(crop: s1.crop, frame: f1), accuracy: 1e-6)
                }
            }
        }
    }

    private func basePoint(fromOriginal o: CGPoint, state s: CropState, originalAspect: CGFloat) -> CGPoint {
        let m = CropGeometry.baseMap(s)
        let size = CGSize(width: originalAspect, height: 1)
        let q = m.apply(CGPoint(x: (o.x - 0.5) * size.width, y: (o.y - 0.5) * size.height))
        let baseSize = m.apply(size)
        return CGPoint(x: q.x / baseSize.width + 0.5, y: q.y / baseSize.height + 0.5)
    }

    func testQuarterMapAlgebra() {
        XCTAssertEqual(QuarterMap.rotateCW.then(.rotateCCW), .identity)
        XCTAssertEqual(QuarterMap.mirror.then(.mirror), .identity)
        XCTAssertEqual(QuarterMap.rotateCW.inverse, .rotateCCW)
        XCTAssertEqual(QuarterMap.rotateCW.angle, 90, accuracy: 1e-9)
        XCTAssertEqual(QuarterMap.rotateCCW.angle, -90, accuracy: 1e-9)
        XCTAssertEqual(QuarterMap.mirror.angle, 0, accuracy: 1e-9)
        XCTAssertEqual(QuarterMap.mirror.det, -1)
        // Right turns into down (clockwise on a y-down screen).
        assertPoint(QuarterMap.rotateCW.apply(CGPoint(x: 1, y: 0)), CGPoint(x: 0, y: 1))
        XCTAssertTrue(CropState.original.isOriginal)
        XCTAssertFalse(CropState(straighten: 0.5).isOriginal)
        XCTAssertFalse(CropState(quarterTurns: 4, flipped: true).isOriginal)
        XCTAssertTrue(CropState(quarterTurns: 4).isOriginal)
    }

    // MARK: Viewer zoom-to-crop

    func testZoomCropComposesWithTheExistingCrop() {
        // No crop yet: the visible region is the crop.
        let region = CGRect(x: 0.25, y: 0.1, width: 0.5, height: 0.4)
        assertRect(CropGeometry.composed(CropGeometry.full, region: region), region)
        // Already cropped: the region is inside that crop.
        let crop = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.5)
        assertRect(CropGeometry.composed(crop, region: region),
                   CGRect(x: 0.2 + 0.25 * 0.6, y: 0.2 + 0.1 * 0.5, width: 0.3, height: 0.2))
        // Composing twice is nesting: the same as composing the regions.
        let r2 = CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        let twice = CropGeometry.composed(CropGeometry.composed(crop, region: region), region: r2)
        let nested = CropGeometry.composed(crop, region: CropGeometry.composed(region, region: r2))
        assertRect(twice, nested)
        // A region poking out of the photo is kept inside.
        XCTAssertTrue(inside(CropGeometry.composed(crop, region: CGRect(x: 0.8, y: -0.1, width: 0.5, height: 0.5))))
    }

    /// Composition doesn't depend on turns, flip or straighten: crops live in the frame the
    /// viewer shows. Through the full chain to the upright photo, the zoomed region's corners
    /// are the same photo points either way.
    func testZoomCropUnderRotationAndFlipPicksTheVisiblePiece() {
        let originalAspect: CGFloat = 4.0 / 3.0
        let s = CropState(crop: CGRect(x: 0.1, y: 0.3, width: 0.6, height: 0.5), straighten: 4, quarterTurns: 1, flipped: true)
        let region = CGRect(x: 0.5, y: 0.25, width: 0.5, height: 0.5)
        var cropped = s
        cropped.crop = CropGeometry.composed(s.crop, region: region)
        // The region's top-left corner in the shown (cropped) photo is this frame point.
        let shown = CGPoint(x: s.crop.minX + region.minX * s.crop.width, y: s.crop.minY + region.minY * s.crop.height)
        assertPoint(CropGeometry.originalPoint(fromFrame: CGPoint(x: cropped.crop.minX, y: cropped.crop.minY),
                                               state: cropped, originalAspect: originalAspect),
                    CropGeometry.originalPoint(fromFrame: shown, state: s, originalAspect: originalAspect))
    }

    // MARK: Motion

    func testSpringStartsAtZeroAndSettlesAtOne() {
        XCTAssertEqual(CropGeometry.spring(0, response: 0.4, damping: 0.86), 0, accuracy: 1e-12)
        let end = CropGeometry.springDuration(response: 0.4, damping: 0.86)
        XCTAssertEqual(CropGeometry.spring(end, response: 0.4, damping: 0.86), 1, accuracy: 0.002)
        XCTAssertLessThan(end, 0.8, "the settle spring should be quick")
        // Critically damped never overshoots.
        for t in stride(from: 0.0, through: 1, by: 0.01) {
            XCTAssertLessThanOrEqual(CropGeometry.spring(t, response: 0.4, damping: 1), 1 + 1e-12)
        }
    }
}
