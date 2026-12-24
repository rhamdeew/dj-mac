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
            guard let style = MixStyle(rawValue: arguments.style ?? MixStyle.auto.rawValue) else {
                throw Failure(errorDescription: "style must be one of: \(MixStyle.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            try mixer.add(MixStep(
                trackID: try track(arguments).id, style: style, beats: arguments.beats,
                startAt: arguments.start_at, entryAt: arguments.entry_at,
                leaveAt: arguments.leave_at, landAt: arguments.land_at, playSeconds: arguments.play_seconds))
            return state()
        case "mix_now":
            try mixer.mixNow()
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

        init(_ track: Track) {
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
        struct Step: Encodable { let track: TrackInfo?, style: String, beats: Int?, play_seconds: Double }
        /// "agent" while the queue runs, "user" after a takeover, "idle" when nothing is planned.
        let control: String
        let decks: [Deck]
        let queue: [Step]
        let in_transition: Bool
        let next_transition_in_seconds: Double?
        /// What the app will do next and did last, with `auto` resolved. Next is missing until its track has loaded.
        let next_transition: Transition?, latest_transition: Transition?
        let played_track_ids: [Int64]
        let last_problem: String?
    }

    private struct Transition: Encodable {
        let from_track_id: Int64?, to_track_id: Int64
        let style: String, beats: Int
        let start_at: Double, leave_at: Double, land_at: Double
        let tempo_change_percent: Double?, keys_match: Bool?

        init(_ outline: AutoMixer.Outline) {
            (from_track_id, to_track_id) = (outline.from, outline.to)
            (style, beats) = (outline.style.rawValue, Int(outline.beats))
            (start_at, leave_at, land_at) = (rounded(outline.start), rounded(outline.leave), rounded(outline.land))
            (tempo_change_percent, keys_match) = (outline.tempoChange.map { rounded($0 * 100) }, outline.keysMatch)
        }
    }

    private func state() -> State {
        let playing = DeckID.allCases.first { dj.deck($0).isPlaying }
        return State(
            control: mixer.control == .mixing ? "agent" : mixer.control.rawValue,
            decks: DeckID.allCases.map {
                State.Deck(
                    deck: $0.rawValue, track: dj.track(on: $0).map(TrackInfo.init), is_playing: dj.deck($0).isPlaying,
                    bpm_now: dj.currentBPM($0).map(rounded), position: rounded(dj.position($0)))
            },
            queue: mixer.queue.map {
                State.Step(track: dj.library.track($0.trackID).map(TrackInfo.init), style: $0.style.rawValue, beats: $0.beats,
                    play_seconds: $0.playSeconds ?? dj.defaultPlaySeconds)
            },
            in_transition: mixer.isInTransition,
            next_transition_in_seconds: mixer.nextStart.flatMap { start in
                playing.map { rounded(max(start - dj.position($0), 0) / (1 + dj.deck($0).tempo)) }
            },
            next_transition: mixer.next.map(Transition.init), latest_transition: mixer.latest.map(Transition.init),
            played_track_ids: mixer.played,
            last_problem: mixer.lastProblem)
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
            /// Share of the section with vocals, 0...10. Missing unless stems were prepared for the track.
            let vocals: Int?
        }
        let track: TrackInfo
        let first_beat: Double?
        let phrase_start: Double?
        let hot_cues: [Double]
        /// Where the bass comes in hard, and where it falls away.
        let drops: [Double], breakdowns: [Double]
        /// Missing if the BPM is unknown.
        let sections: [Section]?
    }

    private func describe(_ track: Track) async throws -> Details {
        let url = track.url, grid = track.beatGrid, cache = dj.stemCache
        let (map, sections) = try await Task.detached { () throws -> (SongMap?, [Details.Section]?) in
            guard let grid else { return (nil, nil) }
            let loaded = try LoadedTrack(url: url)
            let map = SongMap(waveform: loaded.detail, grid: grid)
            let vocals = try? loaded.cachedStems(in: cache).map(VocalActivity.init)
            func level(_ value: Double) -> Int { Int((value * 10).rounded()) }
            return (map, try loaded.sections(map, bpm: grid.bpm).map {
                Details.Section(
                    at: rounded($0.start), until: rounded($0.end), bars: $0.bars, kind: $0.kind.rawValue,
                    changes: $0.changes.map(\.rawValue), bass: level($0.bass), mids: level($0.mids), highs: level($0.highs),
                    vocals: (vocals?.share(from: $0.start, to: $0.end)).map(level))
            })
        }.value
        return Details(
            track: TrackInfo(track), first_beat: track.firstBeat.map(rounded), phrase_start: map.map { rounded($0.phraseStart) },
            hot_cues: track.hotCues.values.sorted().map(rounded),
            drops: map?.drops.map(rounded) ?? [], breakdowns: map?.breakdowns.map(rounded) ?? [], sections: sections)
    }
}

private func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }
