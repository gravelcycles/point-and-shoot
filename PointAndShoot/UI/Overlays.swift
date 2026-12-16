import SwiftUI

struct GridOverlay: View {
    var body: some View {
        Canvas { ctx, size in
            var path = Path()
            for i in 1...2 {
                let x = size.width * CGFloat(i) / 3
                let y = size.height * CGFloat(i) / 3
                path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height))
                path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y))
            }
            ctx.stroke(path, with: .color(.white.opacity(0.28)), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }
}

/// Cinema frame lines. `landscape` flips the guide when the phone is held sideways.
struct FrameLinesOverlay: View {
    let ratio: CGFloat
    let landscape: Bool

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            // Ratio is width/height in the held orientation.
            let target = landscape ? 1 / ratio : ratio
            let frame: CGSize = {
                if size.width / size.height > target {
                    return CGSize(width: size.height * target, height: size.height)
                }
                return CGSize(width: size.width, height: size.width / target)
            }()
            let rect = CGRect(x: (size.width - frame.width) / 2, y: (size.height - frame.height) / 2,
                              width: frame.width, height: frame.height)
            ZStack {
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: size))
                    p.addRect(rect)
                }
                .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                Path { p in p.addRect(rect) }
                    .stroke(Color.white.opacity(0.7), lineWidth: 1)
            }
        }
        .allowsHitTesting(false)
    }
}

struct LevelOverlay: View {
    let motion: MotionManager

    var body: some View {
        // Wrap into ±180° so upside-down / landscape buckets compare correctly.
        let tilt = (motion.tiltDegrees + 540).truncatingRemainder(dividingBy: 360) - 180
        let level = abs(tilt) < 0.8
        // Only shows up when you're trying to be level (within ~12°), so a deliberate
        // Dutch angle or a casual snap isn't nagged by a line across the frame.
        let near = abs(tilt) < 12
        ZStack {
            // Fixed reference (the camera)
            HStack(spacing: 80) {
                Rectangle().frame(width: 22, height: 1.5)
                Rectangle().frame(width: 22, height: 1.5)
            }
            .foregroundStyle(level ? Color.yellow : Color.white.opacity(0.75))
            .rotationEffect(.degrees(motion.bucket))
            // World horizon
            Rectangle()
                .frame(width: level ? 124 : 72, height: 1.5)
                .foregroundStyle(level ? Color.yellow : Color.white.opacity(0.75))
                .rotationEffect(.radians(motion.angle))
        }
        .animation(.easeOut(duration: 0.15), value: level)
        .opacity(motion.isFlat || !near ? 0 : 1)
        .animation(.easeInOut(duration: 0.25), value: near)
        .allowsHitTesting(false)
    }
}

/// These wrappers read the fast-changing values inside their own bodies, so a histogram
/// update (≈6×/s) or meter tick (15×/s) redraws just the readout — not the whole camera
/// screen, which kept the main thread busy and made the controls feel sticky.
struct LiveHistogram: View {
    let camera: CameraController
    var body: some View { HistogramView(histogram: camera.histogram) }
}

struct LiveExposureMeter: View {
    let camera: CameraController
    var body: some View { ExposureMeter(offset: camera.meterOffset) }
}

extension Histogram.ClipFlags {
    /// Lightroom-style clipping indicator colour: white when all three channels clip,
    /// otherwise the additive combination of the clipped channels (R, G, B, Y, C, M).
    var indicatorColor: Color {
        if red && green && blue { return .white }
        return Color(red: red ? 1 : 0.12, green: green ? 1 : 0.12, blue: blue ? 1 : 0.12)
    }
}

/// Filled additive RGB + luma histogram with Lightroom-style shadow and highlight clipping
/// triangles at the top corners and subtle tone-zone dividers.
struct HistogramCanvas: View {
    let histogram: Histogram
    /// Show the Lightroom-style shadow/highlight clipping triangles in the top corners.
    var showClippingIndicators = true
    /// Opacity multiplier for the filled RGB body (lower when drawn behind the tone curve).
    var fillOpacity: Double = 0.55

