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

extension View {
    func controlSurface(_ accent: Color, active: Bool, wash: Double = 0) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return background {
            shape.fill(LinearGradient(colors: [Color(white: 0.235), Color(white: 0.19)],
                                      startPoint: .top, endPoint: .bottom))
                .overlay(shape.fill(accent.opacity(active ? 0.20 : wash)))
                .overlay(shape.strokeBorder(.white.opacity(0.08), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.24), radius: 1, y: 1)
        }
        .contentShape(Rectangle())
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

    private var accent: Color {
        switch behavior {
        case .hold, .slice: Color(red: 0.78, green: 0.68, blue: 1)
        case .tap: Color(red: 0.46, green: 0.90, blue: 0.78)
        default: color
        }
    }

    var body: some View {
        let momentary = behavior == .hold || behavior == .slice || behavior == .tap
        VStack(spacing: 1) {
            Text(text).font(.system(size: behavior == .hotCue ? 13 : 12, weight: .semibold))
            if behavior != .toggle {
                mark
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(isLit || momentary || behavior == .hotCue ? accent : .white.opacity(0.7))
                    .frame(height: 11)
                    .accessibilityHidden(true)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.78)
        .padding(.horizontal, 2)
        .frame(width: width, height: Self.height)
        .foregroundStyle(isLit && behavior != .hotCue ? accent : .white.opacity(0.92))
        .overlay(alignment: .bottom) {
            if behavior == .toggle {
                Capsule().fill(isLit ? accent : Color(white: 0.49))
                    .frame(width: 17, height: 2)
                    .shadow(color: isLit ? accent : .clear, radius: 3)
                    .padding(.bottom, 4)
            }
        }
        .controlSurface(accent, active: isLit, wash: momentary ? 0.09 : 0)
        .opacity(enabled ? 1 : 0.5)
        .shadow(color: isAutomated && isLit && behavior != .hotCue ? accent.opacity(0.6) : .clear, radius: 6)
        .animation(isAutomated ? .smooth(duration: 0.25) : nil, value: isLit)
        .accessibilityValue(behavior == .toggle ? (isLit ? "On" : "Off") : "")
    }

    @ViewBuilder private var mark: some View {
        switch behavior {
        case .toggle: EmptyView()
        case .hold: Text("Hold")
        case .slice: Image(systemName: "hand.point.up.left.fill")
        case .tap: Text("Tap")
        case .reverse, .cue: Text("Tap / Hold")
        case .hotCue: Text(isLit ? "Go" : "Set").foregroundStyle(isLit ? .white : color)
        }
    }
}
