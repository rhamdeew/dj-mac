import DJAudio
import DJLibrary
import Foundation

/// What agents need to know about a track to plan a transition. Slow to read, so keep it.
public struct TrackAnalysis: Sendable {
    public let map: SongMap
    public let sections: [SongSection]
    /// Nil unless stems were prepared for the track.
    public let vocals: VocalActivity?, drums: VocalActivity?
    let grid: BeatGrid
    private let blocks: (starts: [Double], sounds: [SoundLevels])

    /// Call off the main thread.
    public init(url: URL, grid: BeatGrid, stems cache: StemCache) throws {
        let track = try LoadedTrack(url: url)
        self.grid = grid
        map = SongMap(waveform: track.detail, grid: grid)
        var blocks: (starts: [Double], sounds: [SoundLevels]) = ([], [])
        sections = try SongSection.find(in: map, bar: 240 / grid.bpm) { starts, span in
            blocks = (starts, try track.soundLevels(at: starts, span: span))
            return blocks.sounds
        }
        self.blocks = blocks
        let stems = try? track.cachedStems(in: cache)
        vocals = try stems.map { try VocalActivity(track: $0) }
        drums = try stems.map { try VocalActivity(track: $0, stem: .drums) }
    }

    /// The most exciting passages, best first.
    public func highlights(hotCues: [Double] = []) -> [Highlight] {
        Highlight.find(
            starts: blocks.starts, sounds: blocks.sounds, bar: 240 / grid.bpm, end: map.end, phraseStart: map.phraseStart, hotCues: hotCues,
            vocals: vocals.map { activity in { activity.share(from: $0, to: $1) } })
    }

    /// Bars since the last block of four, which is where dance music changes.
    func barsIntoBlock(_ seconds: Double) -> Int {
        let bars = ((seconds - map.phraseStart) * grid.bpm / 240).rounded()
        return Int(bars - (bars / 4).rounded(.down) * 4)
    }
}

/// A transition on paper: which parts of both tracks meet, and what may go wrong.
public struct TransitionCheck: Sendable {
    /// One track during a few beats.
    public struct Part: Sendable {
        /// Seconds into the track.
        public let at: Double
        /// Nil before the start and after the end of the sound.
        public let section: SongSection?
        /// Share of the time, 0...1. Nil without stems.
        public let vocals: Double?
        /// By the crossfader and stems, 0...1.
        public let level: Double
    }

    public struct Slot: Sendable {
        public let beat: Double
        public let old: Part, new: Part
    }

    public let beats: Double, handover: Double
    public let start: Double, leave: Double, entry: Double, land: Double
    public let slots: [Slot]
    public let warnings: [String]
}

