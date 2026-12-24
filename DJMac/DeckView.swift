import DJAudio
import DJCore
import SwiftUI
import UniformTypeIdentifiers

struct DeckView: View {
    let dj: DJController
    let id: DeckID
    /// Off while the user types, so Q and P reach the text field.
    let shortcutsEnabled: Bool

    @State private var isChoosingFile = false
    @State private var isDropTarget = false

    var body: some View {
        let deck = dj.deck(id)
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                header(deck)
                WaveformView(
                    overview: deck.overview, duration: deck.duration, tint: id.color,
                    hotCues: dj.track(on: id)?.hotCues ?? [:], loop: deck.loop,
                    position: { dj.displayPosition(id) }, onSeek: { dj.send(.seek(id, $0)) })
                    .frame(height: 44)
                    .overlay {
                        if !deck.isLoaded, !deck.isLoading {
                            Text("Drop an audio file here").foregroundStyle(.secondary)
                        }
                    }
                CueLoopRow(dj: dj, id: id, shortcutsEnabled: shortcutsEnabled)
                EffectsRow(dj: dj, id: id)
                HStack(alignment: .bottom, spacing: 16) {
                    transport(deck)
                    JogWheel(dj: dj, id: id)
                }
            }
            tempo(deck)
        }
        .padding(16)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(id.color, lineWidth: isDropTarget ? 2 : 0)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL) else { return false }
            dj.send(.load(id, url))
            return true
        } isTargeted: { isDropTarget = $0 }
        .fileImporter(isPresented: $isChoosingFile, allowedContentTypes: [.audio]) { result in
            if case let .success(url) = result { dj.send(.load(id, url)) }
        }
    }

    private func header(_ deck: DeckState) -> some View {
        GeometryReader { geo in
            let compact = geo.size.width < 310
            HStack(spacing: compact ? 6 : 12) {
                Text(id.label)
                    .font(.system(size: 20, weight: .bold)).foregroundStyle(.black)
                    .frame(width: 36, height: 36)
                    .background(id.color, in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(deck.title ?? "No track loaded").font(.system(size: compact ? 13 : 16, weight: .semibold))
                    if let error = deck.error {
                        Text(error).font(.system(size: 12)).foregroundStyle(.red).help(error)
                    } else {
                        Text(deck.artist ?? " ").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .help([deck.title, deck.artist].compactMap { $0 }.joined(separator: " — "))
                Spacer(minLength: 0)
                if deck.isLoading { ProgressView().controlSize(.small) }
                if deck.isLoaded { bpm(compact: compact) }
            }
        }
        .frame(height: 44)
    }

    private func bpm(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 10) {
            VStack(alignment: .trailing, spacing: 0) {
                Text(dj.currentBPM(id).map { $0.formatted(.number.precision(.fractionLength(1))) } ?? "–")
                    .font(.system(size: compact ? 17 : 22, weight: .medium)).monospacedDigit()
                Text("BPM").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            }
            VStack(spacing: 4) {
                Button("Tap") { dj.send(.tapBPM(id)) }
                    .help("Click on every beat, at least 4 times, to correct the BPM")
                Button(compact ? "Set" : "Set Beat") { dj.send(.setFirstBeat(id)) }
                    .accessibilityLabel("Set Beat")
                    .help("Marks the current position as the first beat of a bar and moves the beat lines there")
            }
            .controlSize(.small)
        }
        .fixedSize()
    }

    private func transport(_ deck: DeckState) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            TimelineView(.animation(minimumInterval: 1 / 20)) { _ in
                let position = dj.displayPosition(id)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.time(position)).font(.system(size: 22, weight: .medium))
                    Text("-" + Self.time(max(deck.duration - position, 0)))
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
                .monospacedDigit()
                .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("Load…") { isChoosingFile = true }
            Button { dj.send(.setSync(id, dj.syncLeader == nil)) } label: {
                HStack(spacing: 4) {
                    Text(dj.syncLeader == id ? "Lead" : "Sync").font(.system(size: 13, weight: .semibold))
                    SwitchMark(on: dj.syncLeader != nil)
                }
                .foregroundStyle(dj.syncLeader != nil ? id.color : .white.opacity(0.85))
                .frame(width: 78, height: 28)
                .controlSurface(id.color, active: dj.syncLeader != nil)
            }
            .buttonStyle(.plain)
            .disabled(!dj.canSync(id) && dj.syncLeader == nil)
            .opacity(dj.canSync(id) || dj.syncLeader != nil ? 1 : 0.4)
            .keyboardShortcut(shortcutsEnabled ? KeyboardShortcut(id == .a ? "w" : "o", modifiers: []) : nil)
            .accessibilityAddTraits(dj.syncLeader != nil ? .isSelected : [])
            .help(dj.canSync(id)
                ? "Lock tempo and beats. The deck you hear leads; fading over glides to the other track's speed (\(id == .a ? "W" : "O"))"
                : "Sync needs a track with a known BPM on both decks")
            Button { dj.send(.togglePlay(id)) } label: {
                Image(systemName: deck.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(deck.isPlaying ? .black : id.color)
                    .frame(width: 56, height: 56)
                    .background(deck.isPlaying ? id.color : Theme.groove, in: Circle())
                    .overlay(Circle().strokeBorder(id.color, lineWidth: 2))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!deck.isLoaded)
            .keyboardShortcut(shortcutsEnabled ? KeyboardShortcut(id == .a ? "q" : "p", modifiers: []) : nil)
            .accessibilityLabel(deck.isPlaying ? "Pause deck \(id.label)" : "Play deck \(id.label)")
            .help("Play or pause (\(id == .a ? "Q" : "P"))")
        }
        .frame(width: 90, alignment: .leading)
    }

    private func tempo(_ deck: DeckState) -> some View {
        VStack(spacing: 8) {
            Text("Tempo").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
            Fader(
                name: "Tempo \(id.label)", value: deck.tempo, range: -deck.tempoRange...deck.tempoRange,
                reset: 0, inverted: true, tint: id.color
            ) { dj.send(.setTempo(id, $0)) }
            Text(deck.tempo, format: .percent.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false)))
                .font(.system(size: 12, weight: .medium)).monospacedDigit()
            Button { dj.send(.setKeyLock(id, !deck.isKeyLocked)) } label: {
                HStack(spacing: 4) {
                    Text("Key").font(.system(size: 12, weight: .semibold))
                    SwitchMark(on: deck.isKeyLocked)
                }
                .foregroundStyle(deck.isKeyLocked ? id.color : .white.opacity(0.85))
                .frame(width: 50, height: 24)
                .controlSurface(id.color, active: deck.isKeyLocked)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Key lock")
            .accessibilityAddTraits(deck.isKeyLocked ? .isSelected : [])
            .help("Key lock: keep the original pitch when the tempo changes")
        }
        .frame(width: 52)
    }

    private static func time(_ seconds: Double) -> String {
        let tenths = Int(seconds * 10)
        return String(format: "%d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
    }
}
