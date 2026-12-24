import DJAudio
import DJCore
import DJLibrary

public struct MIDIMessage: Hashable, Sendable {
    public var status: UInt8
    public var number: UInt8
    public var value: UInt8

    public init(_ status: UInt8, _ number: UInt8, _ value: UInt8) {
        (self.status, self.number, self.value) = (status, number, value)
    }
}

/// Numark DJ2GO2 and DJ2GO2 Touch.
///
/// Buttons are notes and knobs are control changes. Channel 1 and 2 are the decks, 5 and 6 their pads,
/// 16 everything shared. Pads send different notes in each pad mode.
@MainActor
public final class DJ2GO2 {
    /// Asks the controller to report where its knobs and faders stand.
    static let reportPositions: [UInt8] = [0xF0, 0x00, 0x01, 0x3F, 0x3C, 0x48, 0xF7]

    /// MIDI's standard control for effect depth. The DJ2GO2 has no such knob.
    private static let effectAmount: UInt8 = 0x5B
    private static let padEffects: [Effect] = [.echo, .reverb, .flanger]
    private static let ticksPerTurn = 236.0
    private static let secondsPerTurn = 1.8 // 33⅓ RPM
    private static let nudgePerTick = 0.0015

    private let dj: DJController
    private var pickups: [String: Pickup] = [:]
    private var heldCues: Set<DeckID> = []
    private var touched: Set<DeckID> = []

    public init(dj: DJController) { self.dj = dj }

    /// Unplugging loses the release messages for held controls.
    func reset() {
        for deck in touched { dj.send(.scratchEnd(deck)) }
        for deck in heldCues { dj.send(.cueUp(deck)) }
        heldCues = []
        touched = []
        pickups = [:]
    }

    /// Performs a message. Returns what it did, or nil if it means nothing here.
    @discardableResult
    public func handle(_ message: MIDIMessage) -> String? {
        let channel = message.status & 0x0F
        switch message.status & 0xF0 {
        case 0x80, 0x90:
            let isDown = message.status & 0xF0 == 0x90 && message.value > 0
            switch channel {
            case 0: return button(message.number, isDown, .a)
            case 1: return button(message.number, isDown, .b)
            case 4: return isDown ? pad(message.number, .a) : nil
            case 5: return isDown ? pad(message.number, .b) : nil
            case 15: return isDown ? sharedButton(message.number) : nil
            default: return nil
            }
        case 0xB0:
            switch channel {
            case 0: return knob(message.number, message.value, .a)
            case 1: return knob(message.number, message.value, .b)
            case 15: return sharedKnob(message.number, message.value)
            default: return nil
            }
        default:
            return nil
        }
    }

    private func button(_ number: UInt8, _ isDown: Bool, _ deck: DeckID) -> String? {
        switch number {
        case 0x01:
            if isDown { heldCues.insert(deck) } else { heldCues.remove(deck) }
            dj.send(isDown ? .cueDown(deck) : .cueUp(deck))
            return "Cue \(deck.rawValue) \(isDown ? "down" : "up")"
        case 0x06:
            if isDown { touched.insert(deck) } else { touched.remove(deck) }
            dj.send(isDown ? .scratchBegin(deck) : .scratchEnd(deck))
            return "Jog \(deck.rawValue) \(isDown ? "touched" : "released")"
        case _ where !isDown:
            return nil
        case 0x00:
            dj.send(.togglePlay(deck))
            return "Play \(deck.rawValue)"
        case 0x02:
            dj.send(.setSync(deck, dj.syncLeader == nil))
            return "Sync \(deck.rawValue)"
        case 0x1B:
            dj.send(.setHeadphoneCue(deck, !dj.deck(deck).isCued))
            return "Headphone cue \(deck.rawValue)"
        default:
            return nil
        }
    }