    var body: some View {
        Canvas { ctx, size in
            // Subtle 5-zone dividers (Blacks · Shadows · Midtones · Highlights · Whites).
            var zones = Path()
            for i in 1..<5 {
                let x = size.width * CGFloat(i) / 5
                zones.move(to: CGPoint(x: x, y: 0))
                zones.addLine(to: CGPoint(x: x, y: size.height))
            }
            ctx.stroke(zones, with: .color(.white.opacity(0.08)), lineWidth: 0.5)

            guard histogram.luma.count > 1 else { return }

            // Scale by the interior peak so a huge clipped wall at 0 or 255 doesn't crush the
            // rest of the distribution; fall back to the full peak for solid-black/white frames.
            let interiorPeak = max(
                histogram.red.dropFirst().dropLast().max() ?? 0,
                histogram.green.dropFirst().dropLast().max() ?? 0,
                histogram.blue.dropFirst().dropLast().max() ?? 0,
                histogram.luma.dropFirst().dropLast().max() ?? 0)
            let fullPeak = max(
                histogram.red.max() ?? 0,
                histogram.green.max() ?? 0,
                histogram.blue.max() ?? 0,
                histogram.luma.max() ?? 0)
            let peak = max(interiorPeak > 0.0001 ? interiorPeak : fullPeak, 0.0001)

            // Leave a tiny top margin when clipping triangles are shown.
            let topPad: CGFloat = showClippingIndicators ? 8 : 2
            let h = max(1, size.height - topPad)

            func path(_ values: [Float], filled: Bool) -> Path {
                var p = Path()
                let n = values.count
                if filled { p.move(to: CGPoint(x: 0, y: size.height)) }
                for (i, v) in values.enumerated() {
                    let x = size.width * CGFloat(i) / CGFloat(n - 1)
                    let y = size.height - min(1, CGFloat(v / peak)) * h
                    if i == 0 && !filled { p.move(to: CGPoint(x: x, y: y)) }
                    else { p.addLine(to: CGPoint(x: x, y: y)) }
                }
                if filled {
                    p.addLine(to: CGPoint(x: size.width, y: size.height))
                    p.closeSubpath()
                }
                return p
            }

            // Additive filled RGB channels (R+G=Yellow, G+B=Cyan, R+B=Magenta, R+G+B=White).
            var rgbCtx = ctx
            rgbCtx.blendMode = .plusLighter
            rgbCtx.fill(path(histogram.red, filled: true), with: .color(Color(red: 1, green: 0.22, blue: 0.22).opacity(fillOpacity)))
            rgbCtx.fill(path(histogram.green, filled: true), with: .color(Color(red: 0.22, green: 1, blue: 0.28).opacity(fillOpacity)))
            rgbCtx.fill(path(histogram.blue, filled: true), with: .color(Color(red: 0.25, green: 0.52, blue: 1).opacity(fillOpacity)))

            // Crisp true-luminance outline on top.
            ctx.stroke(path(histogram.luma, filled: false), with: .color(.white.opacity(0.65)), lineWidth: 1)

            // Glowing edge bars so wall-clipping is immediately legible even at viewfinder size.
            if histogram.shadowClip.any {
                let edge = CGRect(x: 0, y: topPad, width: 2, height: h)
                ctx.fill(Path(edge), with: .color(histogram.shadowClip.indicatorColor.opacity(0.85)))
            }
            if histogram.highlightClip.any {
                let edge = CGRect(x: size.width - 2, y: topPad, width: 2, height: h)
                ctx.fill(Path(edge), with: .color(histogram.highlightClip.indicatorColor.opacity(0.85)))
            }

            if showClippingIndicators {
                // Top-left shadow clipping triangle, top-right highlight clipping triangle.
                let s: CGFloat = 7
                var leftTri = Path()
                leftTri.move(to: CGPoint(x: 1, y: 1))
                leftTri.addLine(to: CGPoint(x: 1 + s, y: 1))
                leftTri.addLine(to: CGPoint(x: 1, y: 1 + s))
                leftTri.closeSubpath()
                if histogram.shadowClip.any {
                    ctx.fill(leftTri, with: .color(histogram.shadowClip.indicatorColor))
                } else {
                    ctx.stroke(leftTri, with: .color(.white.opacity(0.28)), lineWidth: 0.8)
                }

                var rightTri = Path()
                rightTri.move(to: CGPoint(x: size.width - 1, y: 1))
                rightTri.addLine(to: CGPoint(x: size.width - 1 - s, y: 1))
                rightTri.addLine(to: CGPoint(x: size.width - 1, y: 1 + s))
                rightTri.closeSubpath()
                if histogram.highlightClip.any {
                    ctx.fill(rightTri, with: .color(histogram.highlightClip.indicatorColor))
                } else {
                    ctx.stroke(rightTri, with: .color(.white.opacity(0.28)), lineWidth: 0.8)
                }
            }
        }
    }
}

