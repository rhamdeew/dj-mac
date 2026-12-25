import DJAudio
import Foundation

/// A transition as curves for the mixer controls. Both tracks run in sync from its first beat.
/// Agents can write their own, and some built-in styles are made of them.
public struct TransitionPlan: Codable, Sendable, Equatable {
    public struct Move: Codable, Sendable, Equatable {
        /// `fader`, `tempo`, or a deck and a knob, such as `old.low`.
        public let control: String
        /// Pairs of beat and value, joined by straight lines. Two points on one beat make a jump.
        public let points: [[Double]]

        public init(control: String, points: [[Double]]) { (self.control, self.points) = (control, points) }

        func value(at beat: Double) -> Double {
            guard let next = points.firstIndex(where: { $0[0] > beat }) else { return points.last![1] }
            guard next > 0 else { return points[0][1] }
            let a = points[next - 1], b = points[next]
            return a[1] + (b[1] - a[1]) * (beat - a[0]) / (b[0] - a[0])
        }
    }

    public let beats: Double
    /// Beat on which the new track takes over.
    public let handover: Double
    public let moves: [Move]
    /// Pairs of beat and loop length for the old track. Length 0 lets it run on.
    public let loops: [[Double]]

    public init(beats: Double, handover: Double, moves: [Move], loops: [[Double]] = []) {
        (self.beats, self.handover, self.moves, self.loops) = (beats, handover, moves, loops)
    }

    // MARK: Controls

    private static let bands = ["low", "mid", "high"]
    private static let stems: [String: Stem] = ["vocals": .vocals, "drums": .drums, "bass": .bass, "other": .other]
    private static let effects: [String: Effect] = [
        "echo": .echo, "reverb": .reverb, "flanger": .flanger, "phaser": .phaser, "ping_pong": .pingPong,
    ]

    private static func knob(_ control: String) -> (isOld: Bool, name: String)? {
        let parts = control.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, ["old", "new"].contains(parts[0]) else { return nil }
        return (parts[0] == "old", String(parts[1]))
    }

    private static func range(_ control: String) -> ClosedRange<Double>? {
        if ["fader", "tempo"].contains(control) { return 0...1 }
        guard let name = knob(control)?.name else { return nil }
        if bands.contains(name) { return -1...0 }
        if name == "filter" { return -1...1 }
        return stems[name] != nil || effects[name] != nil ? 0...1 : nil
    }

    /// Checks everything that could not be performed. Taste is left to `warnings`.
    func validate() throws {
        func fail(_ text: String) -> AutoMixer.Problem { .init(text) }
        guard (4...128).contains(beats) else { throw fail("beats must be 4 to 128.") }
        guard (0...beats).contains(handover), handover.truncatingRemainder(dividingBy: 4) == 0 else {
            throw fail("handover must be a whole bar within the transition: 0, 4, 8 and so on, up to beats.")
        }
        guard moves.contains(where: { $0.control == "fader" }) else { throw fail("moves must include fader.") }
        guard Set(moves.map(\.control)).count == moves.count else { throw fail("Give each control only once.") }
        var effects: [Bool: String] = [:]
        for move in moves {
            guard let range = Self.range(move.control) else {
                throw fail("""
                Unknown control \(move.control). Use fader, tempo, or old. or new. followed by low, mid, high, filter, \
                vocals, drums, bass, other, echo, reverb, flanger, phaser or ping_pong.
                """)
            }
            guard (1...64).contains(move.points.count), move.points.allSatisfy({ $0.count == 2 }) else {
                throw fail("\(move.control) needs 1 to 64 points, each [beat, value].")
            }
            guard Self.rises(move.points.map { $0[0] }), move.points.allSatisfy({ (0...beats).contains($0[0]) }) else {
                throw fail("The beats of \(move.control) must be in order, from 0 to \(beats.plain).")
            }
            guard move.points.allSatisfy({ range.contains($0[1]) }) else {
                throw fail("\(move.control) goes from \(range.lowerBound.plain) to \(range.upperBound.plain).")
            }
            if let knob = Self.knob(move.control), Self.effects[knob.name] != nil {
                guard effects.updateValue(knob.name, forKey: knob.isOld) == nil else {
                    throw fail("Use one effect per track in a transition.")
                }
            }
        }
        guard loops.count <= 64, loops.allSatisfy({ $0.count == 2 && (0..<beats).contains($0[0]) }), Self.rises(loops.map { $0[0] }),
              loops.allSatisfy({ $0[1] == 0 || (0.25...16).contains($0[1]) && DJController.loopLengths.contains($0[1]) }) else {
            throw fail("loops must be [beat, length] in order, with lengths 16, 8, 4, 2, 1, 0.5, 0.25, or 0 to stop looping.")
        }
    }

    private static func rises(_ values: [Double]) -> Bool {
        values.allSatisfy(\.isFinite) && zip(values, values.dropFirst()).allSatisfy { $0 <= $1 }
    }