    private func pad(_ number: UInt8, _ deck: DeckID) -> String? {
        let pad = Int(number & 0x07) - 1
        guard (0..<4).contains(pad) else { return nil }
        let state = dj.deck(deck)
        switch number & 0xF8 {
        case 0x00:
            dj.send(.hotCue(deck, pad))
            return "Hot cue \(deck.rawValue)\(pad + 1)"
        case 0x08: // with PAD MODE held
            dj.send(.clearHotCue(deck, pad))
            return "Clear hot cue \(deck.rawValue)\(pad + 1)"
        case 0x10:
            let beats = [1.0, 2, 4, 8][pad]
            let isSame = state.loop != nil && state.loopBeats == beats
            dj.send(.setLoopBeats(deck, beats))
            if isSame || state.loop == nil { dj.send(.toggleLoop(deck)) }
            return "Loop \(deck.rawValue) \(Int(beats)) beats"
        case 0x20:
            switch pad {
            case 0: dj.send(.loopIn(deck))
            case 1: dj.send(.loopOut(deck))
            case 2: dj.send(.toggleLoop(deck))
            default: dj.send(.setLoopBeats(deck, state.loopBeats / 2))
            }
            return ["Loop in", "Loop out", "Loop on/off", "Halve loop"][pad] + " \(deck.rawValue)"
        case 0x30: // sampler mode: there is no sampler, so these pads switch effects
            guard pad < Self.padEffects.count else {
                dj.send(.setKeyLock(deck, !state.isKeyLocked))
                return "Key lock \(deck.rawValue)"
            }
            let effect = Self.padEffects[pad]
            dj.send(.setEffect(deck, effect, !state.effects.contains(effect)))
            return "\(effect.rawValue.capitalized) \(deck.rawValue)"
        default:
            return nil
        }
    }

    private func sharedButton(_ number: UInt8) -> String? {
        switch number {
        case 0x02, 0x03:
            let deck: DeckID = number == 0x02 ? .a : .b
            dj.send(.loadSelected(deck))
            return "Load \(deck.rawValue)"
        case 0x06:
            guard let deck = dj.freeDeck else { return "No free deck" }
            dj.send(.loadSelected(deck))
            return "Load on free deck"
        default:
            return nil
        }
    }

    private func knob(_ number: UInt8, _ value: UInt8, _ deck: DeckID) -> String? {
        let state = dj.deck(deck)
        switch number {
        case 0x06:
            let ticks = Double(Self.relative(value))
            let turned = ticks / Self.ticksPerTurn * Self.secondsPerTurn
            if touched.contains(deck) {
                dj.send(.scratchMove(deck, turned))
            } else {
                // The rim: fine alignment while playing, quicker searching while stopped.
                dj.send(.nudge(deck, state.isPlaying ? ticks * Self.nudgePerTick : turned))
            }
            return "Jog \(deck.rawValue) \(Int(ticks))"
        case 0x09:
            // Centre is 64. Towards the DJ is faster.
            let position = max(Double(value) - 64, -63) / 63
            return take("tempo \(deck.rawValue)", position * state.tempoRange, current: state.tempo, span: 2 * state.tempoRange) {
                .setTempo(deck, $0)
            }
        case 0x16:
            return take("volume \(deck.rawValue)", Double(value) / 127, current: state.volume, span: 1) { .setVolume(deck, $0) }
        case Self.effectAmount:
            // Only the phone has this one. It shows the app's value, so it needs no pickup.
            dj.send(.setEffectAmount(deck, Double(value) / 127))
            return "Effect amount \(deck.rawValue)"
        default:
            return nil
        }
    }

    private func sharedKnob(_ number: UInt8, _ value: UInt8) -> String? {
        let level = Double(value) / 127
        switch number {
        case 0x00:
            let step = Self.relative(value)
            dj.send(.browse(step))
            return "Browse \(step)"
        case 0x08:
            // Two halves, so that 64 is the exact middle.
            let position = max(Double(value) - 64, -63) / 63
            return take("crossfader", position, current: dj.crossfader, span: 2) { .setCrossfader($0) }
        case 0x0A:
            return take("main volume", level, current: dj.mainVolume, span: 1) { .setMainVolume($0) }
        case 0x0C:
            return take("headphone volume", level, current: dj.headphoneVolume, span: 1) { .setHeadphoneVolume($0) }
        default:
            return nil
        }
    }

