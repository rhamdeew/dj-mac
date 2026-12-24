import DJAudio
import DJCore
import DJLibrary
import SwiftUI

/// Cue button, hot cues and beat loop controls.
struct CueLoopRow: View {
    let dj: DJController
    let id: DeckID
    let shortcutsEnabled: Bool

    @GestureState private var isCueHeld = false

    var body: some View {
        let deck = dj.deck(id)
        GeometryReader { geo in
            let compact = geo.size.width < 326
            let extra = max(0, min(1, (geo.size.width - 326) / 200))
            HStack(spacing: compact ? 2 : 5) {
                cueButton(width: compact ? 49 : (geo.size.width - 20) / 5)
                Spacer(minLength: 0)
                ForEach(0..<Track.hotCueSlots, id: \.self) { hotCue($0, width: compact ? 23 : 30 + 18 * extra) }
                Spacer(minLength: 0)
                sizeButton("Halve loop", icon: "minus", deck: deck, offset: -1)
                loopButton(deck, width: compact ? 52 : 62 + 20 * extra)
                sizeButton("Double loop", icon: "plus", deck: deck, offset: 1)
            }
        }
        .frame(height: PadLabel.height)
        .disabled(!deck.isLoaded)
    }

    private func cueButton(width: CGFloat) -> some View {
        PadLabel(.cue, text: "Cue", width: width, color: id.color, isLit: isCueHeld)
            .gesture(DragGesture(minimumDistance: 0).updating($isCueHeld) { _, held, _ in held = true })
            .onChange(of: isCueHeld) { _, held in dj.send(held ? .cueDown(id) : .cueUp(id)) }
            .help("Playing: return to the cue point and stop. Stopped: set the cue point, or hold to preview from it.")
            .accessibilityElement()
            .accessibilityLabel("Cue \(id.label)")
            .accessibilityHint("Click to set or return to cue. Hold at the cue point to preview.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                dj.send(.cueDown(id))
                dj.send(.cueUp(id))
            }
    }

    private func hotCue(_ slot: Int, width: CGFloat) -> some View {
        let isSet = dj.track(on: id)?.hotCues[slot] != nil
        let key: KeyEquivalent = id == .a ? ["1", "2", "3", "4"][slot] : ["7", "8", "9", "0"][slot]
        return Button { dj.send(.hotCue(id, slot)) } label: {
            PadLabel(.hotCue, text: "\(slot + 1)", width: width, color: cueColors[slot], isLit: isSet)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcutsEnabled ? KeyboardShortcut(key, modifiers: []) : nil)
        .contextMenu { if isSet { Button("Clear Hot Cue") { dj.send(.clearHotCue(id, slot)) } } }
        .help((isSet ? "Jump to hot cue. Right-click to clear." : "Save a hot cue here.") + " Key: \(key.character)")
        .accessibilityLabel(isSet ? "Hot cue \(slot + 1)" : "Set hot cue \(slot + 1)")
    }

    private func loopButton(_ deck: DeckState, width: CGFloat) -> some View {
        let beats = deck.loopBeats < 1 ? "1/\(Int(1 / deck.loopBeats))" : String(Int(deck.loopBeats))
        return Button { dj.send(.toggleLoop(id)) } label: {
            PadLabel(.toggle, text: "Loop \(beats)", width: width, color: id.color, isLit: deck.loop != nil)
        }
        .buttonStyle(.plain)
        .disabled(dj.beatGrid(id) == nil)
        .keyboardShortcut(shortcutsEnabled ? KeyboardShortcut(id == .a ? "e" : "i", modifiers: []) : nil)
        .help("Loop \(beats) beats on the grid, or end the loop (\(id == .a ? "E" : "I"))")
        .accessibilityAddTraits(deck.loop != nil ? .isSelected : [])
    }

    private func sizeButton(_ name: String, icon: String, deck: DeckState, offset: Int) -> some View {
        let sizes = DJController.loopLengths
        let index = (sizes.firstIndex(of: deck.loopBeats) ?? sizes.startIndex) + offset
        return Button { dj.send(.setLoopBeats(id, sizes[index])) } label: {
            Image(systemName: icon).font(.system(size: 11, weight: .bold)).frame(width: 18, height: PadLabel.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!sizes.indices.contains(index))
        .help(name)
        .accessibilityLabel(name)
    }
}
