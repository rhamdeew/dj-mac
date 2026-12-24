import DJAudio
import DJLibrary
import Foundation

/// Every action in the app. The UI sends these now; MIDI and MCP will send the same ones.
public enum DJCommand: Codable, Sendable, Equatable {
    case load(DeckID, URL)
    case play(DeckID)
    case pause(DeckID)
    case togglePlay(DeckID)
    /// Seconds from the start of the track.
    case seek(DeckID, Double)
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
    /// -1 (deck A) ... 1 (deck B)
    case setCrossfader(Double)
    /// One tap on the beat of the playing track. Four taps set its BPM.
    case tapBPM(DeckID)

    /// Marks the current position as the first beat of a bar.
    case setFirstBeat(DeckID)

    /// Files or folders.
    case importFiles([URL])
    case removeTracks([Track.ID])
    case setBPM(Track.ID, Double)
    case redetectBPM([Track.ID])
}
