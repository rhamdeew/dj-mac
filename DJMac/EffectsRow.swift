import DJAudio
import DJCore
import SwiftUI

/// Effect switches and one strength slider for all of them.
struct EffectsRow: View {
    let dj: DJController
    let id: DeckID

    private static let help: [Effect: String] = [
        .echo: "Repeats the sound every half beat. Rings out when you switch it off or fade the deck away.",
        .reverb: "Adds the sound of a large hall.",
        .flanger: "Sweeping, jet-like sound over 8 beats.",
    ]

    var body: some View {
        let deck = dj.deck(id)
        HStack(spacing: 5) {
            ForEach(Effect.allCases, id: \.self) { effect in
                let isOn = deck.effects.contains(effect)
                Button { dj.send(.setEffect(id, effect, !isOn)) } label: {
                    PadLabel(text: effect.rawValue.capitalized, width: 62, color: id.color, isLit: isOn)
                }
                .buttonStyle(.plain)
                .help(Self.help[effect] ?? "")
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
            Fader(
                name: "Effect amount \(id.label)", value: deck.effectAmount, range: 0...1, reset: 0.5,
                axis: .horizontal, tint: id.color
            ) { dj.send(.setEffectAmount(id, $0)) }
        }
        .frame(height: 28)
    }
}
