import DJAudio
import DJLibrary
import Foundation

/// Where the exciting parts of a track are, read from its bass level in blocks of four bars.
public struct SongMap: Sendable {
    /// Seconds where the bass comes in hard.
    public private(set) var drops: [Double] = []
    /// Seconds where the bass falls away.
    public private(set) var breakdowns: [Double] = []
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
        let times = Array(stride(from: grid.firstBeat, to: end - block / 2, by: block))
        func levels(_ values: [Float]) -> [Double] {
            times.map { time in
                let from = min(max(Int(time * rate), 0), values.count)
                let part = values[from..<max(min(Int((time + block) * rate), values.count), from)]
                return part.isEmpty ? 0 : Double(part.reduce(0, +)) / Double(part.count)
            }
        }
        let lows = levels(waveform.lows), full = levels(waveform.peaks)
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

    /// The best moment to hand over to the next track: on an eight-bar phrase, near the wanted play time,
    /// rather when this track breaks down than when it takes off again.
    /// - Parameters:
    ///   - since: where the track took over, in seconds.
    ///   - tail: seconds of the transition that follow the handover.
    func exit(since: Double, playing seconds: Double, earliest: Double, tail: Double) -> Double? {
        let phrase = 32 * 60 / grid.bpm
        let first = grid.firstBeat + ((earliest - grid.firstBeat) / phrase).rounded(.up) * phrase
        guard first <= end - tail else { return nil }
        func near(_ time: Double, _ marks: [Double]) -> Bool { marks.contains { abs($0 - time) < 0.1 } }
        func cost(_ time: Double) -> Double {
            abs(time - since - seconds) / seconds + (near(time, breakdowns) ? -0.35 : 0) + (near(time, drops) ? 0.25 : 0)
        }
        return stride(from: first, through: end - tail, by: phrase).min { cost($0) < cost($1) }
    }
}
