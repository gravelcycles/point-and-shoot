import CoreImage
import XCTest
@testable import PointAndShoot

final class ColorMixerTests: XCTestCase {
    private func renderSRGB(_ r: EditRecipe, color: CIColor,
                            isolate: ColorMixer.IsolateTarget? = nil) -> (Double, Double, Double) {
        let rect = CGRect(x: 0, y: 0, width: 8, height: 8)
        let img = CIImage(color: color).cropped(to: rect)
        let out = EditPipeline.apply(r, to: img, developedFromRAW: false, mixerIsolate: isolate)
        var px = [Float](repeating: 0, count: 8 * 8 * 4)
        EditPipeline.context.render(out.cropped(to: rect), toBitmap: &px, rowBytes: 8 * 16, bounds: rect,
                                    format: .RGBAf, colorSpace: ColorMixer.colorSpace)
        return (Double(px[0]), Double(px[1]), Double(px[2]))
    }

    func testNearestBandAndCircularHueDistance() {
        XCTAssertEqual(ColorMixer.hueDistance(355, 5), 10, accuracy: 1e-6)
        XCTAssertEqual(ColorMixer.hueDistance(10, 350), 20, accuracy: 1e-6)
        XCTAssertEqual(ColorMixer.hueDistance(0, 180), 180, accuracy: 1e-6)

        XCTAssertEqual(ColorMixer.nearestBand(forHue: 0), .red)
        XCTAssertEqual(ColorMixer.nearestBand(forHue: 352), .red)
        XCTAssertEqual(ColorMixer.nearestBand(forHue: 28), .orange)
        XCTAssertEqual(ColorMixer.nearestBand(forHue: 62), .yellow)
        XCTAssertEqual(ColorMixer.nearestBand(forHue: 125), .green)
        XCTAssertEqual(ColorMixer.nearestBand(forHue: 185), .aqua)
        XCTAssertEqual(ColorMixer.nearestBand(forHue: 235), .blue)
        XCTAssertEqual(ColorMixer.nearestBand(forHue: 272), .purple)
        XCTAssertEqual(ColorMixer.nearestBand(forHue: 305), .magenta)
    }

    func testColorWheelMathRoundTrip() {
        let center = CGPoint(x: 60, y: 60)
        let radius: CGFloat = 50

        // 0° (Red) sits at 12 o'clock; 90° at 3 o'clock; 180° at 6 o'clock; 270° at 9 o'clock.
        let top = ColorWheelMath.point(hue: 0, saturation: 1, center: center, radius: radius)
        XCTAssertEqual(top.x, 60, accuracy: 0.01)
        XCTAssertEqual(top.y, 10, accuracy: 0.01)

        let right = ColorWheelMath.point(hue: 90, saturation: 1, center: center, radius: radius)
        XCTAssertEqual(right.x, 110, accuracy: 0.01)
        XCTAssertEqual(right.y, 60, accuracy: 0.01)

        for hue in [0.0, 30, 120, 195, 240, 315] {
            for sat in [0.25, 0.65, 1.0] {
                let p = ColorWheelMath.point(hue: hue, saturation: sat, center: center, radius: radius)
                let back = ColorWheelMath.hueSaturation(from: p, center: center, radius: radius)
                XCTAssertEqual(ColorMixer.hueDistance(back.hue, hue), 0, accuracy: 0.01)
                XCTAssertEqual(back.saturation, sat, accuracy: 0.01)
            }
        }

        // Points outside the wheel clamp saturation to 1.0.
        let outside = ColorWheelMath.hueSaturation(from: CGPoint(x: 60, y: -100), center: center, radius: radius)
        XCTAssertEqual(outside.saturation, 1.0, accuracy: 1e-6)
        XCTAssertEqual(ColorMixer.hueDistance(outside.hue, 0), 0, accuracy: 0.01)
    }

    /// Four-quadrant image proves `SampleBuffer` uses top-left origin matching `MaskCoordinates.viewToFramed`.
    func testSampleBufferOrientationAndQuadrants() throws {
        // Core Image uses y-up: y = 50…100 is TOP, y = 0…50 is BOTTOM.
        let topLeft = CIImage(color: CIColor(red: 0.9, green: 0.1, blue: 0.1)).cropped(to: CGRect(x: 0, y: 50, width: 50, height: 50))
        let topRight = CIImage(color: CIColor(red: 0.1, green: 0.85, blue: 0.15)).cropped(to: CGRect(x: 50, y: 50, width: 50, height: 50))
        let bottomLeft = CIImage(color: CIColor(red: 0.1, green: 0.2, blue: 0.9)).cropped(to: CGRect(x: 0, y: 0, width: 50, height: 50))
        let bottomRight = CIImage(color: CIColor(red: 0.95, green: 0.85, blue: 0.1)).cropped(to: CGRect(x: 50, y: 0, width: 50, height: 50))
        let combined = topLeft.composited(over: topRight).composited(over: bottomLeft).composited(over: bottomRight)
            .cropped(to: CGRect(x: 0, y: 0, width: 100, height: 100))

        let buffer = try XCTUnwrap(ColorMixer.SampleBuffer.make(from: combined, context: EditPipeline.context, maxSide: 100))

        let tl = try XCTUnwrap(buffer.sample(at: MaskPoint(x: 0.25, y: 0.25)))
        let tr = try XCTUnwrap(buffer.sample(at: MaskPoint(x: 0.75, y: 0.25)))
        let bl = try XCTUnwrap(buffer.sample(at: MaskPoint(x: 0.25, y: 0.75)))
        let br = try XCTUnwrap(buffer.sample(at: MaskPoint(x: 0.75, y: 0.75)))

        XCTAssertEqual(tl.nearestBand, .red, "top-left should be red, got hue \(tl.hue)")
        XCTAssertEqual(tr.nearestBand, .green, "top-right should be green, got hue \(tr.hue)")
        XCTAssertEqual(bl.nearestBand, .blue, "bottom-left should be blue, got hue \(bl.hue)")
        XCTAssertEqual(br.nearestBand, .yellow, "bottom-right should be yellow, got hue \(br.hue)")
    }

