import DJAudio
import DJLibrary
import Foundation
import Observation

public struct DeckState: Sendable, Equatable {
    public var url: URL?
    public var title: String?
    public var artist: String?
    public var duration = 0.0
    public var overview: [Float] = []
    public var waveform = WaveformDetail()
    public var isLoading = false
    public var isPlaying = false
    public var tempo = 0.0
    /// Reach of the tempo fader in each direction. Sync widens it when it needs to.
    public var tempoRange = DJController.tempoRanges[0]
    public var isKeyLocked = true
    public var volume = 1.0
    public var eq: [EQBand: Double] = [.low: 0, .mid: 0, .high: 0]
    public var error: String?

    public var isLoaded: Bool { duration > 0 }
}

/// Owns the app state and turns commands into engine calls.
@MainActor
@Observable
public final class DJController {
    public nonisolated static let tempoRanges = [0.08, 0.16, 0.5]

    public private(set) var decks: [DeckID: DeckState] = [.a: DeckState(), .b: DeckState()]
    public private(set) var crossfader = 0.0
    public private(set) var outputError: String?

    private struct SyncState: Equatable {
        var leader: DeckID
        /// Lowest share of the mix the other deck has had: where the transition started.
        var baseline: Double
        /// 0: both play at the leader's tempo. 1: both play at the other track's own tempo.
        var progress = 0.0
    }

    private static let tick = 0.05
    /// Shortest time for a full tempo change, in seconds.
    private static let fastestBlend = 2.0

    private var sync: SyncState?
    /// The tempo each deck returns to when it leads. 0 is the track's original speed.
    @ObservationIgnored private var homeTempo: [DeckID: Double] = [:]

    public let library: Library

    @ObservationIgnored private let engine: MixEngine
    /// Sync corrections pause until then, while an earlier move settles.
    @ObservationIgnored private var syncResumes = ContinuousClock.now
    /// How far deck B runs ahead of the beat by the user's choice, in seconds.
    @ObservationIgnored private var syncOffset = 0.0
    @ObservationIgnored private var adoptsOffset = false
    @ObservationIgnored private var scratching: Set<DeckID> = []
    @ObservationIgnored private var taps: [DeckID: [ContinuousClock.Instant]] = [:]
    @ObservationIgnored private var loads: [DeckID: Task<Void, Never>] = [:]
    @ObservationIgnored private var ticker: Task<Void, Never>?

    public init(engine: MixEngine, library: Library) {
        self.engine = engine
        self.library = library
        for deck in DeckID.allCases { engine.setKeyLock(true, on: deck) }
        engine.onOutputError = { [weak self] in self?.outputError = $0 }
    }

