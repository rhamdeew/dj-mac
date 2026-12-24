import Foundation

/// How to get from one track to the next. Every style hands over on the new track's drop.
public enum MixStyle: String, Codable, Sendable, CaseIterable {
    /// Picks a fitting style, and varies them over a set.
    case auto
    /// Slow crossfade, trading the bass in the middle.
    case blend
    /// The new track slips in without bass, then takes the bass over in one move.
    case bassSwap = "bass_swap"
    /// The old track thins out through a high-pass filter until the new one drops.
    case filter
    /// The old track is caught in a loop that gets shorter and shorter, then the new one drops.
    case loopRoll = "loop_roll"
    /// The old track echoes away under the new one's drop. Needs no matching tempo.
    case echo
    /// Instant switch on the drop. Needs no matching tempo.
    case cut

    /// Whether both tracks run on the same beat during the transition.
    public var matchesBeats: Bool { [.blend, .bassSwap, .filter, .loopRoll].contains(self) }

    var usualBeats: Int {
        switch self {
        case .cut: 0
        case .echo: 8
        case .loopRoll: 16
        default: 32
        }
    }

    /// When the new track takes over, as a share of the transition.
    var handover: Double {
        switch self {
        case .auto, .blend, .bassSwap: 0.5
        case .filter: 0.75
        case .loopRoll, .echo: 1
        case .cut: 0
        }
    }

    /// Positions of the mixer controls, -1...1. `fader` runs from 0 (old track) to 1 (new track).
    struct Moves: Equatable {
        struct Channel: Equatable { var low = 0.0, mid = 0.0, high = 0.0, filter = 0.0 }
        var fader = 0.0
        var old = Channel(), new = Channel()
    }

    /// - Parameters:
    ///   - beat: beats since the transition started.
    ///   - beats: its length.
    ///   - lead: beats until the next mixer tick, so the incoming kick opens on time.
    func moves(at beat: Double, of beats: Double, lead: Double = 0) -> Moves {
        guard beat < beats else { return Moves(fader: 1) }
        /// 0 before `from`, 1 after `to`, both as shares of the transition.
        func ramp(_ from: Double, _ to: Double) -> Double { ((beat / beats - from) / (to - from)).clamped(to: 0...1) }
        var moves = Moves()
        switch self {
        case .auto, .cut:
            break
        case .blend:
            moves.fader = ramp(0, 1)
            let trade = ramp(0.35, 0.5)
            moves.new = .init(low: trade - 1, mid: -0.3 * (1 - ramp(0, 0.5)))
            moves.old = .init(low: -trade, mid: -0.3 * ramp(0.5, 1))
        case .bassSwap:
            // Trade bass over the last half beat. The EQ cuts 40 dB per knob unit,
            // so convert equal-power gains back to knob positions.
            let swap = (1 + 2 * (beat + lead - handover * beats)).clamped(to: 0...1)
            func low(_ share: Double) -> Double { log10(max(0.01, sin(share * .pi / 2))) / 2 }
            moves.fader = 0.5 * ramp(0, 0.25) + 0.5 * ramp(0.65, 1)
            moves.new = .init(low: low(swap), mid: -0.5 * (1 - ramp(0.2, 0.5)), high: -0.6 * (1 - ramp(0, 0.35)))
            moves.old = .init(low: low(1 - swap), mid: -0.5 * ramp(0.5, 0.8), high: -0.6 * ramp(0.6, 0.95))
        case .filter:
            let swap = (beat - handover * beats + 1).clamped(to: 0...1)
            moves.fader = 0.5 * ramp(0, 0.4) + 0.5 * ramp(0.75, 1)
            moves.new = .init(low: swap - 1, mid: -0.4 * (1 - ramp(0.2, 0.75)))
            moves.old.filter = 0.75 * ramp(0, 0.75) + 0.2 * ramp(0.75, 1)
        case .loopRoll:
            moves.old.filter = 0.65 * ramp(0, 1)
        case .echo:
            moves.old = .init(low: -0.7 * ramp(0, 1), filter: 0.4 * ramp(0.25, 1))
        }
        return moves
    }

    /// Loop length for the old track.
    func loop(at beat: Double, of beats: Double) -> Double? {
        guard self == .loopRoll else { return nil }
        let left = (beats - beat) / beats
        return left > 0.5 ? 4 : left > 0.25 ? 2 : left > 0.125 ? 1 : 0.5
    }

    /// Whether the old track feeds the echo.
    func echoes(at beat: Double, of beats: Double) -> Bool {
        self == .echo || self == .loopRoll && beat > beats * 0.75
    }
}
