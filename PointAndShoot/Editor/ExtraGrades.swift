import CoreImage
import Foundation
import Vision

/// The editor's Lightroom-style extras, for every look: colour grading (a tint each for
/// shadows, midtones and highlights), a parametric tone curve, dehaze, and sky / subject
/// masks with their own exposure and saturation. Each is off at 0 and can be hidden in
/// Preferences → Processing → Editor Controls.
enum ExtraGrades {
    // MARK: Curve + colour grading (one cube)

    struct GradeParams: Hashable {
        var curve: [Double]          // highlights, lights, darks, shadows: −1…1
        var tints: [Double]          // shadow hue°, amount, mid hue°, amount, highlight hue°, amount (0…1)
        var pointRGB: [CurvePoint]? = nil
        var pointR: [CurvePoint]? = nil
        var pointG: [CurvePoint]? = nil
        var pointB: [CurvePoint]? = nil

        var isIdentity: Bool {
            curve.allSatisfy { $0 == 0 }
                && stride(from: 1, to: tints.count, by: 2).allSatisfy { tints[$0] == 0 }
                && ToneCurveMath.isIdentity(pointRGB)
                && ToneCurveMath.isIdentity(pointR)
                && ToneCurveMath.isIdentity(pointG)
                && ToneCurveMath.isIdentity(pointB)
        }
    }

    static let cubeSize = 33
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let lock = NSLock()
    private static var cache: [GradeParams: Data] = [:]

    /// The parametric curve (Lightroom's Highlights / Lights / Darks / Shadows) on encoded
    /// values: smooth bumps that leave black and white where they are, kept monotone.
    static func curve(_ x: Double, _ p: [Double]) -> Double {
        let regions: [(c: Double, w: Double)] = [(0.85, 0.12), (0.62, 0.14), (0.38, 0.14), (0.15, 0.12)]
        var y = x
        for (k, r) in regions.enumerated() where p[k] != 0 {
            y += 0.15 * p[k] * exp(-pow((x - r.c) / r.w, 2)) * 4 * x * (1 - x)
        }
        return min(max(y, 0), 1)
    }