struct HistogramView: View {
    let histogram: Histogram
    var width: CGFloat = 124
    var height: CGFloat = 54

    var body: some View {
        HistogramCanvas(histogram: histogram)
            .frame(width: width, height: height)
            .padding(6)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.5))
            .allowsHitTesting(false)
    }
}

/// Light meter for manual exposure: how far the dialed exposure is from the meter.
struct ExposureMeter: View {
    let offset: Float

    var body: some View {
        let clamped = CGFloat(max(-3, min(3, offset)))
        VStack(spacing: 3) {
            ZStack {
                HStack(spacing: 0) {
                    ForEach(-3...3, id: \.self) { i in
                        Rectangle()
                            .frame(width: 1, height: i == 0 ? 9 : 5)
                            .frame(maxWidth: .infinity)
                    }
                }
                .foregroundStyle(.white.opacity(0.7))
                GeometryReader { geo in
                    let x = geo.size.width / 2 + clamped / 3 * (geo.size.width / 2 - geo.size.width / 14)
                    Triangle()
                        .fill(abs(offset) < 0.34 ? Color.yellow : Color.white)
                        .frame(width: 7, height: 5)
                        .position(x: x, y: -3)
                }
            }
            .frame(width: 120, height: 10)
            Text(Stops.evLabel(offset))
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.85))
        }
        .animation(.easeOut(duration: 0.12), value: offset)
        .allowsHitTesting(false)
    }
}

struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

/// Sun-on-a-track readout while dragging exposure on the viewfinder.
struct ExposureDragIndicator: View {
    let ev: Float

    var body: some View {
        let fraction = CGFloat((ev + 3) / 6)
        VStack(spacing: 6) {
            ZStack {
                Capsule().fill(Color.yellow.opacity(0.5)).frame(width: 1.5, height: 120)
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.yellow)
                    .offset(y: 60 - fraction * 120)
            }
            .frame(height: 130)
            Text(Stops.evLabel(ev))
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.yellow)
                .shadow(radius: 3)
        }
        .animation(.interactiveSpring(response: 0.2), value: ev)
    }
}

struct FocusReticle: View {
    let locked: Bool
    @State private var appeared = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3)
                .stroke(Color.yellow, lineWidth: 1.2)
                .frame(width: 72, height: 72)
            if locked {
                Text("AE/AF LOCK")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.yellow, in: Capsule())
                    .offset(y: -52)
            }
        }
        .scaleEffect(appeared ? 1 : 1.5)
        .opacity(appeared ? 1 : 0)
        .onAppear { withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { appeared = true } }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("focus.reticle")
    }
}

/// How far a batch (import, export, share, archive) has got: "Importing 3 of 12".
struct BatchProgress: Equatable {
    var verb: String
    var done: Int
    var total: Int
    var text: String { total > 1 ? "\(verb) \(min(done + 1, total)) of \(total)" : "\(verb)…" }
}

/// A batch's progress as a pill: what's happening, "x of N", and a bar.
struct ProgressPill: View {
    let progress: BatchProgress
    var body: some View {
        VStack(spacing: 6) {
            Text(progress.text)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
            if progress.total > 1 {
                ProgressView(value: Double(progress.done), total: Double(progress.total))
                    .tint(.tan)
                    .frame(width: 160)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("batch.progress")
    }
}

struct Toast: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .environment(\.colorScheme, .dark)
    }
}

extension Color {
    /// Chromagraph-style accent for library actions (export, keep) and dropdown selections.
    static let tan = Color(red: 0.80, green: 0.70, blue: 0.53)
}