    /// 1, 2, 3... clockwise; 127, 126, 125... counter-clockwise.
    private static func relative(_ value: UInt8) -> Int { value > 64 ? Int(value) - 128 : Int(value) }

    // MARK: Pickup

    /// Knobs cannot move themselves. After the app changed a value, for example through sync, the knob is
    /// ignored until it reaches that value, so nothing jumps.
    private struct Pickup {
        var lastPosition: Double
        var lastSent: Double?
        /// Where the knob stood before an agent started mixing.
        var rest: Double?
    }

    private func take(
        _ name: String, _ position: Double, current: Double, span: Double, _ command: (Double) -> DJCommand
    ) -> String {
        var known = pickups[name]
        // During an agent's mix the app moves its faders and the hardware ones stay behind. Turning one
        // on purpose takes over, wherever it stands.
        var rest: Double?
        if dj.autoMixer.control == .mixing {
            rest = known?.rest ?? known?.lastPosition ?? position
            guard abs(position - rest!) > span * 0.03 else {
                if known == nil { known = Pickup(lastPosition: position) }
                known!.lastPosition = position
                known!.rest = rest
                pickups[name] = known
                return "\(name.capitalized): agent is mixing"
            }
            dj.autoMixer.takeOver()
        }
        let isHeld = known?.lastSent.map { abs($0 - current) < span * 0.001 } ?? false
        let isClose = abs(position - current) < span * 0.03
        let hasCrossed = known.map { ($0.lastPosition - current) * (position - current) <= 0 } ?? false
        // The first report after connecting sets the app to the hardware, unless music is playing.
        let isFirst = known == nil && !DeckID.allCases.contains { dj.deck($0).isPlaying }
        guard isHeld || isClose || hasCrossed || isFirst else {
            pickups[name] = Pickup(lastPosition: position)
            return "\(name.capitalized): waiting for pickup"
        }
        dj.send(command(position))
        pickups[name] = Pickup(lastPosition: position, lastSent: position)
        return name.capitalized
    }

    // MARK: Lights

    /// Light state by status and note: 127 on, 0 off. Also the effect amounts, for the phone's sliders.
    func lights() -> [MIDIMessage] {
        var result: [MIDIMessage] = []
        for (index, deck) in DeckID.allCases.enumerated() {
            let state = dj.deck(deck)
            let buttons = 0x90 + UInt8(index), pads = 0x94 + UInt8(index)
            func light(_ status: UInt8, _ note: UInt8, _ on: Bool) {
                result.append(MIDIMessage(status, note, on ? 127 : 0))
            }
            light(buttons, 0x00, state.isPlaying)
            light(buttons, 0x01, state.isLoaded && !state.isPlaying)
            light(buttons, 0x02, dj.syncLeader != nil)
            light(buttons, 0x1B, state.isCued)
            let cues = dj.track(on: deck)?.hotCues ?? [:]
            for pad in 0..<4 {
                light(pads, 0x01 + UInt8(pad), cues[pad] != nil)
                light(pads, 0x11 + UInt8(pad), state.loop != nil && state.loopBeats == [1.0, 2, 4, 8][pad])
                light(pads, 0x31 + UInt8(pad), pad < Self.padEffects.count
                    ? state.effects.contains(Self.padEffects[pad]) : state.isKeyLocked)
            }
            light(pads, 0x23, state.loop != nil)
            result.append(MIDIMessage(
                0xB0 + UInt8(index), Self.effectAmount, UInt8((state.effectAmount * 127).rounded())))
        }
        return result
    }
}
