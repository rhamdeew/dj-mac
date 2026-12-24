import SwiftUI

/// The marks describe the gesture even when the pad is unlit.
struct SwitchMark: View {
    let on: Bool

    var body: some View {
        Capsule()
            .strokeBorder(lineWidth: 1)
            .frame(width: 16, height: 9)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().frame(width: 5, height: 5).padding(.horizontal, 2)
            }
            .accessibilityHidden(true)
    }
}

struct PadLabel: View {
    enum Behavior { case toggle, tap, hold, slice, reverse, cue, hotCue }
    static let height: CGFloat = 34

    let behavior: Behavior
    let text: String
    let width: CGFloat
    let color: Color
    let isLit: Bool
    @Environment(\.isAutomated) private var isAutomated
    @Environment(\.isEnabled) private var enabled

    init(_ behavior: Behavior, text: String, width: CGFloat, color: Color, isLit: Bool) {
        self.behavior = behavior
        self.text = text
        self.width = width
        self.color = color
        self.isLit = isLit
    }

    var body: some View {
        let hold = behavior == .hold || behavior == .slice
        let shape = RoundedRectangle(cornerRadius: hold ? 4 : 7, style: .continuous)
        VStack(spacing: 1) {
            Text(text).font(.system(size: 12, weight: .semibold))
            mark
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .opacity(isLit ? 1 : 0.88)
                .frame(height: 11)
                .accessibilityHidden(true)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.82)
        .padding(.horizontal, 2)
        .frame(width: width, height: Self.height)
        .foregroundStyle(isLit ? .black : color)
        .background(isLit ? color : Theme.groove, in: shape)
        .overlay(shape.strokeBorder(color, style: StrokeStyle(lineWidth: 1.25, dash: hold && !isLit ? [4, 2] : [])))
        .opacity(enabled ? 1 : 0.5)
        .shadow(color: isAutomated && isLit && behavior != .hotCue ? color.opacity(0.8) : .clear, radius: 6)
        .animation(isAutomated ? .smooth(duration: 0.25) : nil, value: isLit)
        .contentShape(Rectangle())
        .accessibilityValue(behavior == .toggle ? (isLit ? "On" : "Off") : "")
    }

    @ViewBuilder private var mark: some View {
        switch behavior {
        case .toggle:
            HStack(spacing: 3) {
                SwitchMark(on: isLit)
                if width >= 44 { Text(isLit ? "ON" : "OFF") }
            }
        case .hold: Text("HOLD")
        case .slice: Image(systemName: "hand.point.up.left.fill")
        case .tap: Text("TAP")
        case .reverse:
            HStack(spacing: 3) {
                SwitchMark(on: isLit)
                Text("HOLD")
            }
        case .cue: Text("TAP/HOLD")
        case .hotCue: Text(isLit ? "GO" : "SET")
        }
    }
}
