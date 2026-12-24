import SwiftUI

extension EnvironmentValues {
    /// An agent moves the controls. They glide and light up, so its moves can be followed.
    @Entry var isAutomated = false
}

private struct Automated: ViewModifier {
    let value: Double
    let tint: Color
    @Environment(\.isAutomated) private var isAutomated
    @State private var glow = 0.0

    func body(content: Content) -> some View {
        content
            .shadow(color: tint.opacity(glow), radius: 7)
            // Values arrive 20 times a second. The hand on a control must not feel any delay.
            .animation(isAutomated ? .smooth(duration: 0.25) : nil, value: value)
            .onChange(of: value) {
                guard isAutomated else { return }
                glow = 1
                withAnimation(.easeOut(duration: 0.9)) { glow = 0 }
            }
    }
}

/// Linear fader. Double-click resets it.
struct Fader: View {
    let name: String
    let value: Double
    let range: ClosedRange<Double>
    let reset: Double
    var axis: Axis = .vertical
    /// For vertical faders: the maximum sits at the bottom, as on DJ tempo sliders.
    var inverted = false
    var tint: Color = Theme.cap
    let onChange: (Double) -> Void

    private let capLength: CGFloat = 18

    var body: some View {
        GeometryReader { geo in
            let vertical = axis == .vertical
            let travel = max((vertical ? geo.size.height : geo.size.width) - capLength, 1)
            let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            let flipped = vertical && !inverted
            let offset = (flipped ? 1 - fraction : fraction) * travel + capLength / 2
            let middle = (vertical ? geo.size.width : geo.size.height) / 2

            ZStack {
                Capsule().fill(Theme.groove)
                    .frame(width: vertical ? 6 : nil, height: vertical ? nil : 6)
                RoundedRectangle(cornerRadius: 3).fill(Theme.cap)
                    .overlay(Rectangle().fill(tint).frame(width: vertical ? nil : 3, height: vertical ? 3 : nil))
                    .frame(width: vertical ? 32 : capLength, height: vertical ? capLength : 32)
                    .position(x: vertical ? middle : offset, y: vertical ? offset : middle)
                    .modifier(Automated(value: value, tint: tint))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { drag in
                let point = vertical ? drag.location.y : drag.location.x
                let raw = min(max((point - capLength / 2) / travel, 0), 1)
                let position = flipped ? 1 - raw : raw
                onChange(range.lowerBound + position * (range.upperBound - range.lowerBound))
            })
            .simultaneousGesture(TapGesture(count: 2).onEnded { onChange(reset) })
        }
        .adjustable(name, value: value, range: range, onChange: onChange)
        .help("\(name). Double-click to reset.")
    }
}

/// Rotary knob from -1 to 1. Drag up or down; a click on the knob or its name resets it.
struct Knob: View {
    let name: String
    let value: Double
    let tint: Color
    let help: String
    let onChange: (Double) -> Void

    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 2) {
            ZStack {
                Circle().trim(from: 0, to: 0.75)
                    .stroke(Theme.groove, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(135))
                Circle().trim(from: min(0.375, 0.375 + value * 0.375), to: max(0.375, 0.375 + value * 0.375))
                    .stroke(tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(135))
                Circle().fill(Color(white: 0.22)).padding(6)
                Capsule().fill(Theme.cap).frame(width: 3, height: 9).offset(y: -7)
                    .rotationEffect(.degrees(value * 135))
            }
            .frame(width: 36, height: 36)
            .modifier(Automated(value: value, tint: tint))
            Text(name).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        // One gesture tells clicks from drags, so releasing a small drag never resets the knob.
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { drag in
                guard dragStart != nil || hypot(drag.translation.width, drag.translation.height) >= 2 else { return }
                let start = dragStart ?? value
                dragStart = start
                onChange(min(max(start - drag.translation.height / 80, -1), 1))
            }
            .onEnded { _ in
                if dragStart == nil { onChange(0) }
                dragStart = nil
            })
        .adjustable(name, value: value, range: -1...1, onChange: onChange)
        .accessibilityAction { onChange(0) }
        .help("\(help) Drag up or down, click to reset.")
    }
}

private extension View {
    func adjustable(
        _ name: String, value: Double, range: ClosedRange<Double>, onChange: @escaping (Double) -> Void
    ) -> some View {
        let span = range.upperBound - range.lowerBound
        return accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityValue(((value - range.lowerBound) / span).formatted(.percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? span / 20 : -span / 20
                onChange(min(max(value + step, range.lowerBound), range.upperBound))
            }
    }
}
