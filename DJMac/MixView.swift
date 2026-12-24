import DJAudio
import DJCore
import SwiftUI

struct MixView: View {
    let dj: DJController
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(spacing: 12) {
            if let error = dj.outputs.error {
                Label(error, systemImage: "speaker.slash.fill").foregroundStyle(.red)
            }
            AgentBanner(dj: dj)
            // The banner takes its space from here, not from the library list.
            ParallelWaveforms(dj: dj).frame(height: dj.autoMixer.control == .idle ? 150 : 98)
            HStack(spacing: 12) {
                DeckView(dj: dj, id: .a, shortcutsEnabled: !isTyping)
                mixer
                DeckView(dj: dj, id: .b, shortcutsEnabled: !isTyping)
            }
            .frame(height: 456)
            LibraryView(dj: dj, isTyping: $isTyping)
        }
        .padding(12)
        .background(Theme.background)
        .environment(\.isAutomated, dj.autoMixer.control == .mixing)
        .animation(.smooth(duration: 0.3), value: dj.autoMixer.control)
    }

    private var mixer: some View {
        VStack(spacing: 14) {
            HStack(spacing: 20) {
                channel(.a)
                channel(.b)
            }
            HStack(spacing: 8) {
                Text("A").foregroundStyle(DeckID.a.color)
                Fader(
                    name: "Crossfader", value: dj.crossfader, range: -1...1, reset: 0, axis: .horizontal
                ) { dj.send(.setCrossfader($0)) }
                    .frame(height: 34)
                Text("B").foregroundStyle(DeckID.b.color)
            }
            .font(.system(size: 13, weight: .bold))
            Button { dj.send(.setFaderStart(!dj.isFaderStartOn)) } label: {
                HStack(spacing: 4) {
                    Text("Fader Start").font(.system(size: 12, weight: .semibold))
                    SwitchMark(on: dj.isFaderStartOn)
                }
                .foregroundStyle(dj.isFaderStartOn ? .black : Theme.cap)
                .frame(width: 108, height: 24)
                .background(dj.isFaderStartOn ? Theme.cap : Theme.groove, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.cap, lineWidth: 1.5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(dj.isFaderStartOn ? .isSelected : [])
            .help("Moving the crossfader toward a stopped deck starts it. Turn on Sync too, and it starts on the beat.")
        }
        .padding(16)
        .frame(width: 200)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
    }

    private func channel(_ id: DeckID) -> some View {
        let deck = dj.deck(id)
        return VStack(spacing: 9) {
            ForEach([EQBand.high, .mid, .low], id: \.self) { band in
                Knob(name: String(describing: band).capitalized, value: deck.eq[band] ?? 0, tint: id.color,
                     help: "\(String(describing: band).capitalized) EQ.") {
                    dj.send(.setEQ(id, band, $0))
                }
            }
            Knob(name: "Filter", value: deck.filter, tint: .white,
                 help: "Left keeps only the bass, right keeps only the treble.") {
                dj.send(.setFilter(id, $0))
            }
            Button { dj.send(.setHeadphoneCue(id, !deck.isCued)) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "headphones").font(.system(size: 12, weight: .semibold))
                    SwitchMark(on: deck.isCued)
                }
                .foregroundStyle(deck.isCued ? .black : id.color)
                .frame(width: 44, height: 22)
                .background(deck.isCued ? id.color : Theme.groove, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(id.color, lineWidth: 1.5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(dj.outputs.headphones == nil)
            .opacity(dj.outputs.headphones == nil ? 0.4 : 1)
            .accessibilityLabel("Headphone cue \(id.label)")
            .accessibilityAddTraits(deck.isCued ? .isSelected : [])
            .help(dj.outputs.headphones == nil
                ? "Choose a headphone output in the toolbar first" : "Hear deck \(id.label) in the headphones")
            Fader(name: "Volume \(id.label)", value: deck.volume, range: 0...1, reset: 1, tint: id.color) {
                dj.send(.setVolume(id, $0))
            }
            .frame(width: 40)
            .frame(minHeight: 60)
        }
    }
}
