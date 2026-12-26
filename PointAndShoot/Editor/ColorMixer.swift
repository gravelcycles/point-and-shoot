import CoreGraphics
import CoreImage
import Foundation

/// A custom color point picked from the photo (eyedropper) or color wheel, with its own
/// Hue / Saturation / Luminance adjustments and selection Range.
struct ColorMixerPoint: Codable, Equatable, Identifiable, Hashable {
    var id: UUID = UUID()
    /// Target hue in degrees (0…360).
    var targetHue: Double = 0
    /// Target saturation in 0…1 (HSL/HSV).
    var targetSaturation: Double = 0.75
    /// Target luminance in 0…1 (recorded for display/swatch fidelity).
    var targetLuminance: Double = 0.5
    /// Hue shift (−100…100 → ±45°).
    var hue: Double = 0
    /// Saturation shift (−100…100).
    var saturation: Double = 0
    /// Luminance shift (−100…100).
    var luminance: Double = 0
    /// Selection width (10…100, default 50): lower = surgical single color, higher = broad family.
    var range: Double = 50

    /// True when at least one H/S/L adjustment moves pixels.
    var isActive: Bool {
        hue != 0 || saturation != 0 || luminance != 0
    }

    /// The target color after its own Hue / Saturation / Luminance shifts (for live UI swatches & wheel arrow).
    var shiftedHSL: (h: Double, s: Double, l: Double) {
        var h = (targetHue + (hue / 100) * 45).truncatingRemainder(dividingBy: 360)
        if h < 0 { h += 360 }
        let s = min(1, max(0, targetSaturation * (1 + saturation / 100)))
        let headroom = 1 - abs(2 * targetLuminance - 1) * 0.5
        let l = min(1, max(0, targetLuminance + (luminance / 100) * 0.42 * headroom))
        return (h, s, l)
    }

    /// Fills each saved point's missing keys from defaults, dropping only unreadable entries so
    /// adding fields in future app versions never fails decoding the whole recipe.
    static func tolerant(_ raw: [[String: Any]]) -> [[String: Any]] {
        guard let defaults = TolerantJSON.object(ColorMixerPoint()) else { return raw }
        return raw.compactMap { entry in
            let merged = TolerantJSON.merging(entry, over: defaults)
            guard JSONSerialization.isValidJSONObject(merged),
                  let data = try? JSONSerialization.data(withJSONObject: merged),
                  (try? JSONDecoder().decode(ColorMixerPoint.self, from: data)) != nil
            else { return nil }
            return merged
        }
    }
}

/// HSL color mixer baked into a 3D lookup table, so all 8 bands plus any custom picked
/// color points cost one GPU texture lookup per pixel. Works in sRGB (perceptual) space;
/// greys are left alone so skin, skies and foliage can be pushed without tinting neutrals.
enum ColorMixer {
    static let size = 32
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Editor-only preview overlay: desaturates everything outside the targeted band or point
    /// so the photographer sees which pixels are affected (never saved to `EditRecipe`).
    enum IsolateTarget: Equatable, Hashable {
        case band(ColorBand)
        case point(ColorMixerPoint)
    }

    /// A colour sampled from the pre-mixer photo by the eyedropper.
    struct Sample: Equatable {
        let r: Double
        let g: Double
        let b: Double
        /// Hue in degrees (0…360).
        let hue: Double
        /// HSL saturation (0…1).
        let saturation: Double
        /// HSL luminance (0…1).
        let luminance: Double
        /// Closest of the 8 classic bands by circular hue distance.
        let nearestBand: ColorBand
        /// True when the sampled patch is nearly grey/white/black (low chroma).
        var isNearNeutral: Bool { saturation < 0.06 }

        init(r: Double, g: Double, b: Double) {
            self.r = min(1, max(0, r))
            self.g = min(1, max(0, g))
            self.b = min(1, max(0, b))
            let (h, s, l) = ColorMixer.rgbToHSL(self.r, self.g, self.b)
            self.hue = h
            self.saturation = s
            self.luminance = l
            self.nearestBand = ColorMixer.nearestBand(forHue: h)
        }
    }

    /// Tiny sRGB CPU pixel buffer (top-left origin) baked once per pre-mixer grade so dragging
    /// the eyedropper samples 5×5 patches at 120 fps without touching the GPU.
    final class SampleBuffer: @unchecked Sendable {
        let width: Int
        let height: Int
        private let rgba: [UInt8]

