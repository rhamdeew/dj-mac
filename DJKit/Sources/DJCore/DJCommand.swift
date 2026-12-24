import DJAudio
import DJLibrary
import Foundation

/// Every action in the app. The UI, controllers and the auto mixer all use these.
public enum DJCommand: Codable, Sendable, Equatable {
    case load(DeckID, URL)
    case play(DeckID)
    case pause(DeckID)
    case togglePlay(DeckID)
    /// Play a short fragment backwards without moving the beat grid.
    case slipReverse(DeckID, beats: Double)
    case setReverse(DeckID, Bool)
    case setStemGain(DeckID, Stem, Double)
    case brakeEcho(DeckID)
    case setSlipPad(DeckID, SlipPad?)
    /// Seconds from the start of the track.
    case seek(DeckID, Double)
    /// Cue button down. Playing: return to the cue point and stop. Stopped: set the cue point here,
    /// or, when already on it, play until `cueUp`.
    case cueDown(DeckID)
    case cueUp(DeckID)
    /// Jumps to a saved hot cue, or saves the current position if the slot is empty.
    case hotCue(DeckID, Int)
    case clearHotCue(DeckID, Int)
    /// Starts a loop on the nearest beat, or ends the current one.
    case toggleLoop(DeckID)
    /// Marks the start of a loop on the nearest beat; `loopOut` marks its end and starts it.
    case loopIn(DeckID)
    case loopOut(DeckID)
    /// Loop length in beats. Also resizes a running loop.
    case setLoopBeats(DeckID, Double)
    /// Shifts the track by some seconds through a brief speed change, to line up beats.
    case nudge(DeckID, Double)
    /// Hand on the record: the track stops and follows `scratchMove` until `scratchEnd`.
    case scratchBegin(DeckID)
    /// Seconds of track to move, negative for backwards.
    case scratchMove(DeckID, Double)
    case scratchEnd(DeckID)
    /// Speed change as a fraction: 0.04 is 4% faster. During sync it moves both decks.
    case setTempo(DeckID, Double)
    /// Locks both decks together. The deck being heard sets the tempo; moving the mix to the other
    /// deck glides both to that track's own tempo. Works the same from either deck.
    case setSync(DeckID, Bool)
    /// Keep the original pitch when the tempo changes.
    case setKeyLock(DeckID, Bool)
    /// 0...1
    case setVolume(DeckID, Double)
    /// -1 (cut) ... 1 (boost)
    case setEQ(DeckID, EQBand, Double)
    /// -1 (only bass) ... 0 (off) ... 1 (only treble)
    case setFilter(DeckID, Double)
    case setEffect(DeckID, Effect, Bool)
    /// 0...1. Strength of all effects on the deck.
    case setEffectAmount(DeckID, Double)
    /// 0...1. Does not affect the headphones.
    case setMainVolume(Double)
    /// Hear a deck in the headphones before the audience does.
    case setHeadphoneCue(DeckID, Bool)
    /// 0 (only cued decks) ... 1 (only the main mix)
    case setHeadphoneMix(Double)
    /// 0...1
    case setHeadphoneVolume(Double)
    /// Device id, or nil to follow the system default.
    case setMainOutput(String?)
    /// Device id, or nil for no headphones.
    case setHeadphoneOutput(String?)
    /// -1 (deck A) ... 1 (deck B)
    case setCrossfader(Double)
    /// When on, moving the crossfader toward a stopped deck starts it, if the other one is playing.
    case setFaderStart(Bool)
    /// One tap on the beat of the playing track. Four taps set its BPM.
    case tapBPM(DeckID)

    /// Marks the current position as the first beat of a bar.
    case setFirstBeat(DeckID)

    /// Moves the library selection by some rows.
    case browse(Int)
    /// Loads the selected track, unless the deck is playing.
    case loadSelected(DeckID)

    /// Files or folders.
    case importFiles([URL])
    case removeTracks([Track.ID])
    case setBPM(Track.ID, Double)
    case redetectBPM([Track.ID])
}

extension DJCommand {
    /// Whether this changes what the audience hears from the decks, and so takes the mix from an agent.
    var touchesTheMix: Bool {
        switch self {
        case .setHeadphoneCue, .setHeadphoneMix, .setHeadphoneVolume, .setMainVolume, .setMainOutput, .setHeadphoneOutput,
             .setFaderStart, .tapBPM, .setFirstBeat, .clearHotCue, .browse, .importFiles, .removeTracks, .setBPM, .redetectBPM:
            false
        default:
            true
        }
    }
}
