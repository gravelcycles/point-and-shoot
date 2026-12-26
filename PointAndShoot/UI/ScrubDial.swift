import SwiftUI

/// A horizontal "jog wheel" of tick marks — the feel of a real camera's command dial.
/// Draws only visible ticks inside a `Canvas` so scrubbing stays 120 fps even on 101-tick
/// Focus/WB dials, cleans up cancelled drags via `@GestureState`, and respects Haptics settings.
struct ScrubDial: View {
    let count: Int
    let index: Int
    /// Label for a tick, or nil for an unlabeled minor tick.
    let label: (Int) -> String?
    let onChange: (Int) -> Void
    var accent: Color = .tan
    var haptics: Bool = true
    /// Optional double-tap reset action (e.g. Crop Straighten → 0°).
    var onReset: (() -> Void)? = nil
    /// A drag started (true) or ended (false), after its last `onChange`.
    var onEditingChanged: (Bool) -> Void = { _ in }

    @State private var position: CGFloat?
    @State private var startIndex = 0
    @GestureState private var dragging = false

    private let spacing: CGFloat = 13

    var body: some View {
        let current = position ?? CGFloat(index)
        ScrubDialCanvas(
            position: current,
            count: count,
            index: index,
            spacing: spacing,
            accent: accent,
            label: label
        )
        .overlay(alignment: .top) {
            Capsule().fill(accent).frame(width: 2.5, height: 24).offset(y: -3)
        }
        .mask(
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.18),
                .init(color: .black, location: 0.82),
                .init(color: .clear, location: 1),
            ], startPoint: .leading, endPoint: .trailing)
        )
        .contentShape(Rectangle())
        .highPriorityGesture(
            TapGesture(count: 2).onEnded {
                guard let onReset else { return }
                if haptics { Haptics.selectionChanged() }
                onReset()
            },
            including: onReset != nil ? .all : .subviews
        )
        .gesture(
            DragGesture(minimumDistance: onReset != nil ? 4 : 0)
                .updating($dragging) { _, state, _ in state = true }
                .onChanged { value in
                    if position == nil { startIndex = index; onEditingChanged(true) }
                    let p = clamp(CGFloat(startIndex) - value.translation.width / spacing)
                    position = p
                    let i = Int(p.rounded())
                    if i != index {
                        if haptics { Haptics.selectionChanged() }
                        onChange(i)
                    }
                }
                .onEnded { value in
                    let coast = CGFloat(startIndex) - value.predictedEndTranslation.width / spacing
                    let i = Int(clamp(coast).rounded())
                    if i != index {
                        if haptics { Haptics.selectionChanged() }
                        onChange(i)
                    }
                    onEditingChanged(false)
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { position = nil }
                }
        )
        .onChange(of: dragging) { _, active in
            // Gesture cancelled (interruption, edge swipe): settle cleanly instead of leaving
            // `onEditingChanged(true)` stuck (e.g. Crop fine grid).
            if !active, position != nil {
                onEditingChanged(false)
                position = nil
            }
        }
        .frame(height: 44)
    }

    private func clamp(_ v: CGFloat) -> CGFloat { min(max(v, 0), CGFloat(count - 1)) }
}

/// Animatable wrapper around `Canvas` so `withAnimation(.spring(...)) { position = nil }`
/// smoothly coasts and settles ticks at 120 fps instead of snapping on release.
private struct ScrubDialCanvas: View, Animatable {
    var position: CGFloat
    let count: Int
    let index: Int
    let spacing: CGFloat
    let accent: Color
    let label: (Int) -> String?

    var animatableData: CGFloat {
        get { position }
        set { position = newValue }
    }

    var body: some View {
        Canvas { context, size in
            guard count > 0 else { return }
            let centerX = size.width / 2
            let halfSpan = Int(ceil(size.width / (2 * spacing))) + 2
            let lo = max(0, Int(floor(position)) - halfSpan)
            let hi = min(count - 1, Int(ceil(position)) + halfSpan)
            guard lo <= hi else { return }
            for i in lo...hi {
                let x = centerX + (CGFloat(i) - position) * spacing
                let text = label(i)
                let selected = i == index
                let color: Color = selected ? accent : Color.white.opacity(text == nil ? 0.38 : 0.85)
                let tickW: CGFloat = text == nil ? 1 : 1.5
                let tickH: CGFloat = text == nil ? 9 : 16
                let rect = CGRect(x: x - tickW / 2, y: 0, width: tickW, height: tickH)
                context.fill(Path(rect), with: .color(color))
                if let text {
                    let resolved = context.resolve(
                        Text(text)
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(color)
                    )
                    context.draw(resolved, at: CGPoint(x: x, y: tickH + 5), anchor: .top)
                }
            }
        }
    }
}