        init(width: Int, height: Int, rgba: [UInt8]) {
            self.width = width
            self.height = height
            self.rgba = rgba
        }

        /// Renders `image` scaled down to `maxSide` into a top-left sRGB RGBA8 buffer.
        static func make(from image: CIImage, context: CIContext, maxSide: CGFloat = 256) -> SampleBuffer? {
            let e = image.extent
            guard !e.isInfinite, e.width >= 1, e.height >= 1 else { return nil }
            let scale = min(1, maxSide / max(e.width, e.height))
            let w = max(1, Int((e.width * scale).rounded()))
            let h = max(1, Int((e.height * scale).rounded()))
            let sx = CGFloat(w) / e.width
            let sy = CGFloat(h) / e.height
            let scaled = image
                .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            guard let cg = context.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: w, height: h),
                                                 format: .RGBA8, colorSpace: ColorMixer.colorSpace)
            else { return nil }
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            let ok = bytes.withUnsafeMutableBytes { ptr -> Bool in
                guard let base = ptr.baseAddress,
                      let ctx = CGContext(data: base, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: ColorMixer.colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                ctx.interpolationQuality = .none
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            return SampleBuffer(width: w, height: h, rgba: bytes)
        }

        /// Averages a `(2*radius+1)²` patch around normalized top-left point `(0…1, 0…1)`.
        func sample(at normalized: MaskPoint, radius: Int = 2) -> Sample? {
            guard width > 0, height > 0 else { return nil }
            let cx = min(width - 1, max(0, Int((normalized.x * Double(width)).rounded(.down))))
            let cy = min(height - 1, max(0, Int((normalized.y * Double(height)).rounded(.down))))
            let x0 = max(0, cx - radius), x1 = min(width - 1, cx + radius)
            let y0 = max(0, cy - radius), y1 = min(height - 1, cy + radius)
            var sr = 0.0, sg = 0.0, sb = 0.0, count = 0.0
            for y in y0...y1 {
                let row = y * width * 4
                for x in x0...x1 {
                    let idx = row + x * 4
                    sr += Double(rgba[idx]) / 255.0
                    sg += Double(rgba[idx + 1]) / 255.0
                    sb += Double(rgba[idx + 2]) / 255.0
                    count += 1
                }
            }
            guard count > 0 else { return nil }
            return Sample(r: sr / count, g: sg / count, b: sb / count)
        }
    }

    private struct CubeKey: Hashable {
        let bands: [Double]
        let points: [ColorMixerPoint]
        let isolate: IsolateTarget?
    }

    private static let lock = NSLock()
    private static var cache: [CubeKey: Data] = [:]

    /// Backwards-compatible entry point for 8-band mixer only.
    static func cube(for mixer: [Double]) -> Data {
        cube(for: mixer, points: nil, isolate: nil)
    }

    /// Builds or fetches the cached 3D LUT combining 8 classic bands, custom picked color points,
    /// and an optional Isolate preview overlay.
    static func cube(for mixer: [Double]?, points: [ColorMixerPoint]?, isolate: IsolateTarget? = nil) -> Data {
        let bands: [Double] = (mixer?.count == ColorBand.allCases.count * 3 && mixer?.contains { $0 != 0 } == true)
            ? mixer! : []
        let activePoints = (points ?? []).filter(\.isActive)
        let key = CubeKey(bands: bands, points: activePoints, isolate: isolate)

        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let data = build(bands: bands, points: activePoints, isolate: isolate)

        lock.lock()
        if cache.count > 32 { cache.removeAll() }
        cache[key] = data
        lock.unlock()
        return data
    }

    /// Shortest circular distance between two hues in degrees (0…180).
    static func hueDistance(_ a: Double, _ b: Double) -> Double {
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return d > 180 ? 360 - d : d
    }

    /// Closest of the 8 color bands to `hue` (in degrees, 0…360).
    static func nearestBand(forHue hue: Double) -> ColorBand {
        var best = ColorBand.red
        var bestDist = Double.greatestFiniteMagnitude
        for band in ColorBand.allCases {
            let d = hueDistance(hue, band.hue)
            if d < bestDist {
                bestDist = d
                best = band
            }
        }
        return best
    }

