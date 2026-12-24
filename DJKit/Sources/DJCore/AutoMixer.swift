import DJAudio
import DJLibrary
import Foundation
import Observation

public enum MixStyle: String, Codable, Sendable, CaseIterable {
    /// Plain crossfade.
    case blend
    /// Both tracks together, with the bass handed over at the halfway point.
    case bassSwap = "bass_swap"
    /// The old track thins out to treble while the new one comes in.
    case filter
    /// The old track echoes away. Needs no matching tempo.
    case echo
    /// Instant switch. Needs no matching tempo.
    case cut

    public var matchesBeats: Bool { self != .echo && self != .cut }

    /// Mixer settings at a point of the transition, 0...1.
    func settings(at p: Double) -> (fader: Double, oldLow: Double, newLow: Double, oldFilter: Double) {
        switch self {
        case .blend: (p, 0, 0, 0)
        case .bassSwap: (p < 0.25 ? p * 2 : p > 0.75 ? p * 2 - 1 : 0.5, p < 0.5 ? 0 : -1, p < 0.5 ? -1 : 0, 0)
        case .filter: (max(p * 1.5 - 0.5, min(p * 2, 0.5)), 0, p < 0.5 ? -1 : 0, p * 0.8)
        case .echo: (0.5 + p / 2, p < 0.25 ? 0 : -1, 0, 0)
        case .cut: (1, 0, 0, 0)
        }
    }
}

/// One track of a planned set, and how to get into it.
public struct MixStep: Identifiable, Sendable, Equatable {
    public internal(set) var id = 0
    public let trackID: Track.ID
    public let style: MixStyle
    /// Length of the transition.
    public let beats: Int
    /// Seconds into the playing track. Nil picks a phrase near its end.
    public let startAt: Double?
    /// Seconds into the new track. Nil starts at its first bar.
    public let entryAt: Double?

    public init(trackID: Track.ID, style: MixStyle = .bassSwap, beats: Int = 32, startAt: Double? = nil, entryAt: Double? = nil) {
        (self.trackID, self.style, self.startAt, self.entryAt) = (trackID, style, startAt, entryAt)
        self.beats = style == .cut ? 0 : beats
    }
}

/// Plays a queue of tracks and performs the transitions on time. Agents fill the queue; they are far too
/// slow to move faders on the beat themselves.
@MainActor
@Observable
public final class AutoMixer {
    public enum Control: String, Sendable {
        case idle, mixing
        /// The user touched a control. Agents stay locked out until the user hands the mix back.
        case user
    }

    public struct Problem: LocalizedError {
        public let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private struct Transition {
        let step: MixStep
        let from: DeckID
        let entry: Double
        /// Beats of the old track per second of the new one.
        let beatRate: Double
        var to: DeckID { from.other }
    }

    public private(set) var control = Control.idle
    public private(set) var queue: [MixStep] = []
    /// Tracks started so far, oldest first.
    public private(set) var played: [Track.ID] = []
    /// Where the next transition starts, in seconds of the playing track.
    public private(set) var nextStart: Double?
    /// Counts finished transitions and lost steps, so agents can wait for news.
    public private(set) var changes = 0
    public private(set) var lastProblem: String?
    private var transition: Transition?

    @ObservationIgnored private unowned let dj: DJController
    @ObservationIgnored private var prepared: (step: Int, deck: DeckID)?
    @ObservationIgnored private var nextID = 1

    /// Larger speed changes than this sound wrong in a long blend.
    private static let widestStretch = 0.12
    private static let beatsPerBar = 4.0
    private static let beatsPerPhrase = 16.0

    init(dj: DJController) { self.dj = dj }

    public var isInTransition: Bool { transition != nil }

    // MARK: Agent side

    @discardableResult
    public func add(_ step: MixStep) throws -> MixStep {
        try requireControl()
        guard let track = dj.library.track(step.trackID) else { throw Problem("No track with id \(step.trackID).") }
        guard step.style == .cut || (4...128).contains(step.beats) else { throw Problem("beats must be 4 to 128.") }
        for seconds in [step.startAt, step.entryAt].compactMap(\.self) where !seconds.isFinite || seconds < 0 {
            throw Problem("Times must be seconds from the start of a track.")
        }
        if let entry = step.entryAt, entry >= track.duration { throw Problem("entry_at is past the end of the track.") }
        let before = queue.last.flatMap { dj.library.track($0.trackID) } ?? audibleDeck.flatMap(dj.track(on:))
        if step.style.matchesBeats, let before { try requireMatch(before, track) }
        var step = step
        step.id = nextID
        nextID += 1
        queue.append(step)
        control = .mixing
        return step
    }