    var ridesTempo: Bool { moves.contains { $0.control == "tempo" } }
    var movesVocals: Bool { moves.contains { Self.knob($0.control)?.name == "vocals" } }
    public var usesStems: Bool { needsStems(old: true) || needsStems(old: false) }

    func needsStems(old: Bool) -> Bool {
        moves.contains { move in Self.knob(move.control).map { $0.isOld == old && Self.stems[$0.name] != nil } ?? false }
    }

    // MARK: Performing

    /// - Parameter lead: beats until the next mixer tick, so that a kick on a jump is not clipped.
    func moves(at beat: Double, lead: Double = 0) -> MixStyle.Moves {
        guard beat < beats else { return .init(fader: 1) }
        var result = MixStyle.Moves()
        for move in moves {
            let value = move.value(at: min(beat + lead, beats))
            if move.control == "fader" { result.fader = value }
            guard let (isOld, name) = Self.knob(move.control) else { continue }
            let deck: WritableKeyPath<MixStyle.Moves, MixStyle.Moves.Channel> = isOld ? \.old : \.new
            switch name {
            case "low": result[keyPath: deck].low = value
            case "mid": result[keyPath: deck].mid = value
            case "high": result[keyPath: deck].high = value
            case "filter": result[keyPath: deck].filter = value
            default:
                if let stem = Self.stems[name] { result[keyPath: deck].stems[stem] = value }
                if let effect = Self.effects[name] { (result[keyPath: deck].effect, result[keyPath: deck].amount) = (effect, value) }
            }
        }
        return result
    }

    /// Loop length for the old track. Nil before the first one, 0 to let it run on.
    func loop(at beat: Double) -> Double? { loops.last { $0[0] <= beat }?[1] }

    func tempoShare(at beat: Double) -> Double? { moves.first { $0.control == "tempo" }?.value(at: beat) }

    // MARK: Advice

    /// What is likely to sound wrong. Whoever planned it may still want it.
    public var warnings: [String] {
        var result: [String] = []
        func longest(_ isTrue: (MixStyle.Moves) -> Bool) -> (from: Double, to: Double) {
            var best = (from: 0.0, to: 0.0), start: Double?
            for beat in stride(from: 0, through: beats, by: 0.25) {
                if beat < beats, isTrue(moves(at: beat)) { start = start ?? beat; continue }
                if let from = start, beat - from > best.to - best.from { best = (from, beat) }
                start = nil
            }
            return best
        }
        func note(_ span: (from: Double, to: Double), over limit: Double, _ text: String) {
            if span.to - span.from > limit { result.append("\(text) from beat \(span.from.plain) to \(span.to.plain).") }
        }
        note(longest { min($0.oldBass, $0.newBass) > 0.3 }, over: 4, "Both tracks have their bass in")
        note(longest { max($0.oldBass, $0.newBass) < 0.2 }, over: 8, "Neither track has its bass in")
        note(longest { max($0.oldLevel, $0.newLevel) < 0.1 }, over: 0.5, "Almost nothing can be heard")
        for move in moves {
            guard let end = move.points.last?[1] else { continue }
            let knob = Self.knob(move.control)
            let target = move.control == "fader" || knob.map { Self.stems[$0.name] != nil } ?? false ? 1.0 : 0
            if move.control == "fader" || knob?.isOld == false, abs(end - target) > 0.2 {
                result.append("\(move.control) jumps from \(end.plain) to \(target.plain) at the end.")
            }
        }
        return result
    }
}

extension MixStyle.Moves {
    /// How loud each track is, 0...1, by the crossfader and its stems.
    var oldLevel: Double { cos(fader * .pi / 2) * old.loudestStem }
    var newLevel: Double { sin(fader * .pi / 2) * new.loudestStem }
    var oldBass: Double { cos(fader * .pi / 2) * old.bass }
    var newBass: Double { sin(fader * .pi / 2) * new.bass }
}

private extension MixStyle.Moves.Channel {
    var loudestStem: Double { Stem.allCases.map { stems[$0] ?? 1 }.max()! }
    /// A high-pass filter takes the bass away early in its way.
    var bass: Double {
        pow(10, 2 * low) * max(stems[.bass] ?? 1, stems[.drums] ?? 1) * (1 - filter / 0.3).clamped(to: 0...1)
    }
}

// MARK: - Built-in plans