    /// Weight (0…1) of one classic `ColorBand` on a pixel with HSL `(hue, saturation)`.
    static func bandWeight(hue: Double, saturation: Double, band: ColorBand) -> Double {
        guard saturation > 0.0001 else { return 0 }
        let centers = ColorBand.allCases.map(\.hue)
        let (i, j, t) = neighbors(of: hue, centers: centers)
        let wHue: Double
        if i == band.rawValue {
            wHue = 1 - t
        } else if j == band.rawValue {
            wHue = t
        } else {
            return 0
        }
        return wHue * smoothstep(0.0, 0.12, saturation)
    }

    /// Weight (0…1) of a custom `ColorMixerPoint` on a pixel with HSL `(hue, saturation)`.
    static func pointWeight(hue: Double, saturation: Double, point: ColorMixerPoint) -> Double {
        guard saturation > 0.0001 else { return 0 }
        let clampedRange = min(100, max(10, point.range))
        // Range 10 -> ±14° (surgical), Range 50 -> ±38° (natural), Range 100 -> ±68° (broad).
        let hueRadius = 8.0 + (clampedRange / 100.0) * 60.0
        let dh = hueDistance(hue, point.targetHue)
        guard dh < hueRadius else { return 0 }
        let wH = smoothstep(hueRadius, 0.0, dh)

        // Neutral guard: keep pure greys neutral while still letting picks on muted colours work.
        let neutralRamp = min(0.10, max(0.03, point.targetSaturation * 0.5))
        let neutralGuard = smoothstep(0.0, neutralRamp, saturation)

        // Saturation match: tight at low Range, broad at high Range.
        let satRadius = 0.25 + (clampedRange / 100.0) * 0.95
        let ds = abs(saturation - point.targetSaturation)
        let wS = smoothstep(satRadius, satRadius * 0.2, ds)

        return wH * wS * neutralGuard
    }