    /// Starts the next transition at the coming bar.
    public func mixNow() throws {
        try requireControl()
        guard !queue.isEmpty else { throw Problem("The queue is empty.") }
        guard transition == nil else { throw Problem("A transition is already running.") }
        guard let deck = audibleDeck, let prepared, prepared.step == queue[0].id, dj.deck(prepared.deck).isLoaded,
              !dj.deck(prepared.deck).isLoading else { throw Problem("The next track is still loading. Try again in a moment.") }
        nextStart = nextBar(deck)
    }

    public func clearQueue() throws {
        try requireControl()
        dropQueue()
    }

    /// Stops the music and forgets the queue.
    public func stop() throws {
        try requireControl()
        dropQueue()
        transition = nil
        for deck in DeckID.allCases { dj.perform(.pause(deck)) }
        control = .idle
    }

    private func dropQueue() {
        queue = []
        nextStart = nil
        prepared = nil
    }

    private func requireControl() throws {
        guard control != .user else {
            throw Problem("The user has taken over the mix. Only they can hand it back, with \"Let Agent Mix\" in the app.")
        }
    }

    private func requireMatch(_ a: Track, _ b: Track) throws {
        guard let first = a.beatGrid, let second = b.beatGrid else {
            throw Problem("BPM is unknown for one of the tracks. Use echo or cut.")
        }
        let stretch = first.bpm / (second.bpm * dj.beatRatio(second, first)) - 1
        guard abs(stretch) <= Self.widestStretch else {
            throw Problem("""
            \(Int(first.bpm.rounded())) and \(Int(second.bpm.rounded())) BPM are too far apart to blend \
            (\(Int((abs(stretch) * 100).rounded()))%, limit 12%). Use echo or cut, or pick a closer track.
            """)
        }
    }

    // MARK: User side

    /// Leaves everything as it sounds right now. The queue stays, in case the user hands the mix back.
    public func takeOver() {
        guard control == .mixing else { return }
        control = .user
        transition = nil
        nextStart = nil
        prepared = nil
        changes += 1
    }

    public func handBack() {
        guard control == .user else { return }
        control = queue.isEmpty ? .idle : .mixing
        changes += 1
    }

    // MARK: Performing

    private var audibleDeck: DeckID? { DeckID.allCases.filter { dj.deck($0).isPlaying }.max { dj.gain($0) < dj.gain($1) } }

    func tick() {
        guard control == .mixing else { return }
        if let transition { return advance(transition) }
        let playing = DeckID.allCases.filter { dj.deck($0).isPlaying }
        guard let step = queue.first else {
            if playing.isEmpty { control = .idle }
            return
        }
        guard playing.count < 2 else { return } // the user was mixing: wait until one track ends
        let old = playing.first
        guard let new = prepare(step, beside: old) else { return }
        guard let old else { return startFirst(step, on: new) }

        if dj.deck(old).loop != nil { dj.perform(.toggleLoop(old)) } // would never reach the transition
        // Bring the old track fully in while the other deck is silent.
        let side = side(old)
        if dj.crossfader != side {
            dj.perform(.setCrossfader(dj.crossfader + (side - dj.crossfader).clamped(to: -0.025...0.025)))
        }
        let start = nextStart ?? plannedStart(step, on: old)
        nextStart = start
        if dj.position(old) >= start { begin(step, from: old, start: start) }
    }

    /// Loads the track on the deck that is not playing. Returns the deck once it is ready.
    private func prepare(_ step: MixStep, beside old: DeckID?) -> DeckID? {
        let deck = old?.other ?? prepared?.deck ?? dj.freeDeck ?? .a
        guard let track = dj.library.track(step.trackID) else {
            lose(step, "A queued track was removed from the library.")
            return nil
        }
        if prepared?.step != step.id || prepared?.deck != deck {
            prepared = (step.id, deck)
            nextStart = nil
            dj.perform(.load(deck, track.url))
            return nil
        }
        guard !dj.deck(deck).isLoading else { return nil }
        guard dj.deck(deck).url == track.url, dj.deck(deck).error == nil else {
            lose(step, dj.deck(deck).error ?? "Could not load \(track.title).")
            return nil
        }
        return deck
    }

    private func lose(_ step: MixStep, _ problem: String) {
        queue.removeAll { $0.id == step.id }
        prepared = nil
        nextStart = nil
        lastProblem = problem
        changes += 1
    }

    private func resetMixer(_ deck: DeckID) {
        for band in [EQBand.low, .mid, .high] { dj.perform(.setEQ(deck, band, 0)) }
        for effect in Effect.allCases { dj.perform(.setEffect(deck, effect, false)) }
        dj.perform(.setFilter(deck, 0))
        dj.perform(.setVolume(deck, 1))
        dj.perform(.setKeyLock(deck, true))
    }

    private func took(_ step: MixStep) {
        queue.removeFirst()
        prepared = nil
        nextStart = nil
        played.append(step.trackID)
    }

