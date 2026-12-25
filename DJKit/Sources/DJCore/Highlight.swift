import DJAudio
import Foundation

/// A passage of up to 16 bars that is likely to excite the audience. An estimate from the sound, not from listeners.
public struct Highlight: Sendable, Equatable {
    public enum Reason: String, Sendable { case drop, fullEnergy = "full energy", vocals, hotCue = "hot cue" }

    public let start: Double, end: Double
    /// 0...1, to compare passages of the same track.
    public let score: Double
    public let reasons: [Reason]

    private static let blocksPerPassage = 4, most = 3

    /// The best passages that do not overlap, best first.
    /// - Parameters:
    ///   - starts: blocks of four bars, in step with the track's phrases.
    ///   - vocals: share of a stretch with singing. Nil without stems.
    static func find(
        starts: [Double], sounds: [SoundLevels], bar: Double, end: Double, phraseStart: Double, hotCues: [Double],
        vocals: ((_ from: Double, _ to: Double) -> Double)?
    ) -> [Highlight] {
        let (bass, mids, highs) = SongSection.relative(sounds)
        let energy = sounds.indices.map { 0.5 * bass[$0] + 0.25 * mids[$0] + 0.25 * highs[$0] }
        func mean(_ range: Range<Int>) -> Double { energy[range].reduce(0, +) / Double(range.count) }
        let block = bar * 4, count = min(blocksPerPassage, starts.count)
        guard count > 0 else { return [] }

        let all = (0...(starts.count - count)).compactMap { i -> Highlight? in
            let lift = i < 1 ? 0 : ((energy[i] - energy[i - 1]) / 0.4).clamped(to: 0...1)
            // Dance music starts new ideas every eight bars. A drop shows better than the phrase anchor where they begin.
            let phrase = ((starts[i] - phraseStart) / block).rounded()
            guard lift > 0.5 || phrase.truncatingRemainder(dividingBy: 2) == 0 || starts.count <= count else { return nil }
            let from = max(starts[i], 0), to = min(starts[i] + Double(count) * block, end)
            let power = mean(i..<i + count)
            let voice = vocals?(from, to)
            let isCue = hotCues.contains { abs($0 - from) < bar }

            var score = 0.6 * power + 0.2 * lift, weight = 0.8
            if let voice { (score, weight) = (score + 0.2 * voice, weight + 0.2) }
            var reasons: [Reason] = []
            if lift > 0.5 { reasons.append(.drop) }
            if power >= 0.85 { reasons.append(.fullEnergy) }
            if let voice, voice > 0.4 { reasons.append(.vocals) }
            if isCue { reasons.append(.hotCue) }
            return Highlight(start: from, end: to, score: min(score / weight + (isCue ? 0.15 : 0), 1), reasons: reasons)
        }
        var best: [Highlight] = []
        // Of equals, the earlier one.
        for one in all.sorted(by: { ($0.score, $1.start) > ($1.score, $0.start) }) where best.count < most {
            guard one.score >= (best.first?.score ?? 0) * 0.6 else { break }
            if best.allSatisfy({ one.end <= $0.start + 0.01 || one.start >= $0.end - 0.01 }) { best.append(one) }
        }
        return best
    }
}
