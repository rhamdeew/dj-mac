import DJAudio
import DJCore
import SwiftUI

/// Latched effects share a strength slider. The second row also hosts live performance pads.
struct EffectsRow: View {
    let dj: DJController
    let id: DeckID

    private enum Mode: String, CaseIterable { case fx = "FX", roll = "Roll", slice = "Slice", stems = "Stems" }
    @State private var mode = Mode.fx

    private static let help: [Effect: String] = [
        .echo: "Repeats the sound every half beat. Rings out when you switch it off or fade the deck away.",
        .reverb: "Adds the sound of a large hall.",
        .flanger: "Sweeping, jet-like sound over 8 beats.",
        .phaser: "Moves two notches through the sound over eight beats.",
        .pingPong: "Ping-pong delay. Repeats bounce left and right every half beat.",
    ]

    var body: some View {
        let deck = dj.deck(id)
        VStack(spacing: 7) {
            switches
            GeometryReader { row in
                let gap: CGFloat = row.size.width < 355 ? 3 : 5
                let selector = max(67, (row.size.width - 4 * gap) / 5)
                let count: CGFloat = selectedMode == .slice ? 8 : 4
                let width = max(1, (row.size.width - selector) / count - gap)
                HStack(spacing: gap) {
                    VStack(spacing: 0) {
                        Picker("Pads", selection: Binding(get: { selectedMode }, set: { mode = $0 })) {
                            ForEach(Mode.allCases.filter { $0 != .stems || dj.stemsEnabled }, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden().pickerStyle(.menu).controlSize(.small).frame(width: selector)
                        .help("Choose effects, slip rolls, beat slices or stems")
                        if selectedMode == .slice {
                            Text("HOLD").font(.system(size: 9, weight: .bold)).foregroundStyle(id.color)
                        }
                    }
                    HStack(spacing: gap) {
                        switch selectedMode {
                        case .stems:
                            StemControls(dj: dj, id: id)
                        case .fx:
                            toggle(.phaser, "Phaser", width)
                            toggle(.pingPong, "Ping", width)
                            Button { dj.send(.brakeEcho(id)) } label: {
                                PadLabel(.tap, text: "Brake", width: width, color: id.color, isLit: deck.isBraking)
                            }
                            .buttonStyle(.plain)
                            .disabled(!deck.isPlaying)
                            .help("Brake Echo slows the sound for one beat, then returns in time with an echo.")
                            pad(.stutter, "Stutter", width, "Hold to gate and repeat an eighth of a beat.")
                        case .roll:
                            ForEach([1, 2, 4, 8], id: \.self) { divisor in
                                pad(.roll(beats: 1 / Double(divisor)), divisor == 1 ? "1" : "1/\(divisor)", width,
                                    "Hold to repeat the fragment. Release to resume in time.")
                            }
                        case .slice:
                            ForEach(0..<8, id: \.self) { index in
                                pad(.slice(index), String(index + 1), width, "Hold to repeat beat \(index + 1) of this eight-beat group.")
                            }
                            .disabled(dj.beatGrid(id) == nil)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: PadLabel.height)
        }
        .onChange(of: dj.stemsEnabled) { _, enabled in
            if enabled { mode = .stems }
            else if mode == .stems { mode = .fx }
        }
    }

    private var selectedMode: Mode { mode == .stems && !dj.stemsEnabled ? .fx : mode }

    private var switches: some View {
        GeometryReader { geo in
            let compact = geo.size.width < 288
            let width = (geo.size.width - 20) / 5
            HStack(spacing: compact ? 3 : 5) {
                toggle(.echo, "Echo", compact ? 36 : width)
                toggle(.reverb, "Reverb", compact ? 42 : width)
                toggle(.flanger, "Flanger", compact ? 43 : width)
                ReversePad(dj: dj, id: id, width: compact ? 48 : width)
                Fader(
                    name: "Effect amount \(id.label)", value: dj.deck(id).effectAmount, range: 0...1, reset: 0.5,
                    axis: .horizontal, tint: id.color
                ) { dj.send(.setEffectAmount(id, $0)) }
            }
        }
        .frame(height: PadLabel.height)
    }

    private func toggle(_ effect: Effect, _ title: String, _ width: CGFloat) -> some View {
        let on = dj.deck(id).effects.contains(effect)
        return Button { dj.send(.setEffect(id, effect, !on)) } label: {
            PadLabel(.toggle, text: title, width: width, color: id.color, isLit: on)
        }
        .buttonStyle(.plain)
        .help("Click to toggle. " + (Self.help[effect] ?? ""))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func pad(_ pad: SlipPad, _ text: String, _ width: CGFloat, _ help: String) -> some View {
        MomentaryPad(dj: dj, id: id, pad: pad, text: text, width: width)
            .help(help)
            .disabled(!dj.deck(id).isPlaying)
    }
}

private struct MomentaryPad: View {
    let dj: DJController
    let id: DeckID
    let pad: SlipPad
    let text: String
    let width: CGFloat
    @GestureState private var held = false

    var body: some View {
        let active = dj.deck(id).slipPad == pad
        PadLabel(behavior, text: text, width: width, color: id.color, isLit: active)
            .gesture(DragGesture(minimumDistance: 0).updating($held) { _, down, _ in down = true })
            .onChange(of: held) { _, down in
                if down { dj.send(.setSlipPad(id, pad)) }
                else { release() }
            }
            .onDisappear { release() }
            .accessibilityElement()
            .accessibilityLabel("\(text) on deck \(id.label)")
            .accessibilityHint("Hold to repeat. Release to resume playback in time.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityAction { dj.send(.setSlipPad(id, active ? nil : pad)) }
    }

    private var behavior: PadLabel.Behavior {
        if case .slice = pad { return .slice }
        return .hold
    }

    private func release() {
        if dj.deck(id).slipPad == pad { dj.send(.setSlipPad(id, nil)) }
    }

}

private struct ReversePad: View {
    let dj: DJController
    let id: DeckID
    let width: CGFloat
    @State private var press: (start: Date, wasOn: Bool)?
    @GestureState private var held = false

    var body: some View {
        let deck = dj.deck(id)
        PadLabel(.reverse, text: "REV", width: width, color: id.color, isLit: deck.isReversing)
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
            .help("Click to toggle reverse or hold to reverse until release. Playback stays in time.")
            .accessibilityElement()
            .accessibilityLabel("Slip reverse on deck \(id.label)")
            .accessibilityHint("Click to toggle or hold until release.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(deck.isReversing ? .isSelected : [])
            .accessibilityAction { dj.send(.setReverse(id, !deck.isReversing)) }
    }
}
