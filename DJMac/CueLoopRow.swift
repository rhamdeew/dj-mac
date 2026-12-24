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
        HStack(spacing: 5) {
            cueButton
            Spacer(minLength: 4)
            ForEach(0..<Track.hotCueSlots, id: \.self) { hotCue($0) }
            Spacer(minLength: 4)
            sizeButton("Halve loop", icon: "minus", deck: deck, offset: -1)
            loopButton(deck)
            sizeButton("Double loop", icon: "plus", deck: deck, offset: 1)
        }
        .frame(height: 28)
        .disabled(!deck.isLoaded)
        .opacity(deck.isLoaded ? 1 : 0.4)
    }

    private var cueButton: some View {
        PadLabel(text: "Cue", width: 44, color: id.color, isLit: isCueHeld)
            .gesture(DragGesture(minimumDistance: 0).updating($isCueHeld) { _, held, _ in held = true })
            .onChange(of: isCueHeld) { _, held in dj.send(held ? .cueDown(id) : .cueUp(id)) }
            .help("Playing: return to the cue point and stop. Stopped: set the cue point, or hold to preview from it.")
            .accessibilityElement()
            .accessibilityLabel("Cue \(id.label)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                dj.send(.cueDown(id))
                dj.send(.cueUp(id))
            }
    }

    private func hotCue(_ slot: Int) -> some View {
        let isSet = dj.track(on: id)?.hotCues[slot] != nil
        let key: KeyEquivalent = id == .a ? ["1", "2", "3", "4"][slot] : ["7", "8", "9", "0"][slot]
        return Button { dj.send(.hotCue(id, slot)) } label: {
            PadLabel(text: "\(slot + 1)", width: 28, color: cueColors[slot], isLit: isSet, glows: false)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcutsEnabled ? KeyboardShortcut(key, modifiers: []) : nil)
        .contextMenu { if isSet { Button("Clear Hot Cue") { dj.send(.clearHotCue(id, slot)) } } }
        .help((isSet ? "Jump to hot cue. Right-click to clear." : "Save a hot cue here.") + " Key: \(key.character)")
        .accessibilityLabel(isSet ? "Hot cue \(slot + 1)" : "Set hot cue \(slot + 1)")
    }

    private func loopButton(_ deck: DeckState) -> some View {
        let beats = deck.loopBeats < 1 ? "1/\(Int(1 / deck.loopBeats))" : String(Int(deck.loopBeats))
        return Button { dj.send(.toggleLoop(id)) } label: {
            PadLabel(text: "Loop \(beats)", width: 62, color: id.color, isLit: deck.loop != nil)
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
            Image(systemName: icon).font(.system(size: 11, weight: .bold)).frame(width: 20, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!sizes.indices.contains(index))
        .help(name)
        .accessibilityLabel(name)
    }
}

struct PadLabel: View {
    let text: String
    let width: CGFloat
    let color: Color
    let isLit: Bool
    /// Light up while an agent has it switched on.
    var glows = true
    @Environment(\.isAutomated) private var isAutomated

    var body: some View {
        Text(text).font(.system(size: 12, weight: .semibold))
            .foregroundStyle(isLit ? .black : color)
            .frame(width: width, height: 28)
            .background(isLit ? color : Theme.groove, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(color, lineWidth: 1.5))
            .shadow(color: isAutomated && isLit && glows ? color.opacity(0.8) : .clear, radius: 6)
            .animation(isAutomated ? .smooth(duration: 0.25) : nil, value: isLit)
            .contentShape(Rectangle())
    }
}
