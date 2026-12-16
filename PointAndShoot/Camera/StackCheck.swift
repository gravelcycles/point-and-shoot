import CoreImage
import Foundation

/// Checks a merged stack against the camera's own first frame before it's saved: both DNGs
/// are developed plainly at a small size and their linear brightness compared, pixel by
/// pixel. The merge is the same exposure as frame 1, so the two should match (slope 1).
///
/// Why: on the phone, stacks came out several stops too bright, washed out to pale pink,
/// most often in dark scenes. The merged samples are the camera's pixel buffer, and nothing
/// says that buffer is in the DNG's units (the old guess divided only when the buffer
/// peaked above the white level, which a dark scene never does), or linear when the DNG
/// carries a LinearizationTable. This measures the result instead of guessing.
enum StackCheck {
    struct Fit: Equatable {
        /// candidate ≈ slope × reference + offset (linear light).
        var slope: Double
        var offset: Double
        var count: Int

        /// How far from a match: stops of slope, plus the offset (a lifted black).
        var error: Double { abs(log2(max(slope, 1e-6))) + abs(offset) * 20 }
        var isMatch: Bool { abs(log2(max(slope, 1e-6))) < 0.2 && abs(offset) < 0.01 }
        var line: String { String(format: "slope %.3f (%+.2f EV), offset %+.4f, %d px", slope, log2(max(slope, 1e-6)), offset, count) }
    }

    /// Least squares over pixels lit in the reference (not black, not near white) and not
    /// clipped in the candidate. nil with too few.
    static func fit(reference x: [Float], candidate y: [Float]) -> Fit? {
        guard x.count == y.count else { return nil }
        var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
        for i in x.indices {
            let a = Double(x[i]), b = Double(y[i])
            guard a.isFinite, b.isFinite, a > 0.002, a < 0.6, b < 0.95 else { continue }
            n += 1; sx += a; sy += b; sxx += a * a; sxy += a * b
        }
        guard n >= 100 else { return nil }
        let d = n * sxx - sx * sx
        guard d > 0 else { return nil }
        let slope = (n * sxy - sx * sy) / d
        return Fit(slope: slope, offset: (sy - slope * sx) / n, count: Int(n))
    }

    /// The power of two the candidate's samples are off by (divide them by it), or 1 when
    /// the slope is within half a stop of a match or makes no sense.
    static func unitFactor(slope: Double) -> Double {
        guard slope.isFinite, slope > 0 else { return 1 }
        let l = log2(slope)
        guard abs(l) >= 0.5, abs(l) <= 6 else { return 1 }
        return pow(2, l.rounded())
    }

    private static let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
        .cacheIntermediates: false,
    ])

    /// A DNG developed plainly (no boost, tone mapping, sharpening or noise reduction), as
    /// linear luminance about `side` px on its long side. nil if it doesn't develop.
    static func luminance(of dng: Data, side: CGFloat = 192) -> [Float]? {
        guard let f = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else { return nil }
        let native = f.nativeSize
        guard native.width > 0, native.height > 0 else { return nil }
        f.isDraftModeEnabled = true
        f.scaleFactor = Float(min(1, 4 * side / max(native.width, native.height)))
        f.boostAmount = 0
        f.extendedDynamicRangeAmount = 0
        if f.isLocalToneMapSupported { f.localToneMapAmount = 0 }
        if f.isSharpnessSupported { f.sharpnessAmount = 0 }
        if f.isLuminanceNoiseReductionSupported { f.luminanceNoiseReductionAmount = 0 }
        if f.isColorNoiseReductionSupported { f.colorNoiseReductionAmount = 0 }
        guard var image = f.outputImage, !image.extent.isEmpty, image.extent.width.isFinite else { return nil }
        let s = side / max(image.extent.width, image.extent.height)
        image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let w = Int(image.extent.width.rounded(.down)), h = Int(image.extent.height.rounded(.down))
        guard w > 8, h > 8, let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        var px = [Float](repeating: 0, count: w * h * 4)
        context.render(image, toBitmap: &px, rowBytes: w * 16,
                       bounds: CGRect(x: image.extent.minX, y: image.extent.minY, width: CGFloat(w), height: CGFloat(h)),
                       format: .RGBAf, colorSpace: space)
        var luma = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let r: Float = px[4 * i], g: Float = px[4 * i + 1], b: Float = px[4 * i + 2]
            luma[i] = 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return luma
    }
}
