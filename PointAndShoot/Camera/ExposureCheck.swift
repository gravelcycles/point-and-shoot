import AVFoundation
import CoreVideo
import ImageIO

/// Over/under exposure warnings, measured honestly.
///
/// iOS gives an app only Apple's processed video live, never the sensor, so the live warning
/// says what the *video* shows: highlights blown to white, or most of the frame near black.
/// It doesn't claim to know what the RAW holds. The truth arrives with each shot: the RAW's
/// own sensor values are counted against the file's white level (`RawExposureCheck`), shown
/// in the viewer and logged next to the live reading so the live thresholds can be tuned.

/// What the live video shows, from a small sRGB-encoded copy of the frame.
struct LiveExposureStats: Equatable {
    /// Share of pixels with any channel at (or within a hair of) white.
    var clipped: Double = 0
    /// Share of pixels whose luma is near black.
    var crushed: Double = 0

    /// A channel at or above this (of 255) counts as blown.
    static let clipLevel: UInt8 = 250
    /// Luma at or below this (of 255) counts as crushed: ~2.4% of white.
    static let crushLevel: Double = 6

    /// Counts over an RGBA8 bitmap (sRGB-encoded, any row order).
    static func measure(rgba: UnsafeBufferPointer<UInt8>, pixels: Int) -> LiveExposureStats {
        guard pixels > 0, rgba.count >= pixels * 4 else { return LiveExposureStats() }
        var clipped = 0, crushed = 0
        var i = 0
        for _ in 0..<pixels {
            let r = rgba[i], g = rgba[i + 1], b = rgba[i + 2]
            if max(r, g, b) >= clipLevel { clipped += 1 }
            let luma = 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
            if luma <= crushLevel { crushed += 1 }
            i += 4
        }
        return LiveExposureStats(clipped: Double(clipped) / Double(pixels),
                                 crushed: Double(crushed) / Double(pixels))
    }
}

/// The badge on the EV readout: highlights blowing out (▲) and/or the frame mostly black (▼).
/// Hysteresis keeps it from flickering on a scene that sits at a threshold.
struct ExposureWarning: Equatable {
    var over = false
    var under = false

    var isEmpty: Bool { !over && !under }

    /// Enter / leave thresholds (shares of the frame).
    static let overOn = 0.02, overOff = 0.01
    static let underOn = 0.45, underOff = 0.35

    func next(_ s: LiveExposureStats) -> ExposureWarning {
        ExposureWarning(over: over ? s.clipped >= Self.overOff : s.clipped >= Self.overOn,
                        under: under ? s.crushed >= Self.underOff : s.crushed >= Self.underOn)
    }
}

/// What the RAW itself recorded: the share of the frame clipped at the sensor, and how far
/// below clipping the picture's middle sits. Measured from the capture's sensor buffer
/// (`AVCapturePhoto.pixelBuffer`) against the DNG's black and white levels.
struct RawExposureCheck: Equatable {
    /// Share of 2×2 cells with any sample at the white level (Bayer), or of pixels with any
    /// channel there (linear RGB, ProRAW).
    var clipped: Double
    /// Median green (or luminance) in stops below the clip level.
    var medianStopsUnder: Double
    /// For the log: the levels used and the brightest sample seen (a check that the buffer
    /// and the file agree on units).
    var black: Double
    var white: Double
    var maxSample: Double

    /// Shown in the viewer at or above this share.
    static let clippedFlag = 0.01
    /// Shown as dark when the middle of the picture sits this far below clipping. A normal
    /// exposure puts mid-grey ~3–4 stops under; 6.5 is ~2½–3 stops under-exposed.
    static let darkFlag = 6.5

    var flagsClipped: Bool { clipped >= Self.clippedFlag }
    var flagsDark: Bool { medianStopsUnder >= Self.darkFlag }

    /// A sample at or above `black + clipFraction·(white − black)` counts as clipped.
    static let clipFraction = 0.98

