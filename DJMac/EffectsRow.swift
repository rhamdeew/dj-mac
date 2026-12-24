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
                    PadLabel(text: effect.rawValue.capitalized, width: 54, color: id.color, isLit: isOn)
                }
                .buttonStyle(.plain)
                .help(Self.help[effect] ?? "")
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
            ReversePad(dj: dj, id: id)
            Fader(
                name: "Effect amount \(id.label)", value: deck.effectAmount, range: 0...1, reset: 0.5,
                axis: .horizontal, tint: id.color
            ) { dj.send(.setEffectAmount(id, $0)) }
        }
        .frame(height: 28)
    }
}

private struct ReversePad: View {
    let dj: DJController
    let id: DeckID
    @State private var press: (start: Date, wasOn: Bool)?
    @GestureState private var held = false

    var body: some View {
        let deck = dj.deck(id)
        PadLabel(text: "REV", width: 38, color: id.color, isLit: deck.isReversing)
            .gesture(DragGesture(minimumDistance: 0)
                .updating($held) { _, down, _ in down = true }
                .onChanged { value in
                    guard press == nil, deck.isPlaying else { return }
                    press = (value.time, deck.isReversing)
                    if !deck.isReversing { dj.send(.setReverse(id, true)) }
                }
                .onEnded { value in
                    guard let press else { return }
                    self.press = nil
                    if press.wasOn || value.time.timeIntervalSince(press.start) >= 0.3 {
                        dj.send(.setReverse(id, false))
                    }
                })
            .onChange(of: held) { _, down in
                // A cancelled drag does not receive onEnded.
                if !down, press != nil {
                    press = nil
                    dj.send(.setReverse(id, false))
                }
            }
            .disabled(!deck.isPlaying)
            .opacity(deck.isPlaying ? 1 : 0.4)
            .help("Click to toggle reverse or hold to reverse until release. Playback stays in time.")
            .accessibilityElement()
            .accessibilityLabel("Slip reverse on deck \(id.label)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(deck.isReversing ? .isSelected : [])
            .accessibilityAction { dj.send(.setReverse(id, !deck.isReversing)) }
    }
}
