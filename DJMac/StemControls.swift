import DJAudio
import DJCore
import SwiftUI

struct StemControls: View {
    let dj: DJController
    let id: DeckID

    var body: some View {
        let deck = dj.deck(id)
        if deck.isSeparating {
            ProgressView().controlSize(.small)
            Text("Separating…").font(.caption)
            Spacer()
            Button("Cancel") { dj.cancelSeparation(id) }.controlSize(.small)
        } else if deck.stemGains.isEmpty {
            Button(deck.separationError == nil ? "Separate stems" : "Retry") { dj.separateStems(id) }
                .controlSize(.small)
                .disabled(!deck.isLoaded || deck.isLoading)
                .help("Separate vocals, drums, bass and other instruments locally for this deck.")
            if let error = deck.separationError {
                Text(error).font(.caption).lineLimit(1).foregroundStyle(.red).help(error)
            }
        } else {
            ForEach(Stem.allCases, id: \.self) { stem in
                StemPad(dj: dj, id: id, stem: stem, level: deck.stemGains[stem] ?? 1)
            }
        }
    }
}

private struct StemPad: View {
    let dj: DJController
    let id: DeckID
    let stem: Stem
    let level: Double
    @State private var initial: Double?
    @State private var previous = 1.0

    private var name: String { String(describing: stem).capitalized }
    private func set(_ gain: Double) { dj.send(.setStemGain(id, stem, gain)) }

    private func toggle() {
        if level > 0 {
            previous = level
            set(0)
        } else {
            set(previous)
        }
    }

    var body: some View {
        VStack(spacing: 1) {
            Text(name).font(.system(size: 11, weight: .semibold))
            HStack(spacing: 2) {
                Image(systemName: "arrow.up.arrow.down")
                Text(level > 0 ? "\(Int((level * 100).rounded()))%" : "MUTE")
            }
            .font(.system(size: 9, weight: .bold)).monospacedDigit()
            .accessibilityHidden(true)
        }
            .lineLimit(1).minimumScaleFactor(0.75)
            .foregroundStyle(level > 0 ? Color.white : .secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                GeometryReader { geo in
                    Theme.groove.overlay(alignment: .bottom) {
                        id.color.opacity(0.38).frame(height: geo.size.height * level)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(id.color.opacity(level > 0 ? 1 : 0.3)))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3).onChanged { drag in
                if initial == nil { initial = level }
                set((initial ?? level) - drag.translation.height / 100)
            }.onEnded { _ in initial = nil }.exclusively(before: TapGesture().onEnded { toggle() }))
            .contextMenu {
                Button("Solo \(name)") {
                    for part in Stem.allCases { dj.send(.setStemGain(id, part, part == stem ? 1 : 0)) }
                }
                Button("Restore all stems") {
                    for part in Stem.allCases { dj.send(.setStemGain(id, part, 1)) }
                }
            }
            .id(dj.deck(id).url)
            .accessibilityLabel("\(name) on deck \(id.label)")
            .accessibilityValue(Text(level, format: .percent))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggle() }
            .accessibilityAdjustableAction { direction in set(level + (direction == .increment ? 0.1 : -0.1)) }
            .help("\(name) \(Int((level * 100).rounded()))%. Click to mute, drag vertically for level, right-click to solo or restore.")
    }
}