    func testCustomColorPointTargetsMatchingColorAndRespectsRange() {
        let blue = CIColor(red: 0.12, green: 0.25, blue: 0.88)
        let aqua = CIColor(red: 0.10, green: 0.80, blue: 0.82)
        let red = CIColor(red: 0.85, green: 0.15, blue: 0.12)
        let grey = CIColor(red: 0.50, green: 0.50, blue: 0.50)

        let base = EditRecipe()
        let baseBlue = renderSRGB(base, color: blue)
        let baseAqua = renderSRGB(base, color: aqua)
        let baseRed = renderSRGB(base, color: red)
        let baseGrey = renderSRGB(base, color: grey)

        // Tight range around Blue (240°): darkens Blue, leaves Red, Grey and distant Aqua untouched.
        var tight = EditRecipe()
        tight.colorPoints = [ColorMixerPoint(targetHue: 230, targetSaturation: 0.8, targetLuminance: 0.5,
                                             hue: 0, saturation: 0, luminance: -100, range: 20)]
        let tightBlue = renderSRGB(tight, color: blue)
        let tightAqua = renderSRGB(tight, color: aqua)
        let tightRed = renderSRGB(tight, color: red)
        let tightGrey = renderSRGB(tight, color: grey)

        XCTAssertLessThan(tightBlue.2, baseBlue.2 - 0.15, "Blue should darken strongly")
        XCTAssertEqual(tightRed.0, baseRed.0, accuracy: 0.01, "Red must be untouched by a Blue point")
        XCTAssertEqual(tightGrey.0, baseGrey.0, accuracy: 0.005, "Neutral grey must stay untouched")
        XCTAssertEqual(tightAqua.1, baseAqua.1, accuracy: 0.02, "Tight range around Blue should spare Aqua")

        // Wide range around Blue (100): now reaches Aqua too.
        var wide = EditRecipe()
        wide.colorPoints = [ColorMixerPoint(targetHue: 230, targetSaturation: 0.8, targetLuminance: 0.5,
                                            hue: 0, saturation: 0, luminance: -100, range: 100)]
        let wideAqua = renderSRGB(wide, color: aqua)
        XCTAssertLessThan(wideAqua.1, baseAqua.1 - 0.04, "Wide range around Blue should reach Aqua")
    }

    func testIsolatePreviewDesaturatesUntargetedColors() {
        let blue = CIColor(red: 0.12, green: 0.25, blue: 0.88)
        let red = CIColor(red: 0.85, green: 0.15, blue: 0.12)

        let pt = ColorMixerPoint(targetHue: 230, targetSaturation: 0.8, targetLuminance: 0.5, range: 35)
        let isoBlue = renderSRGB(EditRecipe(), color: blue, isolate: .point(pt))
        let isoRed = renderSRGB(EditRecipe(), color: red, isolate: .point(pt))

        XCTAssertGreaterThan(isoBlue.2 - isoBlue.0, 0.45, "Targeted blue stays vivid under Isolate")
        XCTAssertEqual(isoRed.0, isoRed.1, accuracy: 0.02, "Untargeted red turns monochrome under Isolate")
        XCTAssertEqual(isoRed.1, isoRed.2, accuracy: 0.02, "Untargeted red turns monochrome under Isolate")

        // Same for a classic ColorBand isolate.
        let bandBlue = renderSRGB(EditRecipe(), color: blue, isolate: .band(.blue))
        let bandRed = renderSRGB(EditRecipe(), color: red, isolate: .band(.blue))
        XCTAssertGreaterThan(bandBlue.2 - bandBlue.0, 0.45)
        XCTAssertEqual(bandRed.0, bandRed.1, accuracy: 0.02)
    }

    func testColorPointsTolerantDecodingAndBackCompat() throws {
        // Round-trip full recipe with custom color points.
        var r = EditRecipe()
        let pt = ColorMixerPoint(targetHue: 195, targetSaturation: 0.72, targetLuminance: 0.48,
                                 hue: -30, saturation: 25, luminance: -15, range: 35)
        r.colorPoints = [pt]
        let data = try JSONEncoder().encode(r)
        let decoded = try XCTUnwrap(EditRecipe.decodeSaved(data))
        XCTAssertEqual(decoded.colorPoints, [pt])
        XCTAssertTrue(decoded.hasActiveMixer)

        // Tolerant decode: partial point missing newer optional fields still decodes with defaults.
        let partialJSON = #"{"colorPoints":[{"targetHue":140,"hue":20}]}"#.data(using: .utf8)!
        let partial = try XCTUnwrap(EditRecipe.decodeSaved(partialJSON))
        XCTAssertEqual(partial.colorPoints?.count, 1)
        XCTAssertEqual(partial.colorPoints?.first?.targetHue ?? -1, 140, accuracy: 1e-6)
        XCTAssertEqual(partial.colorPoints?.first?.hue ?? 0, 20, accuracy: 1e-6)
        XCTAssertEqual(partial.colorPoints?.first?.range ?? 0, 50, accuracy: 1e-6)

        // Older recipe without colorPoints decodes cleanly with nil.
        let legacyJSON = #"{"exposure":25}"#.data(using: .utf8)!
        let legacy = try XCTUnwrap(EditRecipe.decodeSaved(legacyJSON))
        XCTAssertNil(legacy.colorPoints)
        XCTAssertFalse(legacy.hasActiveMixer)
    }
}
