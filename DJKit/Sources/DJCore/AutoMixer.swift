import DJAudio
import DJLibrary
import Foundation
import Observation

/// One track of a planned set, and how to get into it.
public struct MixStep: Identifiable, Sendable, Equatable, Codable {
    public internal(set) var id = 0
    public let trackID: Track.ID
    public let style: MixStyle
    /// Length of the transition. Nil takes the usual length of the style.
    public let beats: Int?
    /// Seconds into the playing track. Nil picks a phrase after it has played long enough.
    public let startAt: Double?
    /// Seconds into the new track. Nil lines its drop up with the handover.
    public let entryAt: Double?
    /// Seconds into the playing track where the new one takes over. Another way to give `startAt`.
    public let leaveAt: Double?
    /// Seconds into the new track that fall on the moment it takes over. Another way to give `entryAt`.
    public let landAt: Double?
    /// About how long this track plays before the next one takes over. Nil uses the app preference.
    public let playSeconds: Double?
    /// The curves of a `custom` transition. They also set its length.
    public let plan: TransitionPlan?
    /// Effects while this track plays alone. Nil lets the app choose, empty means none.
    public let effects: [PlannedAccent]?

    public init(
        trackID: Track.ID, style: MixStyle = .auto, beats: Int? = nil, startAt: Double? = nil, entryAt: Double? = nil,
        leaveAt: Double? = nil, landAt: Double? = nil, playSeconds: Double? = nil,
        plan: TransitionPlan? = nil, effects: [PlannedAccent]? = nil
    ) {
        (self.trackID, self.style, self.beats) = (trackID, style, beats)
        (self.startAt, self.entryAt, self.playSeconds) = (startAt, entryAt, playSeconds)
        (self.leaveAt, self.landAt, self.plan, self.effects) = (leaveAt, landAt, plan, effects)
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

    /// The next transition, worked out once its track is loaded.
    private struct Plan: Equatable {
        let style: MixStyle
        let beats: Double
        /// Beat on which the new track takes over.
        let handover: Double
        let curves: TransitionPlan?
        /// Planned without the stems it asked for, as they are not loaded. Plan again once they are.
        var awaitsStems: Bool
        /// In the playing track.
        var start: Double
        /// In the new track: where it starts, and where it takes over.
        let entry: Double, landing: Double, phraseStart: Double
    }

    private struct Transition {
        let step: MixStep
        let plan: Plan
        let from: DeckID
        /// Beats of the old track per second of the new one.
        let beatRate: Double
        /// Tempo of the old deck when the transition started.
        let oldTempo: Double
        /// The user's loop length on the old deck.
        let loopBeats: Double
        /// The user's effect strengths.
        let effectAmounts: [DeckID: Double]
        /// Echo starts the new track at the end. Until then the old one keeps the time.
        var isNewRunning: Bool
        var to: DeckID { from.other }
    }

    /// For showing the running transition.
    public struct Progress: Equatable, Sendable {
        public let style: MixStyle
        public let from: DeckID
        public let beat: Double, beats: Double
        /// Beat on which the new track takes over.
        public let handover: Double
    }

    /// A transition in numbers. Times are seconds into the track they belong to.
    public struct Outline: Equatable, Sendable {
        public let from: Track.ID?, to: Track.ID
        public let style: MixStyle
        public let beats: Double
        /// In the old track: where it starts, and where the new one takes over.
        public let start: Double, leave: Double
        /// In the new track: what falls on that moment.
        public let land: Double
        /// How much faster the music gets, as a share. Half and double tempo count as equal.
        public let tempoChange: Double?
        /// Nil if a key is unknown.
        public let keysMatch: Bool?
        /// The transition needs stems that are not loaded, so another style takes its place.
        public let lacksStems: Bool
    }

    /// Seconds a track plays unless the agent asks for something else.
    public static let usualPlayTime = 90.0

    public private(set) var control = Control.idle
    public private(set) var queue: [MixStep] = []
    /// Tracks started so far, oldest first.
    public private(set) var played: [Track.ID] = []
    /// The running transition.
    public private(set) var progress: Progress?
    private var plan: Plan?
    /// Where the next transition starts, in seconds of the playing track.
    public var nextStart: Double? { plan?.start }
    /// How the next transition will be done, once planned.
    public var nextStyle: MixStyle? { plan?.style ?? queue.first?.style }
    var nextBeats: Double? { plan?.beats }
    /// The next transition, once its track is loaded.
    public var next: Outline? {
        guard let plan, let step = queue.first, let old = audibleDeck else { return nil }
        return outline(step, plan, from: old)
    }
    /// The latest transition that started in this set.
    public private(set) var latest: Outline?
    /// Counts finished transitions and lost steps, so agents can wait for news.
    public private(set) var changes = 0
    public private(set) var lastProblem: String?
    @ObservationIgnored private var vocalMoves: [DeckID: Double] = [:]
    @ObservationIgnored private var stemMoves: [DeckID: [Stem: Double]] = [:]
    private var transition: Transition? {
        didSet { if transition == nil { progress = nil } }
    }

    @ObservationIgnored private unowned let dj: DJController
    @ObservationIgnored private var prepared: (step: Int, deck: DeckID)?
    @ObservationIgnored private var nextID = 1
    /// Since which position the current track has had the floor, and for how long it should.
    @ObservationIgnored private var floor: (deck: DeckID, since: Double, seconds: Double, phraseStart: Double)?
    @ObservationIgnored private var lastStyle: MixStyle?
    /// One accent on its way, in seconds of the track.
    private struct Cue: Equatable {
        let kind: Accent
        let end: Double, beats: Double, amount: Double
        /// Place in `effects`. Nil if the app chose it.
        var planned: Int?
    }

    /// What became of an effect that an agent planned for the current track.
    public struct EffectReport: Sendable, Equatable {
        public enum Status: String, Sendable { case planned, playing, done, skipped }
        public let accent: PlannedAccent
        public internal(set) var status: Status
    }

    /// The agent's effects for the current track.
    public private(set) var effects: [EffectReport] = []
    /// Whether the app adds effects of its own to the current track.
    public private(set) var choosesEffects = true

    @ObservationIgnored private var accent: (deck: DeckID, cue: Cue, savedAmount: Double, depth: Double)?
    /// The accents to come. Starts in random order, or short sets would always get the same ones.
    @ObservationIgnored var accents = Accent.round(after: nil)

    /// Up to this speed change `auto` keeps both tracks together. Beyond it, one of them would sound off for too long.
    private static let comfortableStretch = 0.08
    private static let beatsPerBar = 4.0
    /// Act this many seconds early, since ticks are 50 ms apart and a late start would clip the kick.
    private static let lead = 0.05

    public struct SavedMix: Identifiable, Codable, Sendable {
        public let id: UUID
        public let date: Date
        public fileprivate(set) var steps: [MixStep]
    }

    public private(set) var history: [SavedMix] = []
    private var currentMix: UUID?

    init(dj: DJController) {
        self.dj = dj
        do {
            if let json = try dj.library.mixHistory() {
                history = try JSONDecoder().decode([SavedMix].self, from: Data(json.utf8))
            }
        } catch { lastProblem = error.localizedDescription }
    }

    private func remember(_ step: MixStep, entry: Double, plan: Plan? = nil) {
        if currentMix == nil || history.first?.id != currentMix {
            let mix = SavedMix(id: UUID(), date: Date(), steps: [])
            currentMix = mix.id
            history.insert(mix, at: 0)
            history = Array(history.prefix(30))
        }
        let style = plan?.style ?? .auto
        history[0].steps.append(MixStep(trackID: step.trackID, style: style,
            beats: plan.map { Int($0.beats) }, startAt: plan?.start, entryAt: entry,
            playSeconds: step.playSeconds ?? dj.defaultPlaySeconds, plan: style == .custom ? step.plan : nil, effects: step.effects))
        do {
            let data = try JSONEncoder().encode(history)
            dj.library.saveMixHistory(String(decoding: data, as: UTF8.self))
        } catch { lastProblem = error.localizedDescription }
    }

    public func replay(_ mix: SavedMix) throws {
        try requireControl()
        guard queue.isEmpty, transition == nil, audibleDeck == nil else {
            throw Problem("Finish the current set before replaying another.")
        }
        let previous = control
        do {
            for step in mix.steps {
                guard let track = dj.library.track(step.trackID), FileManager.default.isReadableFile(atPath: track.url.path)
                else { throw Problem("A track in this set is unavailable.") }
                try add(step)
            }
        } catch {
            dropQueue()
            control = previous
            throw error
        }
    }

    public var isInTransition: Bool { transition != nil }

    // MARK: Agent side

    @discardableResult
    public func add(_ step: MixStep) throws -> MixStep {
        try requireControl()
        try validate(step, after: queue.last?.trackID ?? audibleTrack)
        var step = step
        step.id = nextID
        nextID += 1
        queue.append(step)
        control = .mixing
        return step
    }

    private func validate(_ step: MixStep, after previous: Track.ID?) throws {
        guard let track = dj.library.track(step.trackID) else { throw Problem("No track with id \(step.trackID).") }
        guard (step.style == .custom) == (step.plan != nil) else { throw Problem("Give moves together with style custom.") }
        try step.plan?.validate()
        if step.style != .cut, let beats = step.beats, !(4...128).contains(beats) { throw Problem("beats must be 4 to 128.") }
        if let seconds = step.playSeconds, !(15...3600).contains(seconds) { throw Problem("play_seconds must be 15 to 3600.") }
        for seconds in [step.startAt, step.entryAt, step.leaveAt, step.landAt].compactMap(\.self) where !seconds.isFinite || seconds < 0 {
            throw Problem("Times must be seconds from the start of a track.")
        }
        if step.startAt != nil, step.leaveAt != nil { throw Problem("Give start_at or leave_at, not both.") }
        if step.entryAt != nil, step.landAt != nil { throw Problem("Give entry_at or land_at, not both.") }
        if let entry = step.entryAt ?? step.landAt, entry >= track.duration {
            throw Problem("\(step.landAt == nil ? "entry_at" : "land_at") is past the end of the track.")
        }
        if let effects = step.effects {
            try PlannedAccent.validate(effects, in: (track.duration, 60 / (track.bpm ?? 120)))
            if !effects.isEmpty { try requireEffects(track.beatGrid) }
        }
        try requireMatch(step, after: previous)
    }

    private func requireMatch(_ step: MixStep, after previous: Track.ID?) throws {
        guard step.style.matchesBeats, let before = previous.flatMap(dj.library.track), let track = dj.library.track(step.trackID) else { return }
        try requireMatch(before, track, for: step.style, rides: step.plan?.ridesTempo ?? false)
    }

    /// Puts another plan in the place of a queued one. Nil removes it.
    public func change(_ id: Int, to step: MixStep?) throws {
        try requireControl()
        guard let index = queue.firstIndex(where: { $0.id == id }) else {
            throw Problem("Nothing is queued with queue_id \(id). It may have started. See queue in get_state.")
        }
        let sameTrack = step?.trackID == queue[index].trackID
        if index == 0, transition == nil, let start = plan?.start, let deck = audibleDeck {
            // Another track has to load first, or the music would stop.
            let left = (start - dj.position(deck)) / (1 + dj.deck(deck).tempo)
            guard left > (sameTrack ? 3 : 15) else { throw Problem("Too late: this transition starts in \(max(Int(left), 0)) seconds.") }
        }
        let previous = index > 0 ? queue[index - 1].trackID : audibleTrack
        if let step { try validate(step, after: previous) }
        if index + 1 < queue.count {
            do { try requireMatch(queue[index + 1], after: step?.trackID ?? previous) } catch {
                throw Problem("The track after it would no longer fit, so change that one first. \(error.localizedDescription)")
            }
        }
        if var step {
            step.id = id
            queue[index] = step
        } else {
            queue.remove(at: index)
        }
        guard index == 0 else { return }
        plan = nil
        if !sameTrack { prepared = nil }
    }

    /// The track that the next one follows.
    private var audibleTrack: Track.ID? { (transition?.to ?? audibleDeck).flatMap(dj.track(on:))?.id }

    /// Starts the next transition at the coming bar.
    public func mixNow() throws {
        try requireControl()
        guard !queue.isEmpty else { throw Problem("The queue is empty.") }
        guard transition == nil else { throw Problem("A transition is already running.") }
        guard let deck = audibleDeck, plan != nil else {
            throw Problem("The next track is still loading. Try again in a moment.")
        }
        plan!.start = nextBar(deck)
        plan!.awaitsStems = false
    }

    /// Adds an effect to the track that is playing. Without `into`, it leads into the next bar line it can reach.
    public func playEffect(_ kind: Accent, into: Double? = nil, beats: Double? = nil, amount: Double? = nil) throws {
        try requireControl()
        guard transition == nil else { throw Problem("A transition is running. Try again when it is over.") }
        guard control == .mixing, let deck = audibleDeck, floor?.deck == deck else { throw Problem("No track of the agent is playing.") }
        try requireEffects(dj.beatGrid(deck))
        let period = 60 / (dj.trackBPM(deck) ?? 120), now = dj.position(deck)
        let length = (beats ?? kind.usualBeats) * period
        // Two ticks to spare, or the start would already be over.
        let earliest = now + length + 2 * Self.lead
        let new = PlannedAccent(
            effect: kind, into: snap(into ?? earliest, on: deck, into == nil ? .up : .toNearestOrEven), beats: beats, amount: amount)
        try new.validate()
        guard new.into >= earliest else { throw Problem("That moment is too close. The track is at \(now.plain) seconds.") }
        guard new.into <= (plan?.start ?? .infinity) + 0.01 else { throw Problem("The next transition starts before that.") }
        let open = effects.filter { $0.status == .planned || $0.status == .playing }.map(\.accent)
        try PlannedAccent.validate(open + [new], in: (dj.deck(deck).duration, period))
        effects.append(EffectReport(accent: new, status: .planned))
    }

    private func requireEffects(_ grid: BeatGrid?) throws {
        guard dj.autoEffects else { throw Problem("The user turned off effects between transitions in Settings.") }
        guard grid != nil else { throw Problem("Effects need a track with a known BPM.") }
    }

    public func clearQueue() throws {
        try requireControl()
        dropQueue()
    }

    /// Stops the music and forgets the queue.
    public func stop() throws {
        try requireControl()
        endAccent()
        restoreVocals()
        restoreStems()
        if let transition { restoreEffectAmounts(transition) }
        dropQueue()
        transition = nil
        effects = []
        for deck in DeckID.allCases { dj.perform(.pause(deck)) }
        currentMix = nil
        control = .idle
    }

    private func dropQueue() {
        queue = []
        plan = nil
        prepared = nil
    }

    private func requireControl() throws {
        guard control != .user else {
            throw Problem("The user has taken over the mix. Only they can hand it back, with \"Let Agent Mix\" in the app.")
        }
    }

    private func requireMatch(_ a: Track, _ b: Track, for style: MixStyle, rides: Bool) throws {
        let limit = rides ? MixStyle.tempoRide.widestStretch : style.widestStretch
        guard let stretch = stretch(a, b) else { throw Problem("BPM is unknown for one of the tracks. Use auto, echo or cut.") }
        guard stretch <= limit else {
            let ride = stretch <= MixStyle.tempoRide.widestStretch ? "tempo_ride, " : ""
            throw Problem("""
            \(Int(a.bpm!.rounded())) and \(Int(b.bpm!.rounded())) BPM are too far apart for \(style.rawValue) \
            (\(Int((stretch * 100).rounded()))%, limit \(Int(limit * 100))%). Use auto, \(ride)echo or cut, or pick a closer track.
            """)
        }
    }

    /// Speed change that brings `b` to the tempo of `a`.
    private func stretch(_ a: Track?, _ b: Track?) -> Double? {
        guard let first = a?.beatGrid, let second = b?.beatGrid else { return nil }
        return abs(first.bpm / (second.bpm * dj.beatRatio(second, first)) - 1)
    }

    // MARK: User side

    /// Leaves everything as it sounds right now. The queue stays, in case the user hands the mix back.
    public func takeOver() {
        guard control == .mixing else { return }
        if accent?.cue.kind == .stutter { endAccent() } // nobody would let go of the pad
        control = .user
        transition = nil
        plan = nil
        prepared = nil
        changes += 1
    }

    public func handBack() {
        guard control == .user else { return }
        restoreVocals()
        restoreStems()
        endAccent()
        for deck in DeckID.allCases {
            dj.perform(.setReverse(deck, false))
            dj.perform(.setSlipPad(deck, nil))
        }
        control = queue.isEmpty ? .idle : .mixing
        changes += 1
    }

    // MARK: Performing

    private var audibleDeck: DeckID? { DeckID.allCases.filter { dj.deck($0).isPlaying }.max { dj.gain($0) < dj.gain($1) } }

    func tick() {
        guard control == .mixing else { return }
        if let transition { return advance(transition) }
        if dj.stemsEnabled, !queue.isEmpty {
            for deck in DeckID.allCases where dj.deck(deck).isPlaying { dj.useCachedStems(deck) }
        }
        let playing = DeckID.allCases.filter { dj.deck($0).isPlaying }
        if dj.autoEffects && playing.count == 1 { updateAccent(on: playing[0]) } else { endAccent() }
        guard let step = queue.first else {
            if playing.isEmpty { currentMix = nil; control = .idle }
            return
        }
        guard playing.count < 2 else { return } // the user was mixing: wait until one track ends
        let old = playing.first
        guard let new = prepare(step, beside: old) else { return }
        if dj.stemsEnabled { dj.useCachedStems(new) }
        guard let old else { return startFirst(step, on: new) }

        if dj.deck(old).loop != nil { dj.perform(.toggleLoop(old)) } // would never reach the transition
        // Bring the old track fully in while the other deck is silent.
        let side = side(old)
        if dj.crossfader != side {
            dj.perform(.setCrossfader(dj.crossfader + (side - dj.crossfader).clamped(to: -0.025...0.025)))
        }
        if let plan, plan.awaitsStems, hasStems(for: step, from: old) { self.plan = nil }
        let plan = plan ?? makePlan(step, from: old)
        self.plan = plan
        // On time to the sample for hard starts; soft ones may begin a moment late, as they are silent at first.
        if dj.position(old) >= plan.start - (plan.style == .cut ? Self.lead : 0) { begin(step, plan, from: old) }
    }

    // MARK: Effects between transitions

    private func updateAccent(on deck: DeckID) {
        guard let floor, floor.deck == deck, let grid = dj.beatGrid(deck) else { return endAccent() }
        let period = 60 / grid.bpm, now = dj.position(deck)
        // Too late to begin: a transition or another effect was in the way.
        for i in effects.indices where effects[i].status == .planned {
            if (effects[i].accent.into - now) / period <= effects[i].accent.beats - 0.5 { effects[i].status = .skipped }
        }
        guard let cue = accent?.cue ?? nextCue(on: deck, at: now, period: period) else { return }
        let left = (cue.end - now) / period
        let clear = cue.planned == nil ? 4 * period : -0.01 // the app's own effects leave a bar dry before the mix
        guard left > 0, left <= cue.beats, cue.end + clear <= min(plan?.start ?? .infinity, dj.deck(deck).duration) else {
            return endAccent()
        }
        // Let go a little early, since a late tick would swallow the kick on the boundary.
        if accent != nil, cue.kind == .stutter, left * period <= Self.lead * 1.5 { return endAccent() }

        let depth = cue.kind.shape(left: left, of: cue.beats) * cue.amount * dj.accentStrength
        if accent == nil {
            let state = dj.deck(deck)
            // Avoid joining halfway through a sweep after a long transition.
            guard left > cue.beats - 0.5, state.effects.isEmpty, state.filter == 0, state.slipPad == nil else { return }
            accent = (deck, cue, state.effectAmount, depth)
            if let index = cue.planned {
                effects[index].status = .playing
            } else {
                accents.removeFirst()
                if accents.isEmpty { accents = Accent.round(after: cue.kind) }
            }
            switch cue.kind {
            case .reverse: dj.perform(.slipReverse(deck, beats: left))
            case .brake: dj.perform(.brakeEcho(deck))
            case .stutter: dj.perform(.setSlipPad(deck, .stutter))
            default: break
            }
            if let effect = cue.kind.effect {
                dj.perform(.setEffectAmount(deck, depth))
                dj.perform(.setEffect(deck, effect, true))
                return
            }
        }
        accent?.depth = depth
        if cue.kind == .filter {
            dj.perform(.setFilter(deck, depth))
        } else if cue.kind.effect != nil, dj.deck(deck).effectAmount != depth {
            dj.perform(.setEffectAmount(deck, depth))
        }
    }

    /// The accent due now, if any. The agent's come first.
    private func nextCue(on deck: DeckID, at now: Double, period: Double) -> Cue? {
        for (i, report) in effects.enumerated() where report.status == .planned {
            let one = report.accent
            guard one.span(period: period).contains(now) else { continue }
            return Cue(kind: one.effect, end: one.into, beats: one.beats, amount: one.amount ?? one.effect.usualAmount ?? 0, planned: i)
        }
        guard choosesEffects, let floor else { return nil }
        // Finish on an eight-bar boundary. Skip the opening and leave a full phrase dry between accents.
        let boundary = ((now - floor.phraseStart) / period / 32).rounded(.up) * 32
        let first = (((floor.since - floor.phraseStart) / period + 24) / 32).rounded(.up) * 32
        guard boundary >= first, (boundary - first).truncatingRemainder(dividingBy: 64) == 0 else { return nil }
        let kind = accents[0], end = floor.phraseStart + boundary * period
        let cue = Cue(kind: kind, end: end, beats: kind.usualBeats, amount: kind.usualAmount ?? 0)
        // Stay four bars away from anything the agent planned.
        let near = (end - (cue.beats + 16) * period)..<(end + 16 * period)
        guard !effects.contains(where: { $0.status != .skipped && $0.accent.span(period: period).overlaps(near) }) else { return nil }
        return cue
    }

    private func endAccent() {
        guard let accent else { return }
        self.accent = nil
        if let index = accent.cue.planned, effects.indices.contains(index) { effects[index].status = .done }
        // On hand-back, preserve any controls the user moved during the accent.
        let state = dj.deck(accent.deck)
        if let effect = accent.cue.kind.effect {
            if state.effects.contains(effect) { dj.perform(.setEffect(accent.deck, effect, false)) }
            if state.effectAmount == accent.depth {
                dj.perform(.setEffectAmount(accent.deck, accent.savedAmount))
            }
        } else if accent.cue.kind == .filter, state.filter == accent.depth {
            dj.perform(.setFilter(accent.deck, 0))
        } else if accent.cue.kind == .stutter, state.slipPad == .stutter {
            dj.perform(.setSlipPad(accent.deck, nil))
        }
    }

    private func takeEffects(_ step: MixStep, on deck: DeckID) {
        choosesEffects = step.effects == nil
        effects = (step.effects ?? []).map {
            EffectReport(accent: PlannedAccent(effect: $0.effect, into: snap($0.into, on: deck), beats: $0.beats, amount: $0.amount), status: .planned)
        }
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
            plan = nil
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
        plan = nil
        lastProblem = problem
        changes += 1
    }

    private func resetMixer(_ deck: DeckID, incoming: Bool = false) {
        for band in [EQBand.low, .mid, .high] { dj.perform(.setEQ(deck, band, 0)) }
        for effect in Effect.allCases { dj.perform(.setEffect(deck, effect, false)) }
        dj.perform(.setFilter(deck, 0))
        // Aim for -16 dBFS RMS. Only attenuate, leaving quiet masters at unity.
        // The channel fader is squared in MixEngine.
        let level = Double(dj.deck(deck).waveform.programRMS)
        let target = pow(10.0, -16.0 / 20)
        let volume = incoming && level > target ? sqrt(target / level) : 1
        dj.perform(.setVolume(deck, volume))
        dj.perform(.setKeyLock(deck, true))
    }

    private func took(_ step: MixStep) {
        queue.removeFirst()
        prepared = nil
        plan = nil
        played.append(step.trackID)
        dj.markPlayed(step.trackID)
    }

    private func startFirst(_ step: MixStep, on deck: DeckID) {
        resetMixer(deck, incoming: true)
        dj.perform(.setSync(deck, false))
        dj.perform(.setTempo(deck, 0))
        dj.perform(.setCrossfader(side(deck)))
        // Open with the last eight bars before the first drop.
        let map = songMap(deck)
        let entry = step.entryAt ?? max(map.peak - 32 * 60 / (dj.trackBPM(deck) ?? 120), map.firstBar)
        dj.perform(.seek(deck, entry))
        dj.perform(.play(deck))
        currentMix = nil
        latest = nil
        remember(step, entry: entry)
        floor = (deck, entry, step.playSeconds ?? dj.defaultPlaySeconds, map.phraseStart)
        takeEffects(step, on: deck)
        took(step)
        changes += 1
    }

    // MARK: Planning

    private func makePlan(_ step: MixStep, from old: DeckID) -> Plan {
        let new = old.other
        var style = step.style
        if style == .auto { style = pickStyle(from: old) }
        // Two melodies in distant keys should not overlap for long.
        let usual = step.style == .auto && style != .tempoRide && keysClash(on: old) ? 16 : style.usualBeats
        // The grid may have changed since the track was queued.
        if style.matchesBeats, !dj.canSync(new) { style = .echo }
        let beats = style == .cut ? 0 : style == .custom ? step.plan!.beats : Double(step.beats ?? usual)
        let lacksStems = style.matchesBeats && !hasStems(for: step, from: old)
        if lacksStems { style = .bassSwap }
        let curves = style == .custom ? step.plan : style.plan(beats: beats)
        let handover = curves?.handover ?? style.handover * beats
        let period = 60 / (dj.trackBPM(old) ?? 120)
        let before = handover * period

        let earliest = nextBar(old)
        let start: Double
        if let wanted = step.startAt {
            start = max(snap(wanted, on: old), earliest)
        } else if let wanted = step.leaveAt {
            start = max(snap(wanted, on: old) - before, earliest)
        } else {
            let current = floor?.deck == old ? floor : nil
            let map = songMap(old), since = current?.since ?? 0, seconds = current?.seconds ?? dj.defaultPlaySeconds
            let tail = (beats - handover) * period
            // Two drops need one in the old track as well.
            let drop = style != .doubleDrop ? nil : map.drops
                .filter { $0 >= earliest + before && $0 <= map.end - tail }.min { abs($0 - since - seconds) < abs($1 - since - seconds) }
            let exit = drop ?? map.exit(since: since, playing: seconds, earliest: earliest + before, tail: tail)
            start = max((exit ?? 0) - before, earliest)
        }

        let map = songMap(new)
        // Echo and cut start the new track at the handover, the others let it run up to it.
        let runUp = style.matchesBeats ? handover / beatRate(new, from: old) : 0
        var entry = step.entryAt.map { style.matchesBeats ? snap($0, on: new) : $0 } ?? max(map.peak - runUp, map.firstBar)
        if let wanted = step.landAt {
            entry = style.matchesBeats ? snap(wanted, on: new) - runUp : wanted
            // Too early in the track for the whole way in: take over some bars later.
            let bar = Self.beatsPerBar * 60 / (dj.trackBPM(new) ?? 120)
            if entry < 0 { entry += (-entry / bar - 0.001).rounded(.up) * bar }
        } else if step.entryAt == nil, style.matchesBeats, handover > beats / 2, map.peak - runUp < map.firstBar {
            // The drop comes too early for a long way in: land on the next four-bar block instead.
            let block = 16 * 60 / (dj.trackBPM(new) ?? 120)
            entry = map.phraseStart + ((map.firstBar + runUp - map.phraseStart) / block - 0.001).rounded(.up) * block - runUp
        }
        return Plan(
            style: style, beats: beats, handover: handover, curves: curves, awaitsStems: lacksStems, start: start, entry: entry, landing: entry + runUp, phraseStart: map.phraseStart)
    }

    /// Whether the stems this transition moves are loaded. True if it moves none.
    private func hasStems(for step: MixStep, from old: DeckID) -> Bool {
        guard let curves = step.plan ?? step.style.plan(beats: 32) else { return true }
        return [(old, true), (old.other, false)].allSatisfy { !curves.needsStems(old: $0.1) || !dj.deck($0.0).stemGains.isEmpty }
    }

    private func outline(_ step: MixStep, _ plan: Plan, from old: DeckID) -> Outline {
        let a = dj.track(on: old), b = dj.library.track(step.trackID)
        var change: Double?, match: Bool?
        if let first = a?.beatGrid, let second = b?.beatGrid { change = second.bpm * dj.beatRatio(second, first) / first.bpm - 1 }
        if let one = a?.key, let two = b?.key { match = one.matches(two) }
        return Outline(
            from: a?.id, to: step.trackID, style: plan.style, beats: plan.beats, start: plan.start,
            leave: plan.start + plan.handover * 60 / (dj.trackBPM(old) ?? 120), land: plan.landing,
            tempoChange: change, keysMatch: match, lacksStems: plan.awaitsStems)
    }

    /// Keeps the beat going whenever the tempos allow it. Tricks that interrupt it are left to whoever plans the set.
    private func pickStyle(from old: DeckID) -> MixStyle {
        guard let stretch = stretch(dj.track(on: old), dj.track(on: old.other)),
              stretch <= MixStyle.tempoRide.widestStretch else { return .echo }
        if stretch > Self.comfortableStretch { return .tempoRide }
        return lastStyle == .bassSwap ? .filter : .bassSwap
    }

    private func keysClash(on old: DeckID) -> Bool {
        guard let a = dj.track(on: old)?.key, let b = dj.track(on: old.other)?.key else { return false }
        return !a.matches(b)
    }

    private func songMap(_ deck: DeckID) -> SongMap {
        SongMap(waveform: dj.deck(deck).waveform, grid: dj.beatGrid(deck) ?? BeatGrid(bpm: 120, firstBeat: 0))
    }

    /// Beats of the old track per second of the new one.
    private func beatRate(_ new: DeckID, from old: DeckID) -> Double {
        guard let grid = dj.beatGrid(new), let other = dj.beatGrid(old) else { return 2 }
        return grid.bpm / 60 * dj.beatRatio(grid, other)
    }

    // MARK: Transitions

    private func begin(_ step: MixStep, _ plan: Plan, from old: DeckID) {
        endAccent()
        let new = old.other
        resetMixer(new, incoming: true)
        dj.perform(.setCrossfader(side(old)))
        let rate = beatRate(new, from: old)
        if plan.style.matchesBeats {
            // The playing deck must lead, also when the previous transition has not quite settled.
            if dj.syncLeader != old { dj.perform(.setSync(new, false)) }
            dj.perform(.setSync(new, true))
            // Account for noticing the start a little late.
            let late = (dj.position(old) - plan.start).clamped(to: 0...1) * (dj.trackBPM(old) ?? 120) / 60
            dj.perform(.seek(new, plan.entry + late / rate))
        } else {
            dj.perform(.setSync(new, false))
            dj.perform(.setTempo(new, 0))
        }
        let transition = Transition(
            step: step, plan: plan, from: old, beatRate: rate, oldTempo: dj.deck(old).tempo, loopBeats: dj.deck(old).loopBeats,
            effectAmounts: [old: dj.deck(old).effectAmount, new: dj.deck(new).effectAmount],
            isNewRunning: plan.style.matchesBeats)
        apply(transition, at: 0)
        if transition.isNewRunning { dj.perform(.play(new)) }
        remember(step, entry: plan.entry, plan: plan)
        floor = (new, plan.landing, step.playSeconds ?? dj.defaultPlaySeconds, plan.phraseStart)
        takeEffects(step, on: new)
        lastStyle = plan.style
        latest = outline(step, plan, from: old)
        took(step)
        self.transition = transition
        advance(transition)
    }

    private func advance(_ transition: Transition) {
        let plan = transition.plan, old = transition.from, new = transition.to
        if transition.isNewRunning {
            let beat = (dj.position(new) - plan.entry) * transition.beatRate
            // A transition that ends with the drop must not come late.
            let early = plan.handover == plan.beats ? Self.lead * transition.beatRate : 0
            if dj.deck(new).isPlaying, beat < plan.beats - early { return apply(transition, at: max(beat, 0)) }
        } else {
            let bpm = dj.trackBPM(old) ?? 120
            let left = plan.beats * 60 / bpm - (dj.position(old) - plan.start)
            if dj.deck(old).isPlaying, left > Self.lead { return apply(transition, at: plan.beats - left * bpm / 60) }
            // Start early by exactly what is left, so that the first kick lands on the old track's beat.
            let runUp = dj.deck(old).isPlaying ? left.clamped(to: -0.2...Self.lead) / (1 + dj.deck(old).tempo) : 0
            dj.perform(.seek(new, max(plan.landing - runUp, 0)))
            dj.perform(.play(new))
        }
        apply(transition, at: plan.beats)
        dj.perform(.pause(old))
        if dj.deck(old).loop != nil { dj.perform(.toggleLoop(old)) }
        dj.perform(.setLoopBeats(old, transition.loopBeats))
        resetMixer(old)
        if plan.curves != nil { for effect in dj.deck(new).effects { dj.perform(.setEffect(new, effect, false)) } }
        restoreEffectAmounts(transition)
        self.transition = nil
        changes += 1
    }

    private func apply(_ transition: Transition, at beat: Double) {
        let style = transition.plan.style, beats = transition.plan.beats, old = transition.from
        let lead = Self.lead * transition.beatRate * (1 + dj.deck(transition.to).tempo)
        let curves = transition.plan.curves
        let moves = curves?.moves(at: beat, lead: lead) ?? style.moves(at: beat, of: beats, lead: lead)
        dj.perform(.setCrossfader(side(old) * (1 - 2 * moves.fader)))
        for (deck, channel) in [(old, moves.old), (transition.to, moves.new)] {
            for (band, value) in [(EQBand.low, channel.low), (.mid, channel.mid), (.high, channel.high)]
            where dj.deck(deck).eq[band] != value {
                dj.perform(.setEQ(deck, band, value))
            }
            if dj.deck(deck).filter != channel.filter { dj.perform(.setFilter(deck, channel.filter)) }
            for (stem, gain) in channel.stems where dj.deck(deck).stemGains[stem].map({ $0 != gain }) ?? false {
                dj.perform(.setStemGain(deck, stem, gain))
                stemMoves[deck, default: [:]][stem] = gain
            }
            if let effect = channel.effect {
                let isOn = channel.amount > 0.005
                if isOn, dj.deck(deck).effectAmount != channel.amount { dj.perform(.setEffectAmount(deck, channel.amount)) }
                if isOn != dj.deck(deck).effects.contains(effect) { dj.perform(.setEffect(deck, effect, isOn)) }
            }
        }
        guard beat < beats else {
            restoreVocals()
            return restoreStems()
        }
        if let share = curves?.tempoShare(at: beat) ?? style.tempoShare(at: beat, of: beats) { dj.rideTempo(old, from: transition.oldTempo, share: share) }
        if style.matchesBeats && dj.stemsEnabled && !(curves?.movesVocals ?? false) { mixVocals(transition, beat: beat) }
        if let loop = curves?.loop(at: beat) ?? style.loop(at: beat, of: beats) {
            guard loop > 0 else {
                if dj.deck(old).loop != nil { dj.perform(.toggleLoop(old)) }
                return showProgress(transition, at: beat)
            }
            if dj.deck(old).loopBeats != loop { dj.perform(.setLoopBeats(old, loop)) }
            if dj.deck(old).loop == nil { dj.perform(.toggleLoop(old)) }
        }
        if style.echoes(at: beat, of: beats), !dj.deck(old).effects.contains(.echo) {
            dj.perform(.setEffect(old, .echo, true))
        }
        showProgress(transition, at: beat)
    }

    private func showProgress(_ transition: Transition, at beat: Double) {
        let plan = transition.plan
        progress = Progress(style: plan.style, from: transition.from, beat: beat, beats: plan.beats, handover: plan.handover)
    }

    private func restoreEffectAmounts(_ transition: Transition) {
        for (deck, amount) in transition.effectAmounts where dj.deck(deck).effectAmount != amount {
            dj.perform(.setEffectAmount(deck, amount))
        }
    }

    /// Brings back the stems that a plan moved, unless the user has moved them since.
    private func restoreStems() {
        for (deck, moves) in stemMoves {
            for (stem, last) in moves where dj.deck(deck).stemGains[stem] == last { dj.perform(.setStemGain(deck, stem, 1)) }
        }
        stemMoves.removeAll()
    }

    /// A new track starts with all its stems on.
    func forgetStemMoves(on deck: DeckID) {
        stemMoves[deck] = nil
        vocalMoves[deck] = nil
    }

    /// Keep one lead voice in front and trade it over the beat around the handover.
    private func mixVocals(_ transition: Transition, beat: Double) {
        let old = transition.from, new = transition.to
        guard let a = dj.vocals[old], let b = dj.vocals[new] else { return }
        let incoming = transition.plan.entry + beat / transition.beatRate
        let clash = a.near(dj.position(old)) && b.near(incoming)
        let handover = transition.plan.handover
        let trade = (beat - handover + 0.5).clamped(to: 0...1)
        for (deck, depth) in [(old, trade), (new, 1 - trade)] {
            // Leave manually adjusted vocals alone. Release more slowly between lines.
            guard let current = dj.deck(deck).stemGains[.vocals],
                  current == (vocalMoves[deck] ?? 1) else { continue }
            let target = clash ? 1 - 0.9 * depth : 1
            let gain = current + (target - current).clamped(to: -0.25...0.125)
            guard gain != current else { continue }
            dj.perform(.setStemGain(deck, .vocals, gain))
            vocalMoves[deck] = gain
        }
    }

    func forgetVocalMove(on deck: DeckID) {
        vocalMoves[deck] = nil
    }

    private func restoreVocals() {
        for (deck, last) in vocalMoves where dj.deck(deck).stemGains[.vocals] == last {
            dj.perform(.setStemGain(deck, .vocals, 1))
        }
        vocalMoves.removeAll()
    }

    private func side(_ deck: DeckID) -> Double { deck == .a ? -1 : 1 }

    /// To the nearest bar line, or by another rule.
    private func snap(_ seconds: Double, on deck: DeckID, _ rule: FloatingPointRoundingRule = .toNearestOrEven) -> Double {
        guard let grid = dj.beatGrid(deck) else { return seconds }
        return Self.snap(seconds, to: grid, rule)
    }

    private func nextBar(_ deck: DeckID) -> Double { snap(dj.position(deck) + Self.lead, on: deck, .up) }
}