    private static func build(bands m: [Double], points: [ColorMixerPoint], isolate: IsolateTarget?) -> Data {
        let n = size
        let centers = ColorBand.allCases.map(\.hue)
        let hasBands = m.count == ColorBand.allCases.count * 3
        let hasPoints = !points.isEmpty
        let step = 1.0 / Double(n - 1)
        var cube = [Float]()
        cube.reserveCapacity(n * n * n * 4)

        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    var rgb = (Double(r) * step, Double(g) * step, Double(b) * step)
                    let (h0, s0, l0) = rgbToHSL(rgb.0, rgb.1, rgb.2)
                    var h = h0, s = s0, l = l0
                    var modified = false

                    if s0 > 0.0001 {
                        if hasBands {
                            let (i, j, t) = neighbors(of: h, centers: centers)
                            func blend(_ k: Int) -> Double { (m[i * 3 + k] * (1 - t) + m[j * 3 + k] * t) / 100 }
                            // Fade the effect in with saturation so neutrals stay neutral. Full
                            // strength from 12% saturation (was 22%): on muted, film-graded photos
                            // most colours sit below that and the mixer barely did anything (the
                            // owner: "i can't see any difference when changing mixer").
                            let strength = smoothstep(0.0, 0.12, s)
                            h += blend(0) * 40 * strength
                            h = h.truncatingRemainder(dividingBy: 360)
                            if h < 0 { h += 360 }
                            s = min(1, max(0, s * (1 + blend(1) * strength)))
                            let headroom = 1 - abs(2 * l - 1) * 0.5
                            l = min(1, max(0, l + blend(2) * 0.4 * strength * headroom))
                            modified = true
                        }

                        if hasPoints {
                            // Evaluate every point against post-band (h, s) so multiple points combine smoothly.
                            let refH = h, refS = s
                            var dH = 0.0, satMul = 1.0, dL = 0.0
                            for p in points {
                                let w = pointWeight(hue: refH, saturation: refS, point: p)
                                guard w > 0.0001 else { continue }
                                dH += (p.hue / 100.0) * 45.0 * w
                                satMul *= max(0, 1 + (p.saturation / 100.0) * w)
                                dL += (p.luminance / 100.0) * 0.42 * w
                            }
                            if dH != 0 || satMul != 1 || dL != 0 {
                                h = (h + dH).truncatingRemainder(dividingBy: 360)
                                if h < 0 { h += 360 }
                                s = min(1, max(0, s * satMul))
                                let headroom = 1 - abs(2 * l - 1) * 0.5
                                l = min(1, max(0, l + dL * headroom))
                                modified = true
                            }
                        }

                        if modified {
                            rgb = hslToRGB(h, s, l)
                        }
                    }

                    // Editor-only Isolate overlay: keep targeted colours vivid, fade everything else
                    // to dimmed monochrome using the exact selection weight of this pixel.
                    if let isolate {
                        let isoW: Double
                        switch isolate {
                        case .band(let band):
                            isoW = bandWeight(hue: h0, saturation: s0, band: band)
                        case .point(let pt):
                            isoW = pointWeight(hue: h0, saturation: s0, point: pt)
                        }
                        let grey = (0.2126 * rgb.0 + 0.7152 * rgb.1 + 0.0722 * rgb.2) * 0.72
                        rgb = (
                            grey + (rgb.0 - grey) * isoW,
                            grey + (rgb.1 - grey) * isoW,
                            grey + (rgb.2 - grey) * isoW
                        )
                    }

                    cube.append(Float(rgb.0))
                    cube.append(Float(rgb.1))
                    cube.append(Float(rgb.2))
                    cube.append(1)
                }
            }
        }
        return cube.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// The two band centers a hue sits between, and how far along (0…1) it is.
    private static func neighbors(of hue: Double, centers: [Double]) -> (Int, Int, Double) {
        let count = centers.count
        for i in 0..<count {
            let start = centers[i]
            let end = i + 1 < count ? centers[i + 1] : centers[0] + 360
            let h = hue < start && i == count - 1 ? hue + 360 : hue
            if h >= start && h < end {
                return (i, (i + 1) % count, (h - start) / (end - start))
            }
        }
        return (0, 1, 0)
    }

    private static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let denom = b - a
        guard abs(denom) > 1e-12 else { return x >= b ? 1 : 0 }
        let t = min(1, max(0, (x - a) / denom))
        return t * t * (3 - 2 * t)
    }

    static func rgbToHSL(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let maxV = max(r, g, b), minV = min(r, g, b)
        let l = (maxV + minV) / 2
        let d = maxV - minV
        guard d > 1e-9 else { return (0, 0, l) }
        let s = l > 0.5 ? d / (2 - maxV - minV) : d / (maxV + minV)
        var h: Double
        if maxV == r {
            h = (g - b) / d + (g < b ? 6 : 0)
        } else if maxV == g {
            h = (b - r) / d + 2
        } else {
            h = (r - g) / d + 4
        }
        h *= 60
        return (h, s, l)
    }

    static func hslToRGB(_ h: Double, _ s: Double, _ l: Double) -> (Double, Double, Double) {
        guard s > 1e-9 else { return (l, l, l) }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        let hk = h / 360
        func channel(_ t0: Double) -> Double {
            var t = t0
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 1.0 / 2 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        return (channel(hk + 1.0 / 3), channel(hk), channel(hk - 1.0 / 3))
    }
}

/// Pure polar ↔ Cartesian geometry for the interactive Hue-Saturation color wheel.
/// 0° (Red) sits at 12 o'clock and increases clockwise (matching SwiftUI's AngularGradient
/// rotated by −90°). Radius 0 is neutral centre; radius 1 is full saturation at the rim.
enum ColorWheelMath {
    static func point(hue: Double, saturation: Double, center: CGPoint, radius: CGFloat) -> CGPoint {
        let clampedS = min(1, max(0, saturation))
        let rad = (hue - 90) * .pi / 180
        let r = CGFloat(clampedS) * radius
        return CGPoint(x: center.x + cos(rad) * r, y: center.y + sin(rad) * r)
    }

    static func hueSaturation(from point: CGPoint, center: CGPoint, radius: CGFloat) -> (hue: Double, saturation: Double) {
        guard radius > 0 else { return (0, 0) }
        let dx = Double(point.x - center.x)
        let dy = Double(point.y - center.y)
        let dist = hypot(dx, dy)
        let sat = min(1.0, dist / Double(radius))
        var deg = atan2(dy, dx) * 180 / .pi + 90
        if deg < 0 { deg += 360 }
        deg = deg.truncatingRemainder(dividingBy: 360)
        return (deg, sat)
    }
}