    private func startFirst(_ step: MixStep, on deck: DeckID) {
        resetMixer(deck)
        dj.perform(.setSync(deck, false))
        dj.perform(.setTempo(deck, 0))
        dj.perform(.setCrossfader(side(deck)))
        dj.perform(.seek(deck, step.entryAt ?? firstBar(deck)))
        dj.perform(.play(deck))
        took(step)
        changes += 1
    }

    private func begin(_ step: MixStep, from old: DeckID, start: Double) {
        let new = old.other
        resetMixer(new)
        dj.perform(.setCrossfader(side(old)))
        var ratio = 1.0
        let isMatched = step.style.matchesBeats && dj.canSync(new)
        if isMatched {
            // The playing deck must lead, also when the previous transition has not quite settled.
            if dj.syncLeader != old { dj.perform(.setSync(new, false)) }
            dj.perform(.setSync(new, true))
            ratio = dj.beatRatio(dj.beatGrid(new)!, dj.beatGrid(old)!)
        } else {
            dj.perform(.setSync(new, false))
            dj.perform(.setTempo(new, 0))
        }
        let entry = step.entryAt.map { isMatched ? snap($0, on: new, to: Self.beatsPerBar) : $0 } ?? firstBar(new)
        let beatRate = (dj.trackBPM(new) ?? 120) / 60 * ratio
        // Account for noticing the start a little late.
        let late = (dj.position(old) - start).clamped(to: 0...1) * (dj.trackBPM(old) ?? 120) / 60
        dj.perform(.seek(new, entry + (isMatched ? late / beatRate : 0)))
        if step.style == .echo { dj.perform(.setEffect(old, .echo, true)) }
        let transition = Transition(step: step, from: old, entry: entry, beatRate: beatRate)
        apply(transition, at: 0)
        dj.perform(.play(new))
        took(step)
        self.transition = transition
        advance(transition)
    }

    private func advance(_ transition: Transition) {
        let beats = (dj.position(transition.to) - transition.entry) * transition.beatRate
        let isOver = !dj.deck(transition.to).isPlaying || beats >= Double(transition.step.beats)
        apply(transition, at: isOver ? 1 : max(beats / Double(transition.step.beats), 0))
        guard isOver else { return }
        dj.perform(.pause(transition.from))
        resetMixer(transition.from)
        self.transition = nil
        changes += 1
    }

    private func apply(_ transition: Transition, at progress: Double) {
        let (fader, oldLow, newLow, oldFilter) = transition.step.style.settings(at: progress)
        dj.perform(.setCrossfader(side(transition.from) * (1 - 2 * fader)))
        dj.perform(.setEQ(transition.from, .low, oldLow))
        dj.perform(.setEQ(transition.to, .low, newLow))
        dj.perform(.setFilter(transition.from, oldFilter))
    }

    private func side(_ deck: DeckID) -> Double { deck == .a ? -1 : 1 }

    // MARK: Timing

    private func snap(_ seconds: Double, on deck: DeckID, to beats: Double, _ rule: FloatingPointRoundingRule = .toNearestOrEven) -> Double {
        guard let grid = dj.beatGrid(deck) else { return seconds }
        let length = beats * 60 / grid.bpm
        let result = grid.firstBeat + ((seconds - grid.firstBeat) / length).rounded(rule) * length
        return result < 0 ? result + length : result
    }

    private func nextBar(_ deck: DeckID) -> Double { snap(dj.position(deck), on: deck, to: Self.beatsPerBar, .up) }

    /// The first bar with sound.
    private func firstBar(_ deck: DeckID) -> Double {
        let sound = Self.audibleRange(dj.deck(deck).waveform).lowerBound
        // The first kick itself may be detected a moment after its beat line.
        return min(snap(max(sound - 0.05, 0), on: deck, to: Self.beatsPerBar, .up), sound + 8)
    }

    /// Ends the transition with the music, on a phrase boundary.
    private func plannedStart(_ step: MixStep, on deck: DeckID) -> Double {
        let earliest = nextBar(deck)
        if let start = step.startAt { return max(snap(start, on: deck, to: Self.beatsPerBar), earliest) }
        let end = Self.audibleRange(dj.deck(deck).waveform).upperBound
        let length = Double(step.beats) * 60 / (dj.trackBPM(deck) ?? 120)
        return max(snap(end - length, on: deck, to: Self.beatsPerPhrase, .down), earliest)
    }

    /// Seconds between leading and trailing silence.
    static func audibleRange(_ waveform: WaveformDetail) -> ClosedRange<Double> {
        let first = waveform.peaks.firstIndex { $0 > 0.02 } ?? 0
        let last = waveform.peaks.lastIndex { $0 > 0.02 } ?? max(waveform.peaks.count - 1, 0)
        return Double(first) / WaveformDetail.pointsPerSecond...Double(last) / WaveformDetail.pointsPerSecond
    }
}