    /// One Bayer mosaic (16-bit containers). Every `step`-th 2×2 cell in each direction.
    static func measureBayer(_ base: UnsafeRawPointer, width: Int, height: Int, rowBytes: Int,
                             black: Double, white: Double, step: Int = 4) -> RawExposureCheck? {
        guard width >= 2, height >= 2, white > black else { return nil }
        let clipAt = black + clipFraction * (white - black)
        var cells = 0, clipped = 0
        var maxSample: UInt16 = 0
        var greens: [Float] = []
        greens.reserveCapacity((width / (2 * step) + 1) * (height / (2 * step) + 1))
        var y = 0
        while y + 1 < height {
            let row0 = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt16.self)
            let row1 = base.advanced(by: (y + 1) * rowBytes).assumingMemoryBound(to: UInt16.self)
            var x = 0
            while x + 1 < width {
                let a = row0[x], b = row0[x + 1], c = row1[x], d = row1[x + 1]
                let hi = max(max(a, b), max(c, d))
                maxSample = max(maxSample, hi)
                if Double(hi) >= clipAt { clipped += 1 }
                // Whatever the CFA phase, a 2×2 cell holds two greens on a diagonal; the
                // mean of all four is a fair luminance stand-in for the median.
                let mean = (Double(a) + Double(b) + Double(c) + Double(d)) / 4
                greens.append(Float(mean - black))
                cells += 1
                x += 2 * step
            }
            y += 2 * step
        }
        guard cells > 0 else { return nil }
        return RawExposureCheck(clipped: Double(clipped) / Double(cells),
                                medianStopsUnder: stopsUnder(median(&greens), range: white - black),
                                black: black, white: white, maxSample: Double(maxSample))
    }

    /// Linear RGBA, 16 bits a channel (ProRAW's buffer).
    static func measureRGBA16(_ base: UnsafeRawPointer, width: Int, height: Int, rowBytes: Int,
                              black: Double, white: Double, step: Int = 8) -> RawExposureCheck? {
        guard width >= 1, height >= 1, white > black else { return nil }
        let clipAt = black + clipFraction * (white - black)
        var count = 0, clipped = 0
        var maxSample: UInt16 = 0
        var lumas: [Float] = []
        var y = 0
        while y < height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt16.self)
            var x = 0
            while x < width {
                let r = row[x * 4], g = row[x * 4 + 1], b = row[x * 4 + 2]
                let hi = max(r, g, b)
                maxSample = max(maxSample, hi)
                if Double(hi) >= clipAt { clipped += 1 }
                let luma = 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
                lumas.append(Float(luma - black))
                count += 1
                x += step
            }
            y += step
        }
        guard count > 0 else { return nil }
        return RawExposureCheck(clipped: Double(clipped) / Double(count),
                                medianStopsUnder: stopsUnder(median(&lumas), range: white - black),
                                black: black, white: white, maxSample: Double(maxSample))
    }

    static func stopsUnder(_ level: Float, range: Double) -> Double {
        let clip = clipFraction * range
        return log2(clip / max(Double(level), range / 65_536))
    }

    private static func median(_ v: inout [Float]) -> Float {
        guard !v.isEmpty else { return 0 }
        let k = v.count / 2
        // Partial selection is plenty for ~200k values once per shot.
        v.sort()
        return v[k]
    }

    var logLine: String {
        String(format: "RAW exposure: %.2f%% clipped, middle %.1f stops under clipping (black %.0f, white %.0f, brightest %.0f)",
               clipped * 100, medianStopsUnder, black, white, maxSample)
    }
}

extension RawExposureCheck {
    /// Measures a RAW capture. `fileData` is the DNG (for its black and white levels).
    static func measure(_ photo: AVCapturePhoto, fileData: Data?) -> RawExposureCheck? {
        guard photo.isRawPhoto, let buffer = photo.pixelBuffer else { return nil }
        let levels = fileData.flatMap(dngLevels)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(buffer) == 0, let base = CVPixelBufferGetBaseAddress(buffer) else {
            Diag.log(.capture, "RAW exposure: buffer \(fourCC(CVPixelBufferGetPixelFormatType(buffer))) not measured (planar)")
            return nil
        }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let bytesPerPixel = width > 0 ? rowBytes / width : 0
        if AVCapturePhotoOutput.isBayerRAWPixelFormat(format) || bytesPerPixel == 2 {
            let white = levels?.white ?? 16_383
            return measureBayer(base, width: width, height: height, rowBytes: rowBytes,
                                black: levels?.black ?? 0, white: white)
        }
        if bytesPerPixel >= 8 {
            return measureRGBA16(base, width: width, height: height, rowBytes: rowBytes,
                                 black: levels?.black ?? 0, white: levels?.white ?? 65_535)
        }
        Diag.log(.capture, "RAW exposure: buffer \(fourCC(format)) (\(bytesPerPixel) B/px) not measured")
        return nil
    }

    /// The DNG's black (mean of its pattern) and white levels.
    static func dngLevels(_ data: Data) -> (black: Double, white: Double)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any],
              let dng = props[kCGImagePropertyDNGDictionary as String] as? [String: Any] else { return nil }
        func number(_ v: Any?) -> Double? {
            if let n = v as? NSNumber { return n.doubleValue }
            if let a = v as? [NSNumber], !a.isEmpty { return a.map(\.doubleValue).reduce(0, +) / Double(a.count) }
            return nil
        }
        guard let white = number(dng[kCGImagePropertyDNGWhiteLevel as String]) else { return nil }
        return (number(dng[kCGImagePropertyDNGBlackLevel as String]) ?? 0, white)
    }

    static func fourCC(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii) ?? "\(code)"
    }
}