    /// Starts audio output and state polling.
    public func start() {
        guard ticker == nil else { return }
        engine.start()
        library.analyzeMissing()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(Self.tick))
            }
        }
    }

    public func deck(_ id: DeckID) -> DeckState { decks[id]! }

    /// BPM of the loaded track at original speed.
    public func trackBPM(_ id: DeckID) -> Double? { deck(id).url.flatMap(library.track(at:))?.bpm }

    /// BPM as heard, including the tempo fader.
    public func currentBPM(_ id: DeckID) -> Double? { trackBPM(id).map { $0 * (1 + deck(id).tempo) } }

    /// Best deck for a new track without interrupting playback: empty first, then stopped.
    public var freeDeck: DeckID? {
        let idle = DeckID.allCases.filter { !deck($0).isPlaying && !deck($0).isLoading }
        return idle.first { !deck($0).isLoaded } ?? idle.first
    }

    public func beatGrid(_ id: DeckID) -> BeatGrid? { deck(id).url.flatMap(library.track(at:))?.beatGrid }

    /// Position in seconds, as of the last audio buffer. Not observable.
    public func position(_ id: DeckID) -> Double { engine.position(id) }

    /// Position estimated for this instant. Read it once per display frame.
    public func displayPosition(_ id: DeckID) -> Double {
        min(engine.displayPosition(id), deck(id).duration)
    }

    public func send(_ command: DJCommand) {
        switch command {
        case let .load(deck, url):
            load(url, on: deck)
        case let .play(deck):
            setPlaying(true, deck)
        case let .pause(deck):
            setPlaying(false, deck)
        case let .togglePlay(deck):
            setPlaying(!engine.isPlaying(deck), deck)
        case let .seek(deck, seconds):
            guard decks[deck]!.isLoaded, seconds.isFinite else { return }
            engine.seek(deck, to: seconds.clamped(to: 0...decks[deck]!.duration))
        case let .nudge(deck, seconds):
            guard decks[deck]!.isLoaded, seconds.isFinite else { return }
            engine.nudge(deck, by: seconds)
            // Keep what the user dialled in by ear instead of correcting it away.
            adoptsOffset = true
            syncResumes = .now + .milliseconds(500)
        case let .scratchBegin(deck):
            guard decks[deck]!.isLoaded else { return }
            scratching.insert(deck)
            engine.setScratching(true, on: deck)
        case let .scratchMove(deck, seconds):
            guard seconds.isFinite else { return }
            engine.scratch(deck, by: seconds)
        case let .scratchEnd(deck):
            scratching.remove(deck)
            engine.setScratching(false, on: deck)
            syncResumes = .now + .milliseconds(200)
        case let .setTempo(deck, value):
            guard value.isFinite else { return }
            let range = decks[deck]!.tempoRange
            setSharedTempo(value.clamped(to: -range...range), from: deck)
        case let .setSync(deck, on):
            setSync(on, deck)
        case let .setKeyLock(deck, on):
            decks[deck]!.isKeyLocked = on
            engine.setKeyLock(on, on: deck)
        case let .setVolume(deck, value):
            guard value.isFinite else { return }
            let volume = value.clamped(to: 0...1)
            decks[deck]!.volume = volume
            engine.setVolume(Float(volume), on: deck)
        case let .setEQ(deck, band, value):
            guard value.isFinite else { return }
            let gain = value.clamped(to: -1...1)
            decks[deck]!.eq[band] = gain
            engine.setEQ(band, Float(gain), on: deck)
        case let .setCrossfader(value):
            guard value.isFinite else { return }
            crossfader = value.clamped(to: -1...1)
            engine.setCrossfader(Float(crossfader))
        case let .tapBPM(deck):
            tap(deck, at: .now)
        case let .setFirstBeat(deck):
            guard let track = decks[deck]!.url.flatMap(library.track(at:)) else { return }
            library.setFirstBeat(engine.position(deck), for: track.id)
        case let .importFiles(urls):
            Task { await library.importFiles(urls) }
        case let .removeTracks(ids):
            library.remove(Set(ids))
        case let .setBPM(id, bpm):
            library.setBPM(bpm, for: id)
        case let .redetectBPM(ids):
            library.redetectBPM(Set(ids))
        }
    }

    /// Waits for a load in progress, if any.
    public func waitForLoad(_ deck: DeckID) async { await loads[deck]?.value }

    /// Picks up changes made by the audio thread, such as reaching the end of a track.
    func refresh() {
        engine.collectGarbage()
        for deck in DeckID.allCases {
            let playing = engine.isPlaying(deck)
            if decks[deck]!.isPlaying != playing { decks[deck]!.isPlaying = playing }
        }
        advanceBlend()
        followTempo()
        keepBeatsAligned()
    }

    // MARK: Sync

    /// Sync needs the beats of both tracks.
    public func canSync(_ deck: DeckID) -> Bool { beatGrid(deck) != nil && beatGrid(deck.other) != nil }

    /// The deck setting the tempo, while sync is on.
    public var syncLeader: DeckID? { sync?.leader }

    /// The deck the audience hears leads, whichever Sync button was pressed.
    private func setSync(_ on: Bool, _ deck: DeckID) {
        guard on else { return sync = nil }
        guard sync == nil, canSync(deck) else { return }
        func level(_ id: DeckID) -> Double { engine.isPlaying(id) ? gain(id) : gain(id) * 0.001 }
        let own = level(deck), other = level(deck.other)
        let leader = own > other * 1.2 ? deck : deck.other
        sync = SyncState(leader: leader, baseline: share(of: leader.other))
        homeTempo = [leader: decks[leader]!.tempo, leader.other: 0]
        syncOffset = 0
        adoptsOffset = false
        followTempo()
        if engine.isPlaying(leader), engine.isPlaying(leader.other) { align(leader.other) }
    }

    /// Loudness of a deck in the mix from its volume and the crossfader, as in `MixEngine`.
    private func gain(_ deck: DeckID) -> Double {
        let angle = (crossfader + 1) * .pi / 4
        let volume = decks[deck]!.volume
        return volume * volume * max(deck == .a ? cos(angle) : sin(angle), 0)
    }

    /// 0 when only the other deck is heard, 1 when only this one is.
    private func share(of deck: DeckID) -> Double {
        let own = gain(deck), total = own + gain(deck.other)
        return total > 0.0001 ? own / total : 0
    }

    /// Moves the shared tempo from the leader's to the other track's own tempo as the mix moves over.
    /// Once the transition is complete the other deck leads.
    private func advanceBlend() {
        guard var state = sync else { return }
        let next = state.leader.other
        let leaderPlays = engine.isPlaying(state.leader), nextPlays = engine.isPlaying(next)
        guard leaderPlays || nextPlays else { return }

        let share = share(of: next)
        let isOver = nextPlays && (!leaderPlays || share > 0.99)
        var target = 0.0
        if isOver {
            target = 1
        } else if nextPlays {
            // Measured from where the faders stood, so nothing changes until they move.
            state.baseline = min(state.baseline, share)
            target = (share - state.baseline) / (1 - state.baseline)
        } else {
            state.baseline = share
        }
        // Limited speed: a fast cut still glides, and quick fader tricks do not wobble the tempo.
        let step = Self.tick / Self.fastestBlend
        state.progress += (target - state.progress).clamped(to: -step...step)
        if isOver, state.progress > 0.9999 {
            state = SyncState(leader: next, baseline: self.share(of: next.other))
        }
        if state != sync { sync = state }
    }

    /// Leader beats per beat of the other deck: 2 when a 140 track leads a 70 one.
    private func beatRatio(_ deck: BeatGrid, _ leader: BeatGrid) -> Double {
        [0.5, 1, 2].min { abs(log2(leader.bpm / $0 / deck.bpm)) < abs(log2(leader.bpm / $1 / deck.bpm)) }!
    }

    private func applyTempo(_ tempo: Double, _ deck: DeckID) {
        if abs(tempo) > decks[deck]!.tempoRange { fitTempoRange(deck, to: tempo) }
        guard decks[deck]!.tempo != tempo else { return }
        decks[deck]!.tempo = tempo
        engine.setRate(1 + tempo, on: deck)
    }

    /// BPM scale of each deck and its own tempo, both counted in leader beats.
    private func syncTempos(_ state: SyncState) -> (leaderBPM: Double, nextBPM: Double, from: Double, to: Double)? {
        let next = state.leader.other
        guard let lead = beatGrid(state.leader), let other = beatGrid(next) else { return nil }
        let nextBPM = other.bpm * beatRatio(other, lead)
        return (lead.bpm, nextBPM, lead.bpm * (1 + homeTempo[state.leader, default: 0]),
                nextBPM * (1 + homeTempo[next, default: 0]))
    }

    /// Sets both decks to the shared tempo.
    private func followTempo() {
        guard let state = sync, let tempos = syncTempos(state) else { return }
        let shared = tempos.from + (tempos.to - tempos.from) * state.progress
        let limit = Self.tempoRanges.last!
        applyTempo((shared / tempos.leaderBPM - 1).clamped(to: -limit...limit), state.leader)
        applyTempo((shared / tempos.nextBPM - 1).clamped(to: -limit...limit), state.leader.other)
    }

    /// The user moved a tempo fader during sync: both decks take the new tempo.
    private func setSharedTempo(_ tempo: Double, from deck: DeckID) {
        guard let state = sync, let tempos = syncTempos(state) else { return applyTempo(tempo, deck) }
        let isLeader = deck == state.leader, p = state.progress
        let shared = (isLeader ? tempos.leaderBPM : tempos.nextBPM) * (1 + tempo)
        // Adjust the track that dominates the blend, so the other keeps its own tempo as the goal.
        if p < 0.5 {
            homeTempo[state.leader] = (shared - tempos.to * p) / (1 - p) / tempos.leaderBPM - 1
        } else {
            homeTempo[state.leader.other] = (shared - tempos.from * (1 - p)) / p / tempos.nextBPM - 1
        }
        followTempo()
    }

    private func fitTempoRange(_ deck: DeckID, to tempo: Double) {
        decks[deck]!.tempoRange = Self.tempoRanges.first { abs(tempo) <= $0 } ?? Self.tempoRanges.last!
    }

    /// Called when a new track lands on `deck`.
    private func syncDidLoad(_ deck: DeckID) {
        homeTempo[deck] = 0
        // The deck that keeps playing must not follow the new track: it takes the lead at its current tempo.
        if sync?.leader == deck, engine.isPlaying(deck.other) {
            homeTempo[deck.other] = decks[deck.other]!.tempo
            sync = SyncState(leader: deck.other, baseline: share(of: deck))
        }
        followTempo()
    }

    /// How far `deck` must move, in seconds of its own track, for its beats to meet the other deck's.
    func beatError(_ deck: DeckID, position: Double, otherPosition: Double) -> Double? {
        guard let own = beatGrid(deck), let other = beatGrid(deck.other) else { return nil }
        let ownBeat = (position - own.firstBeat) * own.bpm / 60
        let otherBeat = (otherPosition - other.firstBeat) * other.bpm / 60 / beatRatio(own, other)
        let difference = otherBeat - ownBeat
        return (difference - difference.rounded()) * 60 / own.bpm
    }

    /// Moves `deck` onto the beat of the other one, keeping the user's offset.
    private func align(_ deck: DeckID) {
        let position = engine.position(deck)
        guard let grid = beatGrid(deck),
              var error = beatError(deck, position: position, otherPosition: engine.position(deck.other))
        else { return }
        error += deck == .b ? syncOffset : -syncOffset
        // At the very start there is nothing earlier to jump to: take the next beat.
        if position + error < 0 { error += 60 / grid.bpm }
        engine.jump(deck, by: error)
        syncResumes = .now + .milliseconds(150)
    }

    /// Restores beat alignment after seeks, scratches, tempo changes or beat grid edits.
    private func keepBeatsAligned() {
        guard let leader = sync?.leader, scratching.isEmpty, ContinuousClock.now >= syncResumes,
              engine.isPlaying(.a), engine.isPlaying(.b) else { return }
        // Correct the deck that is heard less.
        let deck = share(of: leader) > 0.5 - 0.01 ? leader.other : leader
        guard let error = beatError(
            deck, position: engine.displayPosition(deck), otherPosition: engine.displayPosition(deck.other))
        else { return }
        if adoptsOffset {
            adoptsOffset = false
            syncOffset = deck == .b ? -error : error
            return
        }
        let period = 60 / beatGrid(deck)!.bpm
        let correction = remainder(error + (deck == .b ? syncOffset : -syncOffset), period)
        if abs(correction) > 0.03 {
            engine.jump(deck, by: correction)
            syncResumes = .now + .milliseconds(150)
        } else if abs(correction) > 0.003 {
            engine.nudge(deck, by: correction)
            syncResumes = .now + .milliseconds(500)
        }
    }

    func tap(_ deck: DeckID, at time: ContinuousClock.Instant) {
        guard let track = decks[deck]!.url.flatMap(library.track(at:)) else { return }
        var times = taps[deck] ?? []
        if let last = times.last, time - last > .seconds(2) { times = [] }
        times = (times + [time]).suffix(16)
        taps[deck] = times
        guard times.count >= 4 else { return }
        let heard = 60 * Double(times.count - 1) / ((times.last! - times.first!) / .seconds(1))
        library.setBPM((heard / (1 + decks[deck]!.tempo) * 10).rounded() / 10, for: track.id)
    }

    private func setPlaying(_ playing: Bool, _ deck: DeckID) {
        let state = decks[deck]!
        guard state.isLoaded else { return }
        if playing, engine.position(deck) >= state.duration - 0.001 { engine.seek(deck, to: 0) }
        // A deck joining a synced pair starts on the beat.
        if playing, !engine.isPlaying(deck), engine.isPlaying(deck.other), sync != nil { align(deck) }
        engine.setPlaying(playing, on: deck)
        decks[deck]!.isPlaying = playing
    }

    private func load(_ url: URL, on deck: DeckID) {
        loads[deck]?.cancel()
        decks[deck]!.isLoading = true
        decks[deck]!.error = nil
        loads[deck] = Task {
            do {
                async let tags = TrackTags.read(url)
                let track = try await Self.decode(url)
                let details = await tags
                try Task.checkCancellation()
                // Let the old track fade out before it is swapped.
                if engine.isPlaying(deck) {
                    setPlaying(false, deck)
                    try await Task.sleep(for: .milliseconds(40))
                }
                engine.setTrack(track, on: deck)
                taps[deck] = nil
                scratching.remove(deck)
                fitTempoRange(deck, to: decks[deck]!.tempo)
                decks[deck]!.url = url
                decks[deck]!.title = details.title ?? url.deletingPathExtension().lastPathComponent
                decks[deck]!.artist = details.artist
                decks[deck]!.duration = track.duration
                decks[deck]!.overview = track.overview
                decks[deck]!.waveform = track.detail
                decks[deck]!.isPlaying = false
                decks[deck]!.isLoading = false
                syncDidLoad(deck)
                // Files loaded straight onto a deck join the library, which gives them a BPM.
                if library.track(at: url) == nil { send(.importFiles([url])) }
            } catch {
                // A cancelled load was replaced by a newer one, which owns the state now.
                guard !Task.isCancelled else { return }
                decks[deck]!.isLoading = false
                decks[deck]!.error = "Can't load \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    private nonisolated static func decode(_ url: URL) async throws -> LoadedTrack {
        let work = Task.detached(priority: .userInitiated) { try LoadedTrack(url: url) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
