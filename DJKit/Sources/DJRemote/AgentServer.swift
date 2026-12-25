import DJAudio
import DJCore
import DJLibrary
import DJLink
import Foundation

/// Answers agents: they look at the library and the decks, and plan the mix.
@MainActor
public final class AgentServer {
    private let dj: DJController
    private var mixer: AutoMixer { dj.autoMixer }
    private var analyses: [Track.ID: Cached] = [:]

    public init(dj: DJController) { self.dj = dj }

    public func start(path: String = LocalSocket.defaultPath) throws {
        try LocalSocket.listen(path: path) { [weak self] data in
            let reply: AgentReply
            if let request = try? JSONDecoder().decode(AgentRequest.self, from: data) {
                reply = await self?.handle(request) ?? AgentReply("DJ Mac is closing.", isError: true)
            } else {
                reply = AgentReply("Unreadable request.", isError: true)
            }
            return (try? JSONEncoder().encode(reply)) ?? Data()
        }
    }

    public func handle(_ request: AgentRequest) async -> AgentReply {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return AgentReply(String(decoding: try encoder.encode(try await perform(request)), as: UTF8.self))
        } catch {
            return AgentReply(error.localizedDescription, isError: true)
        }
    }

    private struct Failure: LocalizedError { let errorDescription: String? }

    private func perform(_ request: AgentRequest) async throws -> any Encodable {
        let arguments = request.arguments
        switch request.tool {
        case "get_state": return state()
        case "search_library": return try search(arguments)
        case "get_track": return try await describe(try track(arguments))
        case "queue_track":
            let step = try playableStep(arguments)
            try mixer.add(step)
            return state(warnings: step.plan?.warnings)
        case "change_queued":
            let step = try playableStep(arguments)
            try mixer.change(try queueID(arguments), to: step)
            return state(warnings: step.plan?.warnings)
        case "remove_queued":
            try mixer.change(try queueID(arguments), to: nil)
            return state()
        case "get_transition_curves": return try curves(arguments)
        case "check_transition": return try await check(arguments)
        case "mix_now":
            try mixer.mixNow()
            return state()
        case "play_effect":
            try mixer.playEffect(
                try accent(arguments.effect), into: arguments.into, beats: arguments.beats.map(Double.init), amount: arguments.amount)
            return state()
        case "clear_queue":
            try mixer.clearQueue()
            return state()
        case "stop_music":
            try mixer.stop()
            return state()
        case "wait":
            let before = mixer.changes
            let end = ContinuousClock.now + .seconds(min(max(arguments.seconds ?? 50, 0), 55))
            while mixer.changes == before, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(200)) }
            return state()
        default:
            throw Failure(errorDescription: "Unknown tool \(request.tool).")
        }
    }

    private func queueID(_ arguments: AgentRequest.Arguments) throws -> Int {
        guard let id = arguments.queue_id else { throw Failure(errorDescription: "Give the queue_id from queue in get_state.") }
        return id
    }

    private func playableStep(_ arguments: AgentRequest.Arguments) throws -> MixStep {
        let step = try step(arguments)
        if let plan = step.plan ?? step.style.plan(beats: 32), plan.usesStems, !dj.stemsEnabled {
            throw Failure(errorDescription: "This transition needs Stems. Ask the user to turn it on beside REC, or use another style.")
        }
        return step
    }

    private func track(_ arguments: AgentRequest.Arguments) throws -> Track {
        guard let id = arguments.track_id, let track = dj.library.track(id) else {
            throw Failure(errorDescription: "track_id must be an id from search_library.")
        }
        return track
    }

    // MARK: Answers

    private struct TrackInfo: Encodable {
        let track_id: Int64, title: String, artist: String, bpm: Double?, seconds: Double

        let key: String?, camelot: String?, genre: String?
        let energy: Int?
        /// Present if the user marked the track as explicit.
        let explicit: Bool?

        init(_ track: Track) {
            explicit = track.isExplicit ? true : nil
            energy = track.energy
            genre = track.genre.isEmpty ? nil : track.genre
            key = track.key?.name
            camelot = track.key?.wheel
            (track_id, title, artist) = (track.id, track.title, track.artist)
            (bpm, seconds) = (track.bpm.map(rounded), rounded(track.duration))
        }
    }

    private struct State: Encodable {
        struct Deck: Encodable { let deck: String, track: TrackInfo?, is_playing: Bool, bpm_now: Double?, position: Double }
        struct Step: Encodable { let queue_id: Int, track: TrackInfo?, style: String, beats: Int?, play_seconds: Double, effects: [Effect]? }
        /// Status is planned, playing, done or skipped. Missing in the queue.
        struct Effect: Encodable {
            let effect: String, into: Double, beats: Double, status: String?

            init(_ accent: PlannedAccent, status: String? = nil) {
                (effect, into, beats, self.status) = (accent.effect.rawValue, rounded(accent.into), accent.beats, status)
            }
        }
        /// "agent" while the queue runs, "user" after a takeover, "idle" when nothing is planned.
        let control: String
        let decks: [Deck]
        let queue: [Step]
        let in_transition: Bool
        let next_transition_in_seconds: Double?
        /// What the app will do next and did last, with `auto` resolved. Next is missing until its track has loaded.
        let next_transition: Transition?, latest_transition: Transition?
        /// Heard since the app was opened, also if the user played them.
        let played_track_ids: [Int64]
        let last_problem: String?
        /// Whether the user turned Stems on. Styles that move stems need it.
        let stems_enabled: Bool
        /// False if the user turned effects between transitions off.
        let effects_enabled: Bool
        /// Planned by the agent for the playing track.
        let effects: [Effect]
        /// Whether the app adds effects of its own to the playing track.
        let app_chooses_effects: Bool
        /// About the custom transition just queued.
        let warnings: [String]?
    }

    private struct Transition: Encodable {
        let from_track_id: Int64?, to_track_id: Int64
        let style: String, beats: Int
        let start_at: Double, leave_at: Double, land_at: Double
        let tempo_change_percent: Double?, keys_match: Bool?
        /// Present if another style takes over because stems are not loaded.
        let note: String?

        init(_ outline: AutoMixer.Outline) {
            (from_track_id, to_track_id) = (outline.from, outline.to)
            (style, beats) = (outline.style.rawValue, Int(outline.beats))
            (start_at, leave_at, land_at) = (rounded(outline.start), rounded(outline.leave), rounded(outline.land))
            (tempo_change_percent, keys_match) = (outline.tempoChange.map { rounded($0 * 100) }, outline.keysMatch)
            note = outline.lacksStems ? "Stems are not loaded for both tracks, so bass_swap takes the place of the planned style." : nil
        }
    }

    private func state(warnings: [String]? = nil) -> State {
        let playing = DeckID.allCases.first { dj.deck($0).isPlaying }
        return State(
            control: mixer.control == .mixing ? "agent" : mixer.control.rawValue,
            decks: DeckID.allCases.map {
                State.Deck(
                    deck: $0.rawValue, track: dj.track(on: $0).map(TrackInfo.init), is_playing: dj.deck($0).isPlaying,
                    bpm_now: dj.currentBPM($0).map(rounded), position: rounded(dj.position($0)))
            },
            queue: mixer.queue.map {
                State.Step(queue_id: $0.id, track: dj.library.track($0.trackID).map(TrackInfo.init), style: $0.style.rawValue, beats: $0.beats,
                    play_seconds: $0.playSeconds ?? dj.defaultPlaySeconds, effects: $0.effects?.map { State.Effect($0) })
            },
            in_transition: mixer.isInTransition,
            next_transition_in_seconds: mixer.nextStart.flatMap { start in
                playing.map { rounded(max(start - dj.position($0), 0) / (1 + dj.deck($0).tempo)) }
            },
            next_transition: mixer.next.map(Transition.init), latest_transition: mixer.latest.map(Transition.init),
            played_track_ids: dj.playedTracks,
            last_problem: mixer.lastProblem, stems_enabled: dj.stemsEnabled,
            effects_enabled: dj.autoEffects, effects: mixer.effects.map { State.Effect($0.accent, status: $0.status.rawValue) },
            app_chooses_effects: dj.autoEffects && mixer.choosesEffects, warnings: warnings)
    }

    private struct Results: Encodable { let total: Int, tracks: [TrackInfo] }

    private func search(_ arguments: AgentRequest.Arguments) throws -> Results {
        var reference: MusicalKey?
        if let id = arguments.compatible_with {
            guard let track = dj.library.track(id) else {
                throw Failure(errorDescription: "compatible_with must be a track ID from search_library.")
            }
            guard let key = track.key else {
                throw Failure(errorDescription: "Reference key unknown. Omit compatible_with and search by BPM.")
            }
            reference = key
        }
        let low = arguments.min_energy ?? 1, high = arguments.max_energy ?? 10
        guard low >= 1, high <= 10, low <= high else {
            throw Failure(errorDescription: "Energy must be an ordered range from 1 to 10.")
        }
        let found = dj.library.search(arguments.query ?? "").filter {
            if arguments.exclude_explicit == true, $0.isExplicit { return false }
            if arguments.min_energy != nil || arguments.max_energy != nil {
                guard let energy = $0.energy, (low...high).contains(energy) else { return false }
            }
            if let reference {
                guard $0.id != arguments.compatible_with, let key = $0.key, reference.matches(key) else { return false }
            }
            guard arguments.min_bpm != nil || arguments.max_bpm != nil else { return true }
            guard let bpm = $0.bpm else { return false }
            return bpm >= arguments.min_bpm ?? 0 && bpm <= arguments.max_bpm ?? .infinity
        }
        return Results(total: found.count, tracks: found.prefix(min(max(arguments.limit ?? 50, 1), 200)).map(TrackInfo.init))
    }

    private struct Details: Encodable {
        /// Levels are 0...10, compared to the loudest parts of the track.
        struct Section: Encodable {
            let at: Double, until: Double, bars: Int, kind: String, changes: [String]
            let bass: Int, mids: Int, highs: Int
            /// Share of the section with vocals and with drums, 0...10. Missing unless stems were prepared for the track.
            let vocals: Int?, drums: Int?
        }
        /// Score is 0...10, to compare passages of this track.
        struct Highlight: Encodable { let at: Double, until: Double, score: Int, why: [String] }
        let track: TrackInfo
        /// The most exciting passages, best first. Missing if the BPM is unknown.
        let highlights: [Highlight]?
        let first_beat: Double?
        let phrase_start: Double?
        /// Length of a bar, to work out times.
        let bar_seconds: Double?
        let sound_ends: Double?
        let hot_cues: [Double]
        /// Where the bass comes in hard, and where it falls away.
        let drops: [Double], breakdowns: [Double]
        let stems_prepared: Bool
        /// Start and end of each sung or spoken stretch. Missing without stems.
        let vocal_lines: [[Double]]?
        /// Missing if the BPM is unknown.
        let sections: [Section]?
    }

    private struct Cached { let grid: BeatGrid, analysis: TrackAnalysis, date: Date }

    /// Nil if the BPM is unknown.
    private func analysis(_ track: Track) async throws -> TrackAnalysis? {
        guard let grid = track.beatGrid else { return nil }
        // Stems may have been prepared since.
        if let known = analyses[track.id], known.grid == grid, known.analysis.vocals != nil || known.date.timeIntervalSinceNow > -60 {
            return known.analysis
        }
        let url = track.url, cache = dj.stemCache
        let result = try await Task.detached { try TrackAnalysis(url: url, grid: grid, stems: cache) }.value
        if analyses.count >= 200 { analyses.removeAll() }
        analyses[track.id] = Cached(grid: grid, analysis: result, date: Date())
        return result
    }

    private func describe(_ track: Track) async throws -> Details {
        let known = try await analysis(track), map = known?.map
        return Details(
            track: TrackInfo(track),
            highlights: known?.highlights(hotCues: Array(track.hotCues.values)).map {
                Details.Highlight(at: rounded($0.start), until: rounded($0.end), score: level($0.score), why: $0.reasons.map(\.rawValue))
            },
            first_beat: track.firstBeat.map(rounded), phrase_start: map.map { rounded($0.phraseStart) },
            bar_seconds: track.beatGrid.map { (240 / $0.bpm * 1000).rounded() / 1000 }, sound_ends: map.map { rounded($0.end) },
            hot_cues: track.hotCues.values.sorted().map(rounded),
            drops: map?.drops.map(rounded) ?? [], breakdowns: map?.breakdowns.map(rounded) ?? [],
            stems_prepared: known?.vocals != nil, vocal_lines: known?.vocals?.lines.map { $0.map(rounded) },
            sections: known.map { known in
                known.sections.map { part in
                    Details.Section(
                        at: rounded(part.start), until: rounded(part.end), bars: part.bars, kind: part.kind.rawValue,
                        changes: part.changes.map(\.rawValue), bass: level(part.bass), mids: level(part.mids), highs: level(part.highs),
                        vocals: known.vocals.map { level($0.share(from: part.start, to: part.end)) },
                        drums: known.drums.map { level($0.share(from: part.start, to: part.end)) })
                }
            })
    }

    // MARK: Planning

    private struct Curves: Encodable {
        let style: String, beats: Double, handover: Double, moves: [TransitionPlan.Move], loops: [[Double]]
    }

    private struct Check: Encodable {
        struct Part: Encodable {
            let at: Double, section: String, bass: Int, mids: Int, highs: Int, vocals: Int?, level: Int

            init(_ part: TransitionCheck.Part) {
                (at, section) = (rounded(part.at), part.section?.kind.rawValue ?? "silence")
                (bass, mids, highs) = (AgentServer.level(part.section?.bass), AgentServer.level(part.section?.mids), AgentServer.level(part.section?.highs))
                (vocals, level) = (part.vocals.map(AgentServer.level), AgentServer.level(part.level))
            }
        }
        struct Slot: Encodable { let beat: Double, old: Part, new: Part }
        let beats: Double, handover: Double
        let start_at: Double, leave_at: Double, entry_at: Double, land_at: Double
        let tempo_change_percent: Double, keys_match: Bool?
        let warnings: [String]
        let timeline: [Slot]
    }

    private nonisolated static func level(_ value: Double?) -> Int { Int(((value ?? 0) * 10).rounded()) }
    private func level(_ value: Double) -> Int { Self.level(value) }

    private func step(_ arguments: AgentRequest.Arguments) throws -> MixStep {
        guard let style = MixStyle(rawValue: arguments.style ?? MixStyle.auto.rawValue) else {
            throw Failure(errorDescription: "style must be one of: \(MixStyle.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        var plan: TransitionPlan?
        if style == .custom {
            guard let beats = arguments.beats, let handover = arguments.handover, let moves = arguments.moves else {
                throw Failure(errorDescription: "custom needs beats, handover and moves. See get_transition_curves for examples.")
            }
            plan = TransitionPlan(
                beats: Double(beats), handover: handover, moves: moves.map { .init(control: $0.control, points: $0.points) },
                loops: arguments.loops ?? [])
        } else if arguments.moves != nil || arguments.loops != nil || arguments.handover != nil {
            throw Failure(errorDescription: "handover, moves and loops only work with style custom.")
        }
        return MixStep(
            trackID: try track(arguments).id, style: style, beats: plan == nil ? arguments.beats : nil,
            startAt: arguments.start_at, entryAt: arguments.entry_at,
            leaveAt: arguments.leave_at, landAt: arguments.land_at, playSeconds: arguments.play_seconds, plan: plan,
            effects: try arguments.effects?.map {
                PlannedAccent(effect: try accent($0.effect), into: $0.into, beats: $0.beats, amount: $0.amount)
            })
    }

    private func accent(_ name: String?) throws -> Accent {
        guard let accent = name.flatMap(Accent.init(rawValue:)) else {
            throw Failure(errorDescription: "effect must be one of: \(Accent.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        return accent
    }

    private func curves(_ arguments: AgentRequest.Arguments) throws -> Curves {
        let beats = Double(arguments.beats ?? 32)
        guard (8...128).contains(beats), beats.truncatingRemainder(dividingBy: 4) == 0 else {
            throw Failure(errorDescription: "beats must be whole bars, from 8 to 128.")
        }
        guard let style = arguments.style.flatMap(MixStyle.init(rawValue:)), let plan = style.plan(beats: beats) else {
            let names = MixStyle.allCases.filter { $0.plan(beats: 32) != nil }.map(\.rawValue)
            throw Failure(errorDescription: "Curves are available for: \(names.joined(separator: ", ")).")
        }
        return Curves(style: style.rawValue, beats: beats, handover: plan.handover, moves: plan.moves, loops: plan.loops)
    }

    private func check(_ arguments: AgentRequest.Arguments) async throws -> Check {
        guard let id = arguments.from_track_id, let from = dj.library.track(id) else {
            throw Failure(errorDescription: "from_track_id must be an id from search_library.")
        }
        let to = try track(arguments), step = try step(arguments)
        guard let old = try await analysis(from), let new = try await analysis(to), let a = from.beatGrid, let b = to.beatGrid else {
            throw Failure(errorDescription: "BPM is unknown for one of the tracks, so they cannot overlap on the beat.")
        }
        let check = try mixer.check(step, after: old, into: new)
        let ratio = (check.land - check.entry) > 0 ? (check.leave - check.start) / (check.land - check.entry) : nil
        var match: Bool?
        if let one = from.key, let two = to.key { match = one.matches(two) }
        return Check(
            beats: check.beats, handover: check.handover, start_at: rounded(check.start), leave_at: rounded(check.leave),
            entry_at: rounded(check.entry), land_at: rounded(check.land),
            tempo_change_percent: rounded(((ratio ?? b.bpm / a.bpm) - 1) * 100), keys_match: match,
            warnings: check.warnings + (check.beats > 16 && match == false ? ["The keys clash. Use 16 beats, or keep the melodies apart."] : []),
            timeline: check.slots.map { .init(beat: $0.beat, old: .init($0.old), new: .init($0.new)) })
    }
}

private func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }
