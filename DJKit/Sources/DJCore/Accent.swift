import DJAudio
import Foundation

/// A short effect while one track plays alone. It leads into a bar line and ends there.
public enum Accent: String, Codable, CaseIterable, Sendable {
    case flanger, filter, reverse, echo, phaser, pingPong = "ping_pong", reverb, brake, stutter

    var usualBeats: Double {
        switch self {
        case .reverse, .brake, .stutter: 1
        case .echo: 2
        case .reverb: 4
        case .flanger, .filter, .phaser, .pingPong: 8
        }
    }

    var possibleBeats: ClosedRange<Double> {
        switch self {
        case .brake: 1...1
        case .reverse: 1...2 // the renderer reverses for 2 seconds at most
        case .stutter: 1...4
        default: 2...32
        }
    }

    /// Strength at the peak. Nil if there is nothing to adjust.
    var usualAmount: Double? {
        switch self {
        case .phaser: 0.68
        case .pingPong, .filter: 0.32
        case .flanger: 0.38
        case .echo: 0.30
        case .reverb: 0.45
        case .reverse, .brake, .stutter: nil
        }
    }

    var effect: Effect? {
        switch self {
        case .flanger: .flanger
        case .phaser: .phaser
        case .pingPong: .pingPong
        case .echo: .echo
        case .reverb: .reverb
        case .filter, .reverse, .brake, .stutter: nil
        }
    }

    /// These two sound alike, so they should not follow each other.
    var isSweep: Bool { self == .flanger || self == .phaser }

    /// Share of the peak strength, with some beats left.
    func shape(left: Double, of beats: Double) -> Double {
        let ramp = min(2, beats / 4), done = beats - left
        return switch self {
        case .flanger, .phaser, .pingPong: min(1, done / ramp, left / ramp)
        case .filter: min(done / (beats * 0.75), left / (beats * 0.25))
        case .echo: min(1, done / ramp)
        case .reverb: min(1, done / min(2, beats / 2))
        case .reverse, .brake, .stutter: 0
        }
    }

    /// Every accent once, in random order.
    static func round(after last: Accent?) -> [Accent] {
        while true {
            let order = allCases.shuffled()
            let all = (last.map { [$0] } ?? []) + order
            if zip(all, all.dropFirst()).allSatisfy({ $0 != $1 && !($0.isSweep && $1.isSweep) }) { return order }
        }
    }
}

/// An accent that an agent placed in a track.
public struct PlannedAccent: Codable, Sendable, Equatable {
    public let effect: Accent
    /// Seconds into the track where it ends, such as the start of a section. Moves to the nearest bar line.
    public let into: Double
    public let beats: Double
    /// Nil takes the usual strength.
    public let amount: Double?

    public init(effect: Accent, into: Double, beats: Double? = nil, amount: Double? = nil) {
        (self.effect, self.into, self.beats, self.amount) = (effect, into, beats ?? effect.usualBeats, amount)
    }

    func validate() throws {
        func fail(_ text: String) -> AutoMixer.Problem { .init(text) }
        let name = effect.rawValue, range = effect.possibleBeats
        guard into.isFinite, into >= 0 else { throw fail("into must be seconds from the start of the track.") }
        guard range.contains(beats) else {
            throw fail("\(name) lasts \(range.lowerBound == range.upperBound ? "1 beat" : "\(Int(range.lowerBound)) to \(Int(range.upperBound)) beats").")
        }
        guard let amount else { return }
        guard effect.usualAmount != nil else { throw fail("\(name) has no amount.") }
        guard (effect == .filter ? -1...1 : 0...1).contains(amount) else {
            throw fail("The amount of \(name) goes from \(effect == .filter ? "-1" : "0") to 1.")
        }
    }

    /// Seconds of the track it covers.
    func span(period: Double) -> Range<Double> { into - beats * period..<into }

    static func validate(_ all: [PlannedAccent], in track: (duration: Double, period: Double)) throws {
        guard all.count <= 16 else { throw AutoMixer.Problem("Use at most 16 effects per track.") }
        for one in all {
            try one.validate()
            let span = one.span(period: track.period)
            guard span.lowerBound >= 0, span.upperBound <= track.duration else {
                throw AutoMixer.Problem("\(one.effect.rawValue) into \(one.into.plain) does not fit in the track.")
            }
        }
        let spans = all.map { $0.span(period: track.period) }.sorted { $0.lowerBound < $1.lowerBound }
        guard zip(spans, spans.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }) else {
            throw AutoMixer.Problem("Effects must not overlap. Give each its own moment.")
        }
    }
}