extension MixStyle {
    /// The curves of styles that are made of them. The others are in `moves(at:of:)`.
    public func plan(beats: Double) -> TransitionPlan? {
        // The handover belongs on a bar line, unless the transition is too short for that.
        let b = beats, h = b < 8 || handover == 1 ? handover * b : (handover * b / 4).rounded(.down) * 4
        func at(_ share: Double, _ value: Double) -> [Double] { [share * b, value] }
        /// From one value to another over the half beat before `beat`.
        func swap(_ control: String, _ beat: Double, _ from: Double, _ to: Double) -> TransitionPlan.Move {
            .init(control: control, points: [[0, from], [beat - 0.5, from], [beat, to]])
        }
        /// The new bass comes in as the old one leaves, at equal power.
        let bass: [TransitionPlan.Move] = [
            .init(control: "new.low", points: [[0, -1], [h - 0.5, -1], [h - 0.25, -0.075], [h, 0]]),
            .init(control: "old.low", points: [[0, 0], [h - 0.5, 0], [h - 0.25, -0.075], [h, -1]]),
        ]
        func make(_ moves: [TransitionPlan.Move], loops: [[Double]] = []) -> TransitionPlan {
            TransitionPlan(beats: b, handover: h, moves: moves, loops: loops)
        }
        switch self {
        case .eqSwap:
            return make(bass + [
                .init(control: "fader", points: [at(0, 0), at(0.125, 0.5), [h - 1, 0.5], [h + 1, 0.6], at(0.75, 0.6), at(1, 1)]),
                swap("new.high", b / 4, -0.6, 0), swap("old.high", b / 4, 0, -0.6),
                swap("new.mid", b * 0.75, -0.25, 0), swap("old.mid", b * 0.75, 0, -0.7),
            ])
        case .longBlend:
            return make(bass + [
                .init(control: "fader", points: [at(0, 0), at(0.25, 0.4), [h - 1, 0.45], [h + 1, 0.65], at(1, 1)]),
                .init(control: "new.high", points: [at(0, -0.6), at(0.25, 0)]),
                .init(control: "old.high", points: [at(0.25, 0), at(0.5, -0.3)]),
                .init(control: "new.mid", points: [at(0.25, -0.6), at(0.5, 0)]),
                .init(control: "old.mid", points: [at(0.5, 0), at(0.75, -0.3), at(1, -0.6)]),
            ])
        case .doubleDrop:
            return make(bass + [
                .init(control: "fader", points: [at(0, 0), at(0.25, 0.4), [h, 0.5], at(0.75, 0.5), at(1, 1)]),
                .init(control: "new.mid", points: [at(0, -0.4), [h - 0.5, -0.2], [h, 0]]),
                .init(control: "old.filter", points: [at(0.75, 0), at(1, 0.7)]),
            ])
        case .loopOut:
            return make(bass + [
                .init(control: "fader", points: [at(0, 0), at(0.375, 0.35), [h - 1, 0.35], [h + 1, 0.65], at(1, 1)]),
                .init(control: "new.mid", points: [at(0, -0.5), at(0.5, 0)]),
                .init(control: "old.filter", points: [[h, 0], at(1, 0.8)]),
            ], loops: [[0, 16], at(0.5, 8), at(0.75, 4), at(0.875, 2)])
        case .buildDrop:
            return make([
                .init(control: "fader", points: [at(0, 0), at(0.25, 0), [b - 0.5, 0.45], [b, 1]]),
                .init(control: "tempo", points: [at(0, 0), at(0.9, 1)]),
                .init(control: "new.low", points: [[0, -1], [b - 0.25, -1], [b, 0]]),
                .init(control: "old.filter", points: [at(0, 0), at(1, 0.75)]),
                .init(control: "old.reverb", points: [at(0.5, 0), at(1, 0.6)]),
            ])
        case .chop:
            // One beat of the new track at a time, more and more often.
            let cuts = [b - 9, b - 5, b - 3].filter { $0 >= b / 4 }
            return make([
                .init(control: "fader", points: [[0, 0]] + cuts.flatMap { [[$0, 0], [$0, 1], [$0 + 1, 1], [$0 + 1, 0]] } + [[b - 1, 0], [b - 1, 1]]),
                // The tempo has to arrive first, or it would wobble with every cut.
                .init(control: "tempo", points: [[0, 0], [cuts.first ?? b / 2, 1]]),
            ])
        case .vocalOver:
            return make(bass + [
                .init(control: "fader", points: [at(0, 0), at(0.25, 0.4), [h, 0.5], at(0.8, 0.5), at(1, 1)]),
                swap("old.drums", h, 1, 0), swap("old.bass", h, 1, 0), swap("old.other", h, 1, 0),
                .init(control: "new.vocals", points: [at(0.8, 0), at(1, 1)]),
                .init(control: "old.vocals", points: [at(0.8, 1), at(1, 0)]),
            ])
        case .drumSwap:
            return make([
                .init(control: "fader", points: [at(0, 0), at(0.25, 0.5), at(0.75, 0.5), at(1, 1)]),
                swap("new.drums", h, 0, 1), swap("new.bass", h, 0, 1), swap("old.drums", h, 1, 0), swap("old.bass", h, 1, 0),
                .init(control: "old.mid", points: [[h, 0], at(1, -0.5)]),
            ])
        default:
            return nil
        }
    }
}

extension Double {
    /// For agents: always a decimal point, whatever the user's region.
    var plain: String { String(format: "%g", self) }
}