extension AutoMixer {
    /// Works a transition out without loading or playing anything. `step` needs a time for each track.
    public func check(_ step: MixStep, after old: TrackAnalysis, into new: TrackAnalysis) throws -> TransitionCheck {
        let style = step.style == .auto ? .bassSwap : step.style
        guard style.matchesBeats else { throw Problem("\(style.rawValue) does not overlap the tracks, so there is nothing to check.") }
        guard (step.style == .custom) == (step.plan != nil) else { throw Problem("Give moves together with style custom.") }
        try step.plan?.validate()
        let beats = step.plan?.beats ?? Double(step.beats ?? style.usualBeats)
        guard (4...128).contains(beats) else { throw Problem("beats must be 4 to 128.") }
        let curves = step.plan ?? style.plan(beats: beats)
        let handover = curves?.handover ?? style.handover * beats
        let ratio = [0.5, 1, 2].min { abs(log2(old.grid.bpm / $0 / new.grid.bpm)) < abs(log2(old.grid.bpm / $1 / new.grid.bpm)) }!
        // Seconds of each track per beat of the old one.
        let oldBeat = 60 / old.grid.bpm, newBeat = 60 / (new.grid.bpm * ratio)

        let start: Double, entry: Double
        if let time = step.startAt { start = Self.snap(time, to: old.grid) }
        else if let time = step.leaveAt { start = Self.snap(time, to: old.grid) - handover * oldBeat }
        else { throw Problem("Give leave_at or start_at.") }
        if let time = step.entryAt { entry = Self.snap(time, to: new.grid) }
        else if let time = step.landAt { entry = Self.snap(time, to: new.grid) - handover * newBeat }
        else { throw Problem("Give land_at or entry_at.") }
        guard start.isFinite, entry.isFinite else { throw Problem("Times must be seconds from the start of a track.") }
        let leave = start + handover * oldBeat, land = entry + handover * newBeat

        var warnings = curves?.warnings ?? []
        if start < 0 { warnings.append("The old track has not begun when the transition starts. Leave it later.") }
        if entry < -0.01 { warnings.append("The new track is too short before land_at. The app will land some bars later.") }
        let isLooped = !(curves?.loops.isEmpty ?? true)
        if !isLooped, start + beats * oldBeat > old.map.end + oldBeat { warnings.append("The old track ends before the transition does.") }
        for (name, track, time) in [("old", old, leave), ("new", new, land)] {
            let bars = track.barsIntoBlock(time)
            if bars != 0 { warnings.append("At the handover, the \(name) track is \(bars) bars into a four-bar block.") }
        }
        let stretch = abs(old.grid.bpm / (new.grid.bpm * ratio) - 1)
        let limit = curves?.ridesTempo ?? false && step.style == .custom ? MixStyle.tempoRide.widestStretch : style.widestStretch
        if stretch > limit { warnings.append("The tempos are too far apart for this style.") }
        if let curves {
            if curves.needsStems(old: true), old.vocals == nil { warnings.append("The old track has no prepared stems. The app would use bass_swap.") }
            if curves.needsStems(old: false), new.vocals == nil { warnings.append("The new track has no prepared stems. The app would use bass_swap.") }
        }

        let span = beats <= 16 ? 4.0 : 8
        var clashes: [String] = []
        let slots = stride(from: 0, to: beats, by: span).map { beat -> TransitionCheck.Slot in
            let middle = beat + min(span, beats - beat) / 2
            let moves = curves?.moves(at: middle) ?? style.moves(at: middle, of: beats)
            func part(_ track: TrackAnalysis, _ from: Double, _ perBeat: Double, _ level: Double, _ stem: Double) -> TransitionCheck.Part {
                let at = from + beat * perBeat, center = from + middle * perBeat
                return .init(
                    at: at, section: track.sections.last { $0.start <= center && center < $0.end },
                    vocals: track.vocals.map { $0.share(from: max(at, 0), to: max(at + span * perBeat, 0)) * stem }, level: level)
            }
            // While a loop runs, the old track repeats the part where it began.
            var from = start
            if isLooped, let first = curves?.loops.first(where: { $0[1] > 0 }), middle >= first[0], let length = curves?.loop(at: middle), length > 0 {
                let inside = (beat - first[0]).truncatingRemainder(dividingBy: length)
                from = start + (first[0] + max(inside, 0) - beat) * oldBeat
            }
            let slot = TransitionCheck.Slot(
                beat: beat, old: part(old, from, oldBeat, moves.oldLevel, moves.old.stems[.vocals] ?? 1),
                new: part(new, entry, newBeat, moves.newLevel, moves.new.stems[.vocals] ?? 1))
            if min(slot.old.level, slot.new.level) > 0.3, min(slot.old.vocals ?? 0, slot.new.vocals ?? 0) > 0.3 {
                clashes.append(beat.plain)
            }
            return slot
        }
        if !clashes.isEmpty { warnings.append("Both tracks have vocals around beat \(clashes.joined(separator: ", ")).") }
        return TransitionCheck(
            beats: beats, handover: handover, start: start, leave: leave, entry: entry, land: land, slots: slots, warnings: warnings)
    }

    /// To a bar line.
    static func snap(_ seconds: Double, to grid: BeatGrid, _ rule: FloatingPointRoundingRule = .toNearestOrEven) -> Double {
        let bar = 240 / grid.bpm
        let result = grid.firstBeat + ((seconds - grid.firstBeat) / bar).rounded(rule) * bar
        return result < 0 ? result + bar : result
    }
}