    /// A luminance-neutral tint for a hue (degrees): the hue's colour minus its luminance.
    static func tint(hue: Double) -> (Double, Double, Double) {
        let h = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let x = 1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)
        let rgb: (Double, Double, Double)
        switch Int(h) {
        case 0: rgb = (1, x, 0)
        case 1: rgb = (x, 1, 0)
        case 2: rgb = (0, 1, x)
        case 3: rgb = (0, x, 1)
        case 4: rgb = (x, 0, 1)
        default: rgb = (1, 0, x)
        }
        let y = 0.2126 * rgb.0 + 0.7152 * rgb.1 + 0.0722 * rgb.2
        return (rgb.0 - y, rgb.1 - y, rgb.2 - y)
    }

    static func gradeCube(_ p: GradeParams) -> Data {
        lock.lock()
        if let d = cache[p] { lock.unlock(); return d }
        lock.unlock()
        let n = cubeSize
        let step = 1.0 / Double(n - 1)
        // Monotone parametric curve table (running max), followed by the master RGB point
        // curve and per-channel R/G/B point curves, then per-region luminance tints.
        var base = [Double](repeating: 0, count: n)
        var last = 0.0
        for i in 0..<n { last = max(last, curve(Double(i) * step, p.curve)); base[i] = last }
        if !ToneCurveMath.isIdentity(p.pointRGB), let pts = p.pointRGB {
            let spline = ToneCurveMath.Spline(points: pts)
            for i in 0..<n { base[i] = spline.evaluate(base[i]) }
        }
        func applyChannel(_ pts: [CurvePoint]?, to src: [Double]) -> [Double] {
            guard !ToneCurveMath.isIdentity(pts), let pts else { return src }
            let spline = ToneCurveMath.Spline(points: pts)
            return src.map { spline.evaluate($0) }
        }
        let tableR = applyChannel(p.pointR, to: base)
        let tableG = applyChannel(p.pointG, to: base)
        let tableB = applyChannel(p.pointB, to: base)

        let ts = tint(hue: p.tints[0]), tm = tint(hue: p.tints[2]), th = tint(hue: p.tints[4])
        let ks = 0.18 * p.tints[1], km = 0.12 * p.tints[3], kh = 0.18 * p.tints[5]
        let hasTints = ks != 0 || km != 0 || kh != 0
        var cube = [Float](repeating: 1, count: n * n * n * 4)
        var o = 0
        if !hasTints {
            // Fast path for pure tone-curve drags (no colour-grading tints): skip 35,937
            // luminance and smoothstep calculations per drag frame.
            let fR = tableR.map { Float(min(max($0, 0), 1)) }
            let fG = tableG.map { Float(min(max($0, 0), 1)) }
            let fB = tableB.map { Float(min(max($0, 0), 1)) }
            for b in 0..<n {
                let fb = fB[b]
                for g in 0..<n {
                    let fg = fG[g]
                    for r in 0..<n {
                        cube[o] = fR[r]
                        cube[o + 1] = fg
                        cube[o + 2] = fb
                        o += 4
                    }
                }
            }
        } else {
            func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
                let t = min(max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t)
            }
            for b in 0..<n {
                let cb = tableB[b]
                let yb = 0.0722 * cb
                for g in 0..<n {
                    let cg = tableG[g]
                    let ygb = 0.7152 * cg + yb
                    for r in 0..<n {
                        let cr = tableR[r]
                        let y = 0.2126 * cr + ygb
                        let ws = 1 - smooth(0, 0.6, y), wh = smooth(0.4, 1, y), wm = max(0, 1 - ws - wh)
                        cube[o] = Float(min(max(cr + ws * ks * ts.0 + wm * km * tm.0 + wh * kh * th.0, 0), 1))
                        cube[o + 1] = Float(min(max(cg + ws * ks * ts.1 + wm * km * tm.1 + wh * kh * th.1, 0), 1))
                        cube[o + 2] = Float(min(max(cb + ws * ks * ts.2 + wm * km * tm.2 + wh * kh * th.2, 0), 1))
                        o += 4
                    }
                }
            }
        }
        let data = cube.withUnsafeBufferPointer { Data(buffer: $0) }
        lock.lock()
        if cache.count > 16 { cache.removeAll() }
        cache[p] = data
        lock.unlock()
        return data
    }

    static func applyGrade(_ image: CIImage, _ p: GradeParams) -> CIImage {
        guard !p.isIdentity else { return image }
        return image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": cubeSize,
            "inputCubeData": gradeCube(p),
            "inputColorSpace": colorSpace,
        ])
    }

    // MARK: Local Tone

    /// How strongly Local Tone compresses (at full strength): each region's brightness moves
    /// toward the picture's average by this fraction, in stops. 0.6: an area 3 stops under the
    /// average comes up 1.8, a sky 3 over comes down 1.8. Display-referred input is already
    /// compressed by about a gamma of 1/2.2, so it takes 0.45 of that.
    static let localToneStrength = 0.6
    static let localToneDisplayScale = 0.45
    /// The regions' brightness is averaged as L^p (p small ≈ a log average), so a bright sky
    /// doesn't swamp the shade beside it.
    static let localTonePower = 0.25
    /// Blur radii (per mille of the long side): a wide one for the scene's large areas, a
    /// narrower one, averaged in, so the halo along a hard edge stays narrow.
    static let localToneRadii: (wide: CGFloat, near: CGFloat) = (60, 15)
    /// Never more than this many stops either way.
    static let localToneLimit = 2.5

    /// The gain Local Tone gives a region whose own (L^p-averaged) brightness is `region`,
    /// in a picture whose average is `average` (both linear luminance): (average / region)^k.
    /// The reference the GPU path is tested against.
    static func localToneGain(region: Double, average: Double, amount: Double, sceneLinear: Bool) -> Double {
        let k = amount * localToneStrength * (sceneLinear ? 1 : localToneDisplayScale)
        let g = pow(average / max(region, 1e-4), k)
        return min(max(g, pow(2, -localToneLimit)), pow(2, localToneLimit))
    }

    /// Local Tone, 0…1: dodging and burning, the way a printer holds back the shade and burns
    /// in the sky (and what Apple's local tone mapping does, under our control). Each area is
    /// brightened or darkened toward the picture's average by its blurred brightness, so big
    /// areas move and fine detail and local contrast stay. Works on linear light: scene light
    /// before the film (the film then prints it like any exposure) or display-referred.
    /// Built from stock filters only: luminance^p → two blurs → ^(−k/p) × average^(k/p).
    static func localTone(_ image: CIImage, amount: Double, sceneLinear: Bool, unit: CGFloat) -> CIImage {
        guard amount > 0 else { return image }
        let bounds = image.extent
        let p = localTonePower
        let k = amount * localToneStrength * (sceneLinear ? 1 : localToneDisplayScale)
        let y = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        // Luminance in every channel, alpha 1, floored (no zero to a negative power), ^p.
        let lum = image
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": y, "inputGVector": y, "inputBVector": y,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: 1e-4, y: 1e-4, z: 1e-4, w: 1),
                "inputMaxComponents": CIVector(x: 1e4, y: 1e4, z: 1e4, w: 1),
            ])
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": p])
        let edge = lum.clampedToExtent()
        let wide = edge.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: localToneRadii.wide * unit])
        let near = edge.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: localToneRadii.near * unit])
        let region = wide.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: near, kCIInputTimeKey: 0.5,
        ]).cropped(to: bounds)
        let average = lum.applyingFilter("CIAreaAverage", parameters: [
            kCIInputExtentKey: CIVector(cgRect: bounds),
        ]).clampedToExtent().cropped(to: bounds)
        let lo = CGFloat(pow(2, -localToneLimit)), hi = CGFloat(pow(2, localToneLimit))
        let gain = region.applyingFilter("CIGammaAdjust", parameters: ["inputPower": -k / p])
            .applyingFilter("CIMultiplyCompositing", parameters: [
                kCIInputBackgroundImageKey: average.applyingFilter("CIGammaAdjust", parameters: ["inputPower": k / p]),
            ])
            .applyingFilter("CIColorClamp", parameters: [
                "inputMinComponents": CIVector(x: lo, y: lo, z: lo, w: 1),
                "inputMaxComponents": CIVector(x: hi, y: hi, z: hi, w: 1),
            ])
        return image.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: gain])
            .cropped(to: bounds)
    }

    // MARK: Brilliance

    /// Five-point perceptual sRGB curve for Brilliance (`amount` in −1…1): anchors black (0)
    /// and white (1) while lifting (+) or deepening (−) shadows and midtones smoothly.
    static func brillianceCurve(amount rawAmount: Double) -> [CGPoint] {
        let b = min(max(rawAmount, -1), 1)
        if b >= 0 {
            return [
                CGPoint(x: 0.00, y: 0.00),
                CGPoint(x: 0.25, y: 0.25 + 0.045 * b),
                CGPoint(x: 0.50, y: 0.50 + 0.055 * b),
                CGPoint(x: 0.75, y: 0.75 + 0.020 * b),
                CGPoint(x: 1.00, y: 1.00),
            ]
        } else {
            let k = -b
            return [
                CGPoint(x: 0.00, y: 0.00),
                CGPoint(x: 0.25, y: 0.25 - 0.065 * k),
                CGPoint(x: 0.50, y: 0.50 - 0.060 * k),
                CGPoint(x: 0.75, y: 0.75 - 0.025 * k),
                CGPoint(x: 1.00, y: 1.00),
            ]
        }
    }

    /// Smart tone, like iPhone Photos (−1…1):
    /// - Positive: region-aware shadow lift + highlight recovery, a smooth perceptual midtone
    ///   lift with anchored black/white, and subtle wide-radius local contrast so lifted
    ///   shadows stay crisp instead of flat.
    /// - Negative: deepens shadows and midtones for a denser, moodier look.
    /// At 0, returns the input unchanged.
    static func brilliance(_ image: CIImage, amount rawAmount: Double, unit: CGFloat) -> CIImage {
        let b = min(max(rawAmount, -1), 1)
        guard b != 0 else { return image }
        let bounds = image.extent
        let highlightAmount = b > 0 ? 1.0 - 0.55 * b : 1.0
        let shadowAmount = b > 0 ? 0.72 * b : 0.65 * b
        var out = image.applyingFilter("CIHighlightShadowAdjust", parameters: [
            "inputHighlightAmount": highlightAmount,
            "inputShadowAmount": shadowAmount,
            "inputRadius": max(1, 18 * unit),
        ])
        let pts = brillianceCurve(amount: b)
        out = out
            .applyingFilter("CILinearToSRGBToneCurve")
            .applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: pts[0].x, y: pts[0].y),
                "inputPoint1": CIVector(x: pts[1].x, y: pts[1].y),
                "inputPoint2": CIVector(x: pts[2].x, y: pts[2].y),
                "inputPoint3": CIVector(x: pts[3].x, y: pts[3].y),
                "inputPoint4": CIVector(x: pts[4].x, y: pts[4].y),
            ])
            .applyingFilter("CISRGBToneCurveToLinear")
        if b > 0 {
            out = out.clampedToExtent()
                .applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: max(1, 38 * unit),
                    kCIInputIntensityKey: 0.28 * b,
                ])
        }
        return out.cropped(to: bounds)
    }

    // MARK: Dehaze

    /// −1…1. Clearing: wide-radius local contrast, a deeper black point and a little more
    /// colour (haze is low contrast, lifted and grey). Adding: a pale blue-grey veil.
    static func dehaze(_ image: CIImage, amount d: Double, unit: CGFloat) -> CIImage {
        guard d != 0 else { return image }
        let bounds = image.extent
        if d > 0 {
            let k = CGFloat(d)
            return image
                .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 70 * unit, kCIInputIntensityKey: 0.75 * k])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 1 + 0.03 * k, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 1 + 0.03 * k, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 1 + 0.03 * k, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: -0.012 * k, y: -0.012 * k, z: -0.012 * k, w: 0),
                ])
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + 0.25 * k])
                .cropped(to: bounds)
        }
        let k = CGFloat(-d) * 0.4
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1 - k, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 1 - k, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 1 - k, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0.30 * k, y: 0.33 * k, z: 0.38 * k, w: 0),
        ])
    }

    // MARK: Masks

    /// Exposure (stops) and saturation (−1…1) inside a mask.
    static func adjust(_ image: CIImage, mask: CIImage, exposure: Double, saturation: Double) -> CIImage {
        guard exposure != 0 || saturation != 0 else { return image }
        var adjusted = image
        if exposure != 0 { adjusted = adjusted.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: exposure]) }
        if saturation != 0 {
            adjusted = adjusted.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + saturation])
        }
        return adjusted.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask,
        ]).cropped(to: image.extent)
    }

    private static let skyLock = NSLock()
    private static var skyCubeData: Data?

    /// How sky-like a colour is (sRGB): bright, and blue or neutral rather than warm
    /// (skin, sunlit walls) or green (foliage).
    private static func skyCube() -> Data {
        skyLock.lock(); defer { skyLock.unlock() }
        if let d = skyCubeData { return d }
        let n = 16, step = 1.0 / Double(n - 1)
        func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
            let t = min(max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t)
        }
        var cube = [Float](repeating: 1, count: n * n * n * 4)
        var o = 0
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let R = Double(r) * step, G = Double(g) * step, B = Double(b) * step
                    let y = 0.2126 * R + 0.7152 * G + 0.0722 * B
                    let bright = smooth(0.3, 0.65, y)
                    let notWarm = max(0, min(1, 1 - (R - B - 0.08) * 6))
                    let notGreen = max(0, min(1, 1 - (G - max(R, B) - 0.06) * 6))
                    let s = Float(bright * notWarm * notGreen)
                    cube[o] = s; cube[o + 1] = s; cube[o + 2] = s
                    o += 4
                }
            }
        }
        let d = cube.withUnsafeBufferPointer { Data(buffer: $0) }
        skyCubeData = d
        return d
    }

    /// Where the sky is: sky-coloured, towards the top, softened.
    static func skyMask(_ image: CIImage, unit: CGFloat) -> CIImage {
        let e = image.extent
        let colour = image.applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": 16, "inputCubeData": skyCube(), "inputColorSpace": colorSpace,
        ])
        let fall = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: e.midX, y: e.maxY - e.height * 0.2),
            "inputPoint1": CIVector(x: e.midX, y: e.maxY - e.height * 0.75),
            "inputColor0": CIColor(red: 1, green: 1, blue: 1),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0),
        ])!.outputImage!.cropped(to: e)
        return colour
            .applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: fall])
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(10 * unit))
            .cropped(to: e)
    }

    /// The main subject (people, animals, objects in front), from Vision's foreground
    /// instance mask (iOS 17), worked out once per source image and framing and cached.
    /// nil where Vision can't (the simulator, nothing found).
    static func subjectMask(source: CIImage, framed image: CIImage, key: String) -> CIImage? {
        maskLock.lock()
        let table = subjectMasks
        let entry = table.object(forKey: source) as? [String: Any]
        maskLock.unlock()
        if let entry, entry["key"] as? String == key {
            return (entry["mask"] as? CIImage).map { fit($0, to: image.extent) }
        }
        let mask = computeSubjectMask(image)
        maskLock.lock()
        table.setObject(["key": key, "mask": mask as Any] as NSDictionary, forKey: source)
        maskLock.unlock()
        return mask.map { fit($0, to: image.extent) }
    }

    private static let maskLock = NSLock()
    private static let subjectMasks = NSMapTable<CIImage, NSDictionary>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    private static func fit(_ mask: CIImage, to e: CGRect) -> CIImage {
        let m = mask.extent
        guard m.width > 0, m.height > 0 else { return mask }
        return mask
            .transformed(by: CGAffineTransform(translationX: -m.minX, y: -m.minY))
            .transformed(by: CGAffineTransform(scaleX: e.width / m.width, y: e.height / m.height))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
            .cropped(to: e)
    }

    private static func computeSubjectMask(_ image: CIImage) -> CIImage? {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return nil }
        let s = min(1, 768 / max(e.width, e.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let cg = EditPipeline.context.createCGImage(small, from: small.extent, format: .RGBA8, colorSpace: colorSpace)
        else { return nil }
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cg)
        do {
            try handler.perform([request])
            guard let result = request.results?.first else { return nil }
            let buffer = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
            // One channel: spread it to grey, opaque, so any blend reads it the same.
            return CIImage(cvPixelBuffer: buffer).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        } catch {
            Diag.error(.editor, "subject mask failed", error)
            return nil
        }
    }
}
