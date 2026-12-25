import DJAudio
import Foundation

/// A part of a track that sounds alike, and what changes where it starts.
public struct SongSection: Sendable, Equatable {
    public enum Kind: String, Sendable { case intro, main, breakdown, outro }
    public enum Change: String, Sendable {
        case bassIn = "bass in", bassOut = "bass out", midsUp = "mids up", midsDown = "mids down"
        case highsUp = "highs up", highsDown = "highs down", newHarmony = "new harmony"
    }

    public fileprivate(set) var start: Double, end: Double
    public fileprivate(set) var bars: Int
    public fileprivate(set) var kind = Kind.main
    /// Compared to the loudest parts of this track, 0...1.
    public fileprivate(set) var bass: Double, mids: Double, highs: Double
    public let changes: [Change]

    private static let barsPerBlock = 4

    /// Compares blocks of four bars, in step with the track's phrases.
    static func find(in map: SongMap, bar: Double, levels: (_ starts: [Double], _ span: Double) throws -> [SoundLevels]) rethrows -> [SongSection] {
        let block = bar * Double(barsPerBlock)
        let first = map.phraseStart + ((map.firstBar - map.phraseStart) / block + 0.01).rounded(.down) * block
        let starts = Array(stride(from: first, to: map.end - bar, by: block))
        let sounds = try levels(starts, block)
        guard !sounds.isEmpty else { return [] }

        let (bass, mids, highs) = relative(sounds)
        let harmony = harmonyChanges(sounds.map(\.notes))

        var sections: [SongSection] = []
        for i in sounds.indices {
            var changes: [Change] = []
            if let last = sections.last {
                func compare(_ new: Double, _ old: Double, _ limit: Double, _ up: Change, _ down: Change) {
                    if new - old > limit { changes.append(up) } else if old - new > limit { changes.append(down) }
                }
                compare(bass[i], last.bass, 0.3, .bassIn, .bassOut)
                compare(mids[i], last.mids, 0.3, .midsUp, .midsDown)
                compare(highs[i], last.highs, 0.3, .highsUp, .highsDown)
                if harmony[i] { changes.append(.newHarmony) }
            }
            let end = min(starts[i] + block, map.end)
            if changes.isEmpty, var last = sections.popLast() {
                let old = Double(last.bars), new = Double(barsPerBlock)
                func average(_ a: Double, _ b: Double) -> Double { (a * old + b * new) / (old + new) }
                (last.bass, last.mids, last.highs) = (average(last.bass, bass[i]), average(last.mids, mids[i]), average(last.highs, highs[i]))
                (last.end, last.bars) = (end, last.bars + barsPerBlock)
                sections.append(last)
            } else {
                sections.append(SongSection(
                    start: max(starts[i], 0), end: end, bars: barsPerBlock, bass: bass[i], mids: mids[i], highs: highs[i], changes: changes))
            }
        }

        let isMain = sections.map { $0.bass >= 0.5 }
        let opening = isMain.firstIndex(of: true) ?? 0, closing = isMain.lastIndex(of: true) ?? sections.count - 1
        for i in sections.indices where !isMain[i] && isMain.contains(true) {
            sections[i].kind = i < opening ? .intro : i > closing ? .outro : .breakdown
        }
        return sections
    }

    /// Levels compared to the loudest parts of the track, 0...1.
    static func relative(_ sounds: [SoundLevels]) -> (bass: [Double], mids: [Double], highs: [Double]) {
        let loudest = sounds.map { max($0.bass, $0.mids, $0.highs) }.max() ?? 0
        func relative(_ values: [Double]) -> [Double] {
            guard !values.isEmpty else { return [] }
            let loud = values.sorted()[Int(Double(values.count - 1) * 0.9)]
            // Nobody hears changes in a range 40 dB below the rest.
            return values.map { loud > loudest * 0.01 ? min($0 / loud, 1) : 0 }
        }
        return (relative(sounds.map(\.bass)), relative(sounds.map(\.mids)), relative(sounds.map(\.highs)))
    }

    /// Blocks where the notes of the next eight bars differ most from the eight before.
    private static func harmonyChanges(_ notes: [[Double]]) -> [Bool] {
        func average(_ range: Range<Int>) -> [Double] {
            (0..<12).map { note in notes[range].reduce(0) { $0 + $1[note] } / Double(range.count) }
        }
        let distances = notes.indices.map { i -> Double in
            guard i >= 2, i + 2 <= notes.count else { return 0 }
            // Half the sum of differences: 0 for the same notes, 1 for none in common.
            return zip(average(i - 2..<i), average(i..<i + 2)).reduce(0) { $0 + abs($1.0 - $1.1) } / 2
        }
        return distances.indices.map { i in
            distances[i] > harmonyLimit && distances[i] == distances[max(i - 1, 0)...min(i + 1, distances.count - 1)].max()
        }
    }

    private static let harmonyLimit = 0.12
}

extension LoadedTrack {
    /// Slow: call off the main thread.
    public func sections(_ map: SongMap, bpm: Double) throws -> [SongSection] {
        try SongSection.find(in: map, bar: 240 / bpm) { try soundLevels(at: $0, span: $1) }
    }
}
