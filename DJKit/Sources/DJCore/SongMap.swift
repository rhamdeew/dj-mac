import DJAudio
import DJLibrary
import Foundation

/// Where the exciting parts of a track are, read from its bass level in blocks of four bars.
public struct SongMap: Sendable {
    /// Seconds where the bass comes in hard.
    public private(set) var drops: [Double] = []
    /// Seconds where the bass falls away.
    public private(set) var breakdowns: [Double] = []
    /// Anchor for eight-bar phrases, in seconds. Falls back to the original grid.
    public let phraseStart: Double
    /// The first bar with sound.
    public let firstBar: Double
    /// End of the sound.
    public let end: Double
    /// Where the track is in full swing for the first time.
    public private(set) var peak: Double

    private let grid: BeatGrid
    private static let beatsPerBlock = 16.0

    public init(waveform: WaveformDetail, grid: BeatGrid) {
        self.grid = grid
        let rate = WaveformDetail.pointsPerSecond
        let start = Double(waveform.peaks.firstIndex { $0 > 0.02 } ?? 0) / rate
        end = Double(waveform.peaks.lastIndex { $0 > 0.02 } ?? 0) / rate
        // The first kick itself may be detected a moment after its beat line.
        let bar = 240 / grid.bpm
        firstBar = max(grid.firstBeat + ((start - 0.05 - grid.firstBeat) / bar).rounded(.up) * bar, 0)
        peak = firstBar

        let block = Self.beatsPerBlock * 60 / grid.bpm
        func levels(_ values: [Float], at times: [Double], span: Double) -> [Double] {
            times.map { time in
                let from = min(max(Int(time * rate), 0), values.count)
                let part = values[from..<max(min(Int((time + span) * rate), values.count), from)]
                return part.isEmpty ? 0 : Double(part.reduce(0, +)) / Double(part.count)
            }
        }
        let bars = Array(stride(from: grid.firstBeat, to: end - bar * 0.9, by: bar))
        let offset = Self.phraseOffset(levels(waveform.lows, at: bars, span: bar))
        phraseStart = grid.firstBeat + Double(offset) * bar
        // Include the partial block before an offset intro so the first drop has a baseline.
        let phase = offset % 4
        let origin = grid.firstBeat + Double(phase == 0 ? 0 : phase - 4) * bar
        let times = Array(stride(from: origin, to: end - block / 2, by: block))
        let lows = levels(waveform.lows, at: times, span: block)
        let full = levels(waveform.peaks, at: times, span: block)
        let most = lows.max() ?? 0
        if most > 0.03 {
            for i in lows.indices.dropFirst() {
                let change = (lows[i] - lows[i - 1]) / most
                if change > 0.3, lows[i] > 0.6 * most { drops.append(times[i]) }
                if change < -0.3 { breakdowns.append(times[i]) }
            }
        }
        if let drop = drops.first, drop < end * 0.6 {
            peak = drop
        } else if let loud = full.firstIndex(where: { $0 >= 0.75 * (full.max() ?? 0) }) {
            peak = max(times[loud], firstBar)
        }
    }

    /// Repeated, sustained changes at the same bar within eight-bar groups are
    /// stronger evidence than a single loud fill or the onset of the track.
    private static func phraseOffset(_ bars: [Double]) -> Int {
        guard bars.count >= 11, let peak = bars.max(), peak > 0.03 else { return 0 }
        var votes = Array(repeating: 0.0, count: 8)
        var counts = Array(repeating: 0, count: 8)
        for i in 1..<(bars.count - 1) {
            let change = (bars[i] - bars[i - 1]) / peak
            let sustained = (bars[i + 1] - bars[i - 1]) / peak
            guard abs(change) > 0.3, sustained * change > 0.09 else { continue }
            votes[i % 8] += abs(change)
            counts[i % 8] += 1
        }
        let order = votes.indices.sorted { votes[$0] > votes[$1] }
        let best = order[0]
        guard counts[best] >= 2, votes[best] > votes[order[1]] * 1.25 else { return 0 }
        return best
    }

    /// The best moment to hand over to the next track: on an eight-bar phrase, near the wanted play time,
    /// rather when this track breaks down than when it takes off again.
    /// - Parameters:
    ///   - since: where the track took over, in seconds.
    ///   - tail: seconds of the transition that follow the handover.
    func exit(since: Double, playing seconds: Double, earliest: Double, tail: Double) -> Double? {
        let phrase = 32 * 60 / grid.bpm
        let first = phraseStart + ((earliest - phraseStart) / phrase).rounded(.up) * phrase
        guard first <= end - tail else { return nil }
        func near(_ time: Double, _ marks: [Double]) -> Bool { marks.contains { abs($0 - time) < 0.1 } }
        func cost(_ time: Double) -> Double {
            abs(time - since - seconds) / seconds + (near(time, breakdowns) ? -0.35 : 0) + (near(time, drops) ? 0.25 : 0)
        }
        return stride(from: first, through: end - tail, by: phrase).min { cost($0) < cost($1) }
    }
}
