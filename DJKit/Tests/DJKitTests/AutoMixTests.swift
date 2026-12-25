import AVFoundation
import Foundation
import Testing
@testable import DJAudio
@testable import DJCore
@testable import DJLibrary
import DJLink
@testable import DJMIDI
import DJRemote

@MainActor
struct AutoMixTests {
    let engine: MixEngine
    let library: Library
    let dj: DJController
    var mixer: AutoMixer { dj.autoMixer }

    init() throws {
        engine = try MixEngine(offline: true)
        library = try Library(path: ":memory:")
        dj = DJController(engine: engine, library: library)
    }

    /// A tone in the library, with a hand-made beat grid.
    private func track(bpm: Double, firstBeat: Double = 0, seconds: Int = 24, level: Float = 0.3) async throws -> Track.ID {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "\(UUID().uuidString).caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let count = seconds * 44_100
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<count { buffer.floatChannelData![0][i] = level * sinf(Float(i) * 0.06) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        await library.importFiles([url])
        await library.waitForAnalysis()
        let id = try #require(library.track(at: url)).id
        library.setBPM(bpm, for: id)
        library.setFirstBeat(firstBeat, for: id)
        return id
    }

    /// Runs the app until something is true. Returns the time it took.
    @discardableResult
    private func run(upTo seconds: Double, until done: () -> Bool = { false }) async throws -> Double {
        var time = 0.0
        while time < seconds, !done() {
            dj.refresh()
            for deck in DeckID.allCases { await dj.waitForLoad(deck) }
            _ = try engine.renderOffline(frames: 2205)
            time += 0.05
        }
        return time
    }

    @Test func matchesDifferentMastersWithoutBoostingQuietTracks() async throws {
        for level: Float in [0.3, 0.6, 0.05] {
            let id = try await track(bpm: 120, level: level)
            try mixer.add(MixStep(trackID: id, style: .cut, startAt: 4))
        }
        func output() throws -> Float {
            let samples = try engine.renderOffline(frames: 8820).suffix(4410)
            return sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
        }
        try await run(upTo: 2) { mixer.played.count == 1 }
        let first = try output()
        try await run(upTo: 6) { mixer.played.count == 2 }
        let second = try output()
        #expect(abs(first - 0.1585) < 0.005 && abs(second - first) < 0.005)
        try await run(upTo: 6) { mixer.played.count == 3 }
        #expect(dj.deck(.a).volume == 1)
    }

    @Test func preferencesSurviveRelaunchButStemsRemainOff() throws {
        let suite = "DJMacTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = DJController(engine: engine, library: library, settings: defaults)
        first.setDefaultPlaySeconds(60)
        first.setDefaultPlaySeconds(0)
        first.setAccentStrength(0.35)
        first.setAutoEffects(false)
        first.setStemCacheLimit(8)
        first.setStemsEnabled(true)
        let next = DJController(engine: try MixEngine(offline: true), library: library, settings: defaults)
        #expect(next.defaultPlaySeconds == 60 && next.accentStrength == 0.35)
        #expect(!next.autoEffects && !next.stemsEnabled)
        #expect(next.stemCache.byteLimit == 8 << 30)
    }

    @Test func historyPersistsAndReplayIsAtomic() async throws {
        let a = try await track(bpm: 120), b = try await track(bpm: 120)
        try mixer.add(MixStep(trackID: a))
        try mixer.add(MixStep(trackID: b, style: .bassSwap, beats: 8, startAt: 4))
        try await run(upTo: 10) { mixer.played.count == 2 }
        let next = DJController(engine: try MixEngine(offline: true), library: library)
        let saved = try #require(next.autoMixer.history.first)
        #expect(saved.steps.map(\.trackID) == [a, b])
        #expect(saved.steps.last?.style == .bassSwap && saved.steps.last?.startAt == 4)
        try next.autoMixer.replay(saved)
        #expect(next.autoMixer.queue.map(\.trackID) == [a, b])
        try next.autoMixer.stop()
        library.remove([b])
        #expect(throws: AutoMixer.Problem.self) { try next.autoMixer.replay(saved) }
        #expect(next.autoMixer.queue.isEmpty && next.autoMixer.control == .idle)
    }

    @Test func playsASetUnattended() async throws {
        var ids: [Track.ID] = []
        for bpm in [120.0, 124, 122, 121, 90, 60] { ids.append(try await track(bpm: bpm, firstBeat: 0.1)) }
        for (id, style) in zip(ids, [MixStyle.blend, .bassSwap, .filter, .loopRoll, .echo, .cut]) {
            try mixer.add(MixStep(trackID: id, style: style, beats: 8, playSeconds: 15))
        }
        var silence = 0.0, worst = 0.0
        let time = try await run(upTo: 130) {
            let isPlaying = DeckID.allCases.contains { dj.deck($0).isPlaying }
            silence = isPlaying || mixer.queue.isEmpty ? 0 : silence + 0.05
            worst = max(worst, silence)
            return mixer.control == .idle
        }
        #expect(mixer.played == ids)
        #expect(worst < 0.2)
        #expect(mixer.lastProblem == nil)
        #expect(time > 60 && time < 130)
        for deck in DeckID.allCases {
            #expect(dj.deck(deck).eq.values.allSatisfy { $0 == 0 } && dj.deck(deck).effects.isEmpty && dj.deck(deck).filter == 0)
            #expect(dj.deck(deck).loop == nil && dj.deck(deck).loopBeats == 4)
        }
    }

    @Test func transitionIsOnTheBeatAndInPhrase() async throws {
        let first = try await track(bpm: 120, firstBeat: 0.1), second = try await track(bpm: 126, firstBeat: 0.3)
        try mixer.add(MixStep(trackID: first))
        try mixer.add(MixStep(trackID: second, style: .bassSwap, beats: 16, startAt: 6.3))
        try await run(upTo: 20) { mixer.isInTransition }
        #expect(abs(dj.position(.a) - 6.1) < 0.12) // snapped to a bar
        try await run(upTo: 1)
        // Same beat, not only the same phase.
        let old = (dj.position(.a) - 6.1) * 2, new = (dj.position(.b) - 0.3) * 126 / 60
        #expect(abs(old - new) < 0.02)
        #expect(dj.deck(.b).eq[.low] == -1 && dj.deck(.a).eq[.low] == 0)
        try await run(upTo: 4)
        #expect(dj.deck(.b).eq[.low] == 0 && dj.deck(.a).eq[.low] == -1)
        try await run(upTo: 20) { !mixer.isInTransition }
        #expect(!dj.deck(.a).isPlaying && dj.deck(.b).isPlaying && dj.crossfader == 1)
        try await run(upTo: 3)
        #expect(abs(dj.currentBPM(.b)! - 126) < 0.001)
    }

    @Test(arguments: [0.5, 2.0])
    func blendCountsOutgoingBeatsAcrossTempoRatios(ratio: Double) async throws {
        let bpm = ratio == 2 ? 72.0 : 144.0
        let first = try await track(bpm: bpm, firstBeat: 0.1)
        let second = try await track(bpm: bpm * ratio, firstBeat: 0.3)
        let start = 0.1 + 4 * 60 / bpm
        try mixer.add(MixStep(trackID: first))
        try mixer.add(MixStep(trackID: second, style: .blend, beats: 16, startAt: start, entryAt: 0.3))
        try await run(upTo: 15) { (mixer.progress?.beat ?? 0) >= 8 }
        let progress = try #require(mixer.progress)
        #expect(progress.style == .blend)
        #expect(abs((dj.position(.a) - start) * bpm / 60 - 8) < 0.2)
        #expect(abs((dj.position(.b) - 0.3) * bpm * ratio / 60 - 8 * ratio) < 0.2 * ratio)
        try await run(upTo: 10) { !mixer.isInTransition }
        #expect(!dj.deck(.a).isPlaying && dj.deck(.b).isPlaying)
        #expect(abs((dj.position(.b) - 0.3) * bpm / 60 - 16) < 0.2)
    }

    /// Four-bar blocks of a 120 BPM track, given by their bass level.
    private func map(_ lows: [Float]) -> SongMap {
        var waveform = WaveformDetail()
        for low in lows {
            waveform.lows += Array(repeating: low, count: 1600)
            waveform.peaks += Array(repeating: low == 0 ? 0 : low + 0.2, count: 1600)
        }
        return SongMap(waveform: waveform, grid: BeatGrid(bpm: 120, firstBeat: 0))
    }

    @Test func repeatedBassChangesLocateOffsetPhrases() {
        for offset in 1...7 {
            var wave = WaveformDetail()
            for bar in 0..<(offset + 32) {
                let loud = (offset..<(offset + 8)).contains(bar) || bar >= offset + 16
                wave.lows += Array(repeating: loud ? 0.5 : 0.1, count: 400)
                wave.peaks += Array(repeating: 0.7, count: 400)
            }
            let song = SongMap(waveform: wave, grid: BeatGrid(bpm: 120, firstBeat: 0))
            let start = Double(offset * 2)
            #expect(song.phraseStart == start)
            #expect(song.drops == [start, start + 32])
            #expect(song.breakdowns == [start + 16])
            #expect(song.exit(since: 0, playing: 20, earliest: 10, tail: 4) == start + 16)
        }
        #expect(map([0.1, 0.5, 0.5, 0.5]).phraseStart == 0)
        #expect(map([0.1, 0.5, 0.1, 0.5, 0.1, 0.5, 0.1]).phraseStart == 0)
    }

    @Test func highlightsPreferDropsVocalsAndHotCues() {
        // Blocks of four bars at 120 BPM: quiet intro, groove, breakdown, full groove, outro.
        let bass = [0.1, 0.1, 0.7, 0.7, 0.7, 0.7, 0.1, 0.1, 1, 1, 1, 1, 0.7, 0.7, 0.7, 0.7, 0.1, 0.1]
        let sounds = bass.map { level in
            var sound = SoundLevels()
            (sound.bass, sound.mids, sound.highs) = (level, level, level)
            return sound
        }
        let starts = bass.indices.map { Double($0) * 8 }
        func find(cues: [Double] = [], vocals: ((Double, Double) -> Double)? = nil) -> [Highlight] {
            Highlight.find(starts: starts, sounds: sounds, bar: 2, end: 144, phraseStart: 0, hotCues: cues, vocals: vocals)
        }
        let plain = find()
        #expect(plain.map(\.start) == [64, 16] && plain[0].end == 96)
        #expect(plain[0].reasons == [.drop, .fullEnergy] && plain[0].score > 0.99)
        #expect(find(cues: [16.5])[1].reasons == [.drop, .hotCue])
        let sung = find { from, _ in from == 96 ? 1 : 0 }
        #expect(sung.first { $0.start == 96 }?.reasons == [.vocals])
        // A drop counts even where the phrases seem to start elsewhere.
        let shifted = Highlight.find(starts: starts, sounds: sounds, bar: 2, end: 144, phraseStart: 8, hotCues: [], vocals: nil)
        #expect(shifted.first?.start == 64)
        #expect(Highlight.find(starts: [], sounds: [], bar: 2, end: 0, phraseStart: 0, hotCues: [], vocals: nil).isEmpty)
    }

    @Test func sectionsShowWhatChangesAndWhen() throws {
        // At 120 BPM four bars last 8 s: melody, both, both, melody, other melody, both, silence.
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let rate = 44_100, count = 56 * rate
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<(48 * rate) {
            let part = i / (8 * rate), time = Float(i) / Float(rate)
            let melody: Float = part < 3 ? 440 : part == 3 ? 440 : 622.25
            let bass: Float = [1, 2, 5].contains(part) ? 0.4 : 0
            buffer.floatChannelData![0][i] = 0.2 * sinf(2 * .pi * melody * time) + bass * sinf(2 * .pi * 60 * time)
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let loaded = try LoadedTrack(url: url)
        let grid = BeatGrid(bpm: 120, firstBeat: 0)
        let sections = try loaded.sections(SongMap(waveform: loaded.detail, grid: grid), bpm: grid.bpm)
        #expect(sections.map { ($0.start * 10).rounded() / 10 } == [0, 8, 24, 32, 40])
        #expect(sections.map(\.kind) == [.intro, .main, .breakdown, .breakdown, .main])
        #expect(sections.map(\.changes) == [[], [.bassIn], [.bassOut], [.newHarmony], [.bassIn]])
        #expect(sections.map(\.bars) == [4, 8, 4, 4, 4])
    }

    @Test(arguments: [MixStyle.bassSwap, .tempoRide, .echo, .cut, .eqSwap, .longBlend, .doubleDrop, .loopOut, .buildDrop, .chop])
    func leavesAndLandsWhereAsked(style: MixStyle) async throws {
        let first = try await track(bpm: 120), second = try await track(bpm: 126, firstBeat: 0.3)
        let land = 0.3 + 32 * 60 / 126.0
        try mixer.add(MixStep(trackID: first, entryAt: 0))
        try mixer.add(MixStep(trackID: second, style: style, beats: 8, leaveAt: 12, landAt: land))
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: first, startAt: 1, leaveAt: 2)) }
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: first, entryAt: 1, landAt: 2)) }
        try await run(upTo: 5) { mixer.next != nil }
        let next = try #require(mixer.next)
        #expect(next.style == style && next.from == first && next.to == second)
        #expect(abs(next.leave - 12) < 0.001 && abs(next.land - land) < 0.001)
        #expect(abs(try #require(next.tempoChange) - 0.05) < 0.001)
        // Where the new track really is when the old one gets there.
        var landed: Double?
        try await run(upTo: 20) {
            // Echo and cut stop the old track up to a tick early.
            if landed == nil, dj.position(.a) >= 11.9, dj.deck(.b).isPlaying { landed = dj.position(.b) - (dj.position(.a) - 12) }
            return mixer.played.count == 2 && !mixer.isInTransition
        }
        #expect(abs(try #require(landed) - land) < 0.15)
        #expect(mixer.latest == next)
    }

    @Test func findsDropsAndLeavesAtTheBreakdown() {
        let song = map([0.1, 0.1, 0.4, 0.4, 0.4, 0.4, 0.4, 0.4, 0.4, 0.4, 0.1, 0.1, 0.4, 0.4, 0.4, 0.4, 0.1, 0])
        #expect(song.drops == [16, 96] && song.breakdowns == [80, 128])
        #expect(song.peak == 16 && song.firstBar == 0)
        #expect(song.exit(since: 16, playing: 75, earliest: 0, tail: 8) == 80)
        #expect(song.exit(since: 16, playing: 75, earliest: 100, tail: 8) == 112)
        #expect(song.exit(since: 16, playing: 75, earliest: 134, tail: 8) == nil)
        #expect(map([0.4, 0.4, 0.4, 0.4]).peak == 0)
    }

    @Test func movesAreContinuousExceptForTheDrop() {
        for style in [MixStyle.blend, .bassSwap, .filter, .tempoRide] {
            var last = style.moves(at: 0, of: 32)
            #expect(last.fader == 0 && last.new.low == -1 && last.old == .init())
            for beat in stride(from: 0.1, to: 32, by: 0.1) {
                let moves = style.moves(at: beat, of: 32)
                #expect(abs(moves.fader - last.fader) < 0.02)
                // Compare gain, since the low knob is logarithmic.
                for (a, b) in [(moves.old.low, last.old.low), (moves.new.low, last.new.low)] {
                    #expect(abs(pow(10, 2 * a) - pow(10, 2 * b)) < 0.32)
                }
                #expect(abs(moves.old.filter - last.old.filter) < 0.02 && abs(moves.new.mid - last.new.mid) < 0.021)
                last = moves
            }
            #expect(last.fader > 0.99 && last.new == .init())
            // Only the new bassline remains at the handover.
            let drop = style.moves(at: 32 * style.handover, of: 32)
            #expect(drop.new.low == 0 && drop.old.low == -1)
            // Someone always carries the bass.
            for beat in stride(from: 0.0, to: 32, by: 0.1) {
                let moves = style.moves(at: beat, of: 32)
                #expect(max(moves.old.low, moves.new.low) > -0.12)
                #expect(moves.old.filter == 0 || moves.new.low == 0)
            }
        }
    }

    @Test(arguments: Array(stride(from: 8.0, through: 128, by: 4)))
    func builtInPlansAreValidAndSoundRight(beats: Double) throws {
        let plans = MixStyle.allCases.compactMap { $0.plan(beats: beats) }
        #expect(plans.count == 8)
        for plan in plans {
            try plan.validate()
            // A build-up is meant to go without bass, for as long as it is.
            #expect(plan.warnings.allSatisfy { $0.hasPrefix("Neither") })
            #expect(plan.moves(at: 0).fader == 0 && plan.moves(at: beats) == .init(fader: 1))
        }
        #expect(MixStyle.eqSwap.plan(beats: beats)!.warnings.isEmpty)
    }

    /// The examples that agents learn from.
    @Test func examplesInTheSkillWork() throws {
        struct Example: Decodable { let beats: Double, handover: Double, moves: [TransitionPlan.Move], loops: [[Double]]? }
        let file = URL(filePath: #filePath).appending(path: "../../../../.claude/skills/dj-mix/custom-transitions.md").standardized
        let blocks = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "```json").dropFirst()
        #expect(blocks.count == 5)
        for block in blocks {
            let json = block.components(separatedBy: "```")[0]
            let example = try JSONDecoder().decode(Example.self, from: Data(json.utf8))
            let plan = TransitionPlan(beats: example.beats, handover: example.handover, moves: example.moves, loops: example.loops ?? [])
            try plan.validate()
            #expect(plan.warnings == [], "\(plan.warnings) \(json)")
        }
    }

    @Test func refusesPlansItCannotPerformAndWarnsAboutRiskyOnes() async throws {
        let id = try await track(bpm: 120)
        let fader = TransitionPlan.Move(control: "fader", points: [[0, 0], [16, 1]])
        func plan(_ moves: [TransitionPlan.Move], beats: Double = 16, handover: Double = 8, loops: [[Double]] = []) -> TransitionPlan {
            TransitionPlan(beats: beats, handover: handover, moves: moves, loops: loops)
        }
        for bad in [
            plan([]), plan([fader, fader]), plan([fader], beats: 200), plan([fader], handover: 7), plan([fader], handover: 20),
            plan([fader, .init(control: "old.volume", points: [[0, 1]])]), plan([fader, .init(control: "new.low", points: [[0, 1]])]),
            plan([fader, .init(control: "new.low", points: [[4, 0], [2, 0]])]), plan([fader, .init(control: "new.low", points: [[4]])]),
            plan([fader, .init(control: "new.low", points: [])]), plan([fader, .init(control: "tempo", points: [[0, .nan]])]),
            plan([fader, .init(control: "old.echo", points: [[0, 0]]), .init(control: "old.reverb", points: [[0, 0]])]),
            plan([fader], loops: [[0, 3]]), plan([fader], loops: [[16, 4]]),
        ] {
            #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: id, style: .custom, plan: bad)) }
        }
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: id, style: .custom)) }
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: id, style: .filter, plan: plan([fader]))) }
        #expect(mixer.queue.isEmpty)

        let both = plan([.init(control: "fader", points: [[0, 0.5]])]).warnings
        #expect(both.contains { $0.contains("bass in") } && both.contains { $0.hasPrefix("fader jumps") })
        let silent = ["vocals", "drums", "bass", "other"].map { TransitionPlan.Move(control: "old.\($0)", points: [[0, 0]]) }
        #expect(plan(silent + [.init(control: "fader", points: [[0, 0], [15, 0], [16, 1]])]).warnings.contains { $0.contains("heard") })
    }

    @Test func performsACustomPlan() async throws {
        let first = try await track(bpm: 120), second = try await track(bpm: 126)
        dj.perform(.setEffectAmount(.a, 0.8))
        let plan = TransitionPlan(beats: 16, handover: 8, moves: [
            .init(control: "fader", points: [[0, 0], [4, 0.5], [12, 0.5], [16, 1]]),
            .init(control: "new.low", points: [[0, -1], [8, -1], [8, 0]]),
            .init(control: "old.high", points: [[0, 0], [8, -0.8]]),
            .init(control: "old.echo", points: [[8, 0], [12, 0.4]]),
        ], loops: [[4, 2], [8, 0]])
        try mixer.add(MixStep(trackID: first, entryAt: 0))
        try mixer.add(MixStep(trackID: second, style: .custom, leaveAt: 8, landAt: 240 / 126.0 * 2, plan: plan))
        try await run(upTo: 12) { (mixer.progress?.beat ?? 0) >= 6 }
        #expect(mixer.progress?.style == .custom && mixer.progress?.handover == 8)
        #expect(abs(dj.position(.b) - 6 * 60 / 126.0) < 0.1)
        #expect(dj.deck(.a).loop != nil && dj.deck(.a).loopBeats == 2 && dj.crossfader == 0)
        #expect(dj.deck(.b).eq[.low] == -1 && abs(dj.deck(.a).eq[.high]! + 0.6) < 0.05)
        try await run(upTo: 5) { (mixer.progress?.beat ?? 0) >= 12 }
        #expect(dj.deck(.a).loop == nil && dj.deck(.b).eq[.low] == 0)
        #expect(dj.deck(.a).effects == [.echo] && abs(dj.deck(.a).effectAmount - 0.4) < 0.001)
        try await run(upTo: 5) { !mixer.isInTransition }
        #expect(dj.deck(.a).effects.isEmpty && dj.deck(.a).effectAmount == 0.8 && dj.deck(.a).loopBeats == 4)
        #expect(dj.crossfader == 1 && !dj.deck(.a).isPlaying && dj.deck(.b).isPlaying)
        // Replays keep the curves.
        let saved = try JSONDecoder().decode(AutoMixer.SavedMix.self, from: JSONEncoder().encode(mixer.history[0]))
        #expect(saved.steps.last?.plan == plan)
    }

    @Test func stemStylesFallBackWithoutStems() async throws {
        let first = try await track(bpm: 120), second = try await track(bpm: 120)
        try mixer.add(MixStep(trackID: first, entryAt: 0))
        try mixer.add(MixStep(trackID: second, style: .drumSwap, beats: 8, leaveAt: 8, landAt: 4))
        try await run(upTo: 5) { mixer.next != nil }
        #expect(mixer.next?.style == .bassSwap && mixer.next?.lacksStems == true)
        try await run(upTo: 15) { mixer.played.count == 2 && !mixer.isInTransition }
        #expect(dj.deck(.b).isPlaying)
    }

    @Test func agentsCheckAndQueueCustomTransitions() async throws {
        let first = try await track(bpm: 120, seconds: 40), second = try await track(bpm: 126, seconds: 40)
        let server = AgentServer(dj: dj)
        var args = AgentRequest.Arguments()
        (args.style, args.beats) = ("chop", 32)
        let curves = await server.handle(AgentRequest(tool: "get_transition_curves", arguments: args))
        #expect(!curves.isError && curves.text.contains(#""control":"fader""#))
        args.style = "bass_swap"
        #expect(await server.handle(AgentRequest(tool: "get_transition_curves", arguments: args)).isError)

        (args.track_id, args.from_track_id, args.leave_at, args.land_at) = (second, first, 16, 15.2)
        let check = await server.handle(AgentRequest(tool: "check_transition", arguments: args))
        #expect(check.text.contains(#""leave_at":16,"#) && check.text.contains(#""start_at":8,"#), "\(check.text)")
        #expect(check.text.contains(#""tempo_change_percent":5,"#) && check.text.contains(#""timeline":[{"#))
        args.leave_at = 38
        #expect(await server.handle(AgentRequest(tool: "check_transition", arguments: args)).text.contains("old track ends"))

        (args.style, args.leave_at) = ("custom", 16)
        #expect(await server.handle(AgentRequest(tool: "queue_track", arguments: args)).isError)
        args.handover = 16
        args.moves = [.init(control: "fader", points: [[0, 0.5], [32, 1]])]
        let queued = await server.handle(AgentRequest(tool: "queue_track", arguments: args))
        #expect(queued.text.contains(#""style":"custom""#) && queued.text.contains("Both tracks have their bass in"))
        args.style = "drum_swap"
        (args.handover, args.moves) = (nil, nil)
        #expect(await server.handle(AgentRequest(tool: "queue_track", arguments: args)).text.contains("needs Stems"))
        #expect(await server.handle(AgentRequest(tool: "get_track", arguments: args)).text.contains(#""bar_seconds":1.905"#))
    }

    @Test func loopRollShrinksTheLoopAndDropsOnTheBeat() async throws {
        let first = try await track(bpm: 120, firstBeat: 0), second = try await track(bpm: 120, firstBeat: 0)
        try mixer.add(MixStep(trackID: first))
        try mixer.add(MixStep(trackID: second, style: .loopRoll, beats: 16, startAt: 4))
        var loops: [Double] = [], entry = 0.0
        try await run(upTo: 30) {
            if mixer.isInTransition {
                #expect(dj.crossfader == -1)
                if dj.deck(.a).loop != nil, loops.last != dj.deck(.a).loopBeats { loops.append(dj.deck(.a).loopBeats) }
                entry = dj.position(.b)
            }
            return mixer.played.count == 2 && !mixer.isInTransition
        }
        #expect(loops == [4, 2, 1, 0.5])
        #expect(entry > 7.8 && entry < 8) // sixteen beats, switched just in time for the seventeenth
        #expect(dj.crossfader == 1)
    }

    @Test(arguments: [(MixStyle.tempoRide, 120.0, 140.0), (.tempoRide, 140, 118), (.loopRoll, 120, 128)])
    func takesOverAtTheNewTempoOnAPhrase(style: MixStyle, from: Double, to: Double) async throws {
        let first = try await track(bpm: from), second = try await track(bpm: to, firstBeat: 0.3)
        try mixer.add(MixStep(trackID: first))
        try mixer.add(MixStep(trackID: second, style: style, beats: 16, startAt: 4))
        try await run(upTo: 10) { mixer.isInTransition }
        #expect(abs(dj.currentBPM(.b)! - from) < 0.5)
        let handover = 16 * style.handover
        var landing: Double?, bpm = 0.0, worst = 0.0, apart = 0.0
        try await run(upTo: 15) {
            guard let progress = mixer.progress else { return true }
            let now = dj.currentBPM(.a)!
            if bpm > 0 { worst = max(worst, abs(now - bpm)) }
            bpm = now
            if style == .tempoRide {
                #expect(dj.deck(.a).loop == nil && dj.deck(.a).isPlaying)
                if progress.beat > 1, let error = dj.beatError(
                    .b, position: dj.position(.b), otherPosition: dj.position(.a)) { apart = max(apart, abs(error)) }
            }
            if progress.beat < handover - 0.3 { landing = dj.position(.b) + (handover - progress.beat) * 60 / to }
            return false
        }
        #expect(abs(bpm - to) < 0.05 && abs(dj.currentBPM(.b)! - to) < 0.05)
        #expect(worst < 0.5) // glides
        #expect(apart < 0.012)
        let beat = (try #require(landing) - 0.3) * to / 60
        #expect(abs(beat - (beat / 16).rounded() * 16) < 0.2) // read up to one 50 ms tick late
        #expect(dj.crossfader == 1 && dj.deck(.b).eq.values.allSatisfy { $0 == 0 })
        try await run(upTo: 2)
        #expect(abs(dj.currentBPM(.b)! - to) < 0.001)
    }

    @Test(arguments: [135.0, 145]) // within and beyond what a blend allows
    func autoRidesModerateTempoJumps(next: Double) async throws {
        for bpm in [119.4, next] { try mixer.add(MixStep(trackID: try await track(bpm: bpm), beats: 8, playSeconds: 15)) }
        try await run(upTo: 5) { mixer.queue.count == 1 && mixer.nextStart != nil }
        #expect(mixer.nextStyle == .tempoRide)
        let far = try await track(bpm: 200)
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: far, style: .tempoRide)) }
    }

    @Test func echoStartsTheNextTrackOnTheOldBeat() async throws {
        let first = try await track(bpm: 120, firstBeat: 0), second = try await track(bpm: 90, firstBeat: 1)
        try mixer.add(MixStep(trackID: first))
        try mixer.add(MixStep(trackID: second, style: .echo, beats: 8, startAt: 4))
        try await run(upTo: 7) { mixer.isInTransition }
        #expect(dj.deck(.a).effects == [.echo] && !dj.deck(.b).isPlaying)
        try await run(upTo: 7) { dj.deck(.b).isPlaying }
        // The old track, stopped one 50 ms step ago, would reach 8 s when the new one reaches its first bar.
        #expect(abs((dj.position(.a) + 0.05 - 8) - (dj.position(.b) - 1)) < 0.01)
        #expect(dj.deck(.b).tempo == 0)
    }

    @Test func distantKeysShortenOverlapOnlyInAuto() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = try LibraryStore(path: path)
        var a = try #require(library.track(try await track(bpm: 120)))
        var b = try #require(library.track(try await track(bpm: 120)))
        a.key = MusicalKey(rawValue: 0)
        b.key = MusicalKey(rawValue: 6)
        let saved = try store.insert([a, b])
        let controller = DJController(engine: engine, library: try Library(path: path))
        let auto = controller.autoMixer
        try auto.add(MixStep(trackID: saved[0].id))
        controller.refresh()
        await controller.waitForLoad(.a)
        controller.refresh()
        for style in [MixStyle.auto, .bassSwap] {
            try auto.add(MixStep(trackID: saved[1].id, style: style))
            controller.refresh()
            await controller.waitForLoad(.b)
            controller.refresh()
            #expect(auto.nextStyle == .bassSwap)
            #expect(auto.nextBeats == (style == .auto ? 16 : 32))
            try auto.clearQueue()
        }
    }

    @Test func autoVariesStylesAndPlaysForTheWantedTime() async throws {
        var ids: [Track.ID] = []
        for bpm in [120.0, 122, 124, 90] { ids.append(try await track(bpm: bpm)) }
        for id in ids { try mixer.add(MixStep(trackID: id, beats: 8, playSeconds: 15)) }
        var styles: [MixStyle] = []
        try await run(upTo: 90) {
            if let style = mixer.progress?.style, styles.last != style { styles.append(style) }
            return mixer.played.count == 4 && !mixer.isInTransition
        }
        #expect(styles == [.bassSwap, .filter, .echo])
    }

    @Test func accentsFollowPhrasesEvenOnTheLastTrack() async throws {
        let id = try await track(bpm: 120, firstBeat: 0.3, seconds: 182)
        dj.perform(.setEffectAmount(.a, 0.65))
        mixer.accents = [.flanger, .filter, .reverse, .echo, .phaser, .pingPong]
        try mixer.add(MixStep(trackID: id, entryAt: 0.3))
        try await run(upTo: 1) { mixer.queue.isEmpty }
        func at(_ seconds: Double) async throws {
            dj.perform(.seek(.a, seconds))
            try await run(upTo: 0.15)
        }
        try await at(12.3)
        try await at(14.3)
        #expect(dj.deck(.a).effects == [.flanger] && dj.deck(.a).effectAmount == 0.38)
        try await at(16.3)
        #expect(dj.deck(.a).effects.isEmpty && dj.deck(.a).effectAmount == 0.65)
        try await at(28.3)
        try await at(30.3)
        #expect(dj.deck(.a).filter == 0 && dj.deck(.a).effects.isEmpty)
        try await at(44.3)
        try await at(47.3)
        #expect(dj.deck(.a).filter > 0.25)
        try await at(48.3)
        #expect(dj.deck(.a).filter == 0)
        try await at(79.5)
        try await run(upTo: 0.4)
        #expect(dj.deck(.a).isReversing)
        try await run(upTo: 0.5)
        #expect(!dj.deck(.a).isReversing)
        try await at(111.3)
        #expect(dj.deck(.a).effects == [.echo])
        try await at(112.3)
        #expect(dj.deck(.a).effects.isEmpty && dj.deck(.a).effectAmount == 0.65)
        for (start, effect) in [(140.3, Effect.phaser), (172.3, .pingPong)] {
            try await at(start)
            try await at(start + 2)
            #expect(dj.deck(.a).effects == [effect])
            try await at(start + 4)
            #expect(dj.deck(.a).effects.isEmpty && dj.deck(.a).effectAmount == 0.65)
        }
    }

    @Test func accentsUseReverbBrakeAndStutter() async throws {
        let id = try await track(bpm: 120, firstBeat: 0.3, seconds: 100)
        dj.perform(.setEffectAmount(.a, 0.65))
        mixer.accents = [.reverb, .brake, .stutter]
        try mixer.add(MixStep(trackID: id, entryAt: 0.3))
        try await run(upTo: 1) { mixer.queue.isEmpty }
        func at(_ seconds: Double, for time: Double) async throws {
            dj.perform(.seek(.a, seconds))
            try await run(upTo: time)
        }
        try await at(14.3, for: 1.5)
        #expect(dj.deck(.a).effects == [.reverb] && abs(dj.deck(.a).effectAmount - 0.45) < 0.001)
        try await run(upTo: 0.7)
        #expect(dj.deck(.a).effects.isEmpty && dj.deck(.a).effectAmount == 0.65)
        try await at(47.7, for: 0.4)
        #expect(dj.deck(.a).isBraking)
        try await run(upTo: 0.6)
        #expect(!dj.deck(.a).isBraking)
        try await at(79.7, for: 0.4)
        #expect(dj.deck(.a).slipPad == .stutter)
        try await run(upTo: 0.2) { dj.deck(.a).slipPad == nil }
        #expect(dj.deck(.a).slipPad == nil && dj.position(.a) <= 80.31) // off before the kick
    }

    @Test func agentsPlanEffectsAndSeeWhatBecameOfThem() async throws {
        let id = try await track(bpm: 120, firstBeat: 0.3, seconds: 60), server = AgentServer(dj: dj)
        var args = AgentRequest.Arguments()
        (args.track_id, args.entry_at) = (id, 2.3)
        func refused(_ effects: [AgentRequest.Effect]) async -> Bool {
            args.effects = effects
            return await server.handle(AgentRequest(tool: "queue_track", arguments: args)).isError
        }
        #expect(await refused([.init(effect: "wobble", into: 10)]))
        #expect(await refused([.init(effect: "stutter", into: 10, amount: 0.5)]))
        #expect(await refused([.init(effect: "brake", into: 10, beats: 4)]))
        #expect(await refused([.init(effect: "echo", into: 10), .init(effect: "phaser", into: 11)]))
        #expect(await refused([.init(effect: "echo", into: 70)]))
        dj.setAutoEffects(false)
        #expect(await refused([.init(effect: "echo", into: 10)]))
        dj.setAutoEffects(true)
        #expect(await refused([.init(effect: "reverb", into: 2.3, beats: 8)])) // starts before the track
        // The reverb would start at 0.3 s, before the track comes in. 8.2 s moves to the bar line at 8.3 s.
        #expect(await !refused([.init(effect: "reverb", into: 4.3, beats: 8), .init(effect: "flanger", into: 8.2, beats: 4, amount: 0.8)]))
        try await run(upTo: 1) { mixer.queue.isEmpty }
        try await run(upTo: 20) { dj.position(.a) >= 7.3 }
        #expect(dj.deck(.a).effects == [.flanger] && abs(dj.deck(.a).effectAmount - 0.8) < 0.1)
        #expect(mixer.effects.map(\.status) == [.skipped, .playing] && !mixer.choosesEffects)
        try await run(upTo: 2) { dj.position(.a) >= 8.4 }
        #expect(dj.deck(.a).effects.isEmpty && mixer.effects[1].status == .done)

        // Now at 8.4 s: two beats of echo reach the bar line at 10.3 s.
        var now = AgentRequest.Arguments()
        now.effect = "echo"
        let reply = await server.handle(AgentRequest(tool: "play_effect", arguments: now))
        #expect(reply.text.contains(#""beats":2,"effect":"echo","into":10.3,"status":"planned""#), "\(reply.text)")
        #expect(await server.handle(AgentRequest(tool: "play_effect", arguments: now)).isError) // the same moment
        now.into = 9
        #expect(await server.handle(AgentRequest(tool: "play_effect", arguments: now)).isError) // too close
        try await run(upTo: 3) { dj.position(.a) >= 10 }
        #expect(dj.deck(.a).effects == [.echo])
        // The app adds nothing of its own at 16.3 s.
        try await run(upTo: 9) { dj.position(.a) >= 10.4 && !dj.deck(.a).effects.isEmpty }
        #expect(dj.deck(.a).effects.isEmpty && dj.position(.a) > 18)
    }

    @Test func agentsChangeTheQueueWhileItPlays() async throws {
        let a = try await track(bpm: 120, seconds: 60), b = try await track(bpm: 120), c = try await track(bpm: 122)
        let d = try await track(bpm: 90), server = AgentServer(dj: dj)
        func ask(_ tool: String, _ id: Int?, _ track: Track.ID? = nil, _ change: (inout AgentRequest.Arguments) -> Void = { _ in }) async -> AgentReply {
            var args = AgentRequest.Arguments()
            (args.queue_id, args.track_id) = (id, track)
            change(&args)
            return await server.handle(AgentRequest(tool: tool, arguments: args))
        }
        try mixer.add(MixStep(trackID: a, entryAt: 0))
        let next = try mixer.add(MixStep(trackID: b, startAt: 40)).id
        let last = try mixer.add(MixStep(trackID: c, style: .bassSwap)).id
        try await run(upTo: 3) { mixer.nextStart != nil }
        #expect(await ask("get_state", nil).text.contains(#""queue_id":\#(next)"#))

        // Same track, new plan.
        #expect(await !ask("change_queued", next, b) { ($0.style, $0.start_at) = ("cut", 30) }.isError)
        try await run(upTo: 1) { mixer.nextStart != nil }
        #expect(mixer.nextStyle == .cut && mixer.nextStart == 30 && mixer.queue.map(\.id) == [next, last])
        // The one after it could not follow 90 BPM with a bass swap.
        #expect(await ask("change_queued", next, d).text.contains("no longer fit"))
        #expect(await ask("change_queued", 999, c).isError)
        #expect(await ask("remove_queued", nil).isError)
        #expect(mixer.queue.map(\.trackID) == [b, c])
        // Another track, loaded in time.
        #expect(await !ask("remove_queued", last).isError)
        #expect(await !ask("change_queued", next, d) { ($0.style, $0.start_at) = ("cut", 20) }.isError)
        try await run(upTo: 2) { mixer.nextStart != nil }
        #expect(mixer.nextStart.map { abs($0 - 20) < 0.01 } == true)
        dj.perform(.seek(.a, 12))
        #expect(await ask("change_queued", next, c).text.contains("Too late"))
        #expect(await !ask("change_queued", next, d) { ($0.style, $0.start_at) = ("cut", 18) }.isError)
        try await run(upTo: 8) { mixer.played.count == 2 }
        #expect(mixer.played == [a, d] && mixer.lastProblem == nil)
    }

    @Test func marksTracksTheAudienceHeard() async throws {
        let first = try await track(bpm: 120, seconds: 40), second = try await track(bpm: 120, seconds: 40)
        for (deck, id) in [(DeckID.a, first), (.b, second)] {
            dj.send(.load(deck, try #require(library.track(id)).url))
            await dj.waitForLoad(deck)
        }
        dj.send(.setCrossfader(-1)) // B plays unheard
        for deck in DeckID.allCases { dj.send(.play(deck)) }
        try await run(upTo: 5)
        dj.send(.seek(.a, 20))
        try await run(upTo: 3)
        #expect(dj.playedTracks.isEmpty)
        try await run(upTo: 3)
        #expect(dj.playedTracks == [first])
        dj.forgetPlayed([first])
        try await run(upTo: 1)
        #expect(dj.playedTracks.isEmpty)
        dj.send(.setCrossfader(1))
        try await run(upTo: 11)
        #expect(dj.playedTracks == [second])
        let reply = await AgentServer(dj: dj).handle(AgentRequest(tool: "get_state", arguments: .init()))
        #expect(reply.text.contains(#""played_track_ids":[\#(second)]"#))
    }

    @Test func takeoverLetsGoOfTheStutter() async throws {
        mixer.accents = [.stutter]
        try mixer.add(MixStep(trackID: try await track(bpm: 120)))
        try await run(upTo: 1) { mixer.queue.isEmpty }
        dj.perform(.seek(.a, 15.4))
        try await run(upTo: 0.3)
        #expect(dj.deck(.a).slipPad == .stutter)
        dj.send(.setCrossfader(-0.9))
        #expect(mixer.control == .user && dj.deck(.a).slipPad == nil)
    }

    @Test func accentRoundsUseEverythingOnceInVaryingOrder() {
        var last: Accent?, openers: Set<Accent> = []
        for _ in 0..<200 {
            let round = Accent.round(after: last)
            #expect(round.count == 9 && Set(round) == Set(Accent.allCases))
            let all = (last.map { [$0] } ?? []) + round
            #expect(zip(all, all.dropFirst()).allSatisfy { $0 != $1 && !($0.isSweep && $1.isSweep) })
            openers.insert(round[0])
            last = round.last
        }
        #expect(openers.count > 4)
    }

    @Test func takeoverFreezesAnAccent() async throws {
        mixer.accents = [.flanger]
        try mixer.add(MixStep(trackID: try await track(bpm: 120)))
        try await run(upTo: 1) { mixer.queue.isEmpty }
        dj.perform(.seek(.a, 12))
        try await run(upTo: 0.5)
        #expect(dj.deck(.a).effects == [.flanger])
        dj.send(.setEffectAmount(.a, 0.75))
        try await run(upTo: 1)
        #expect(mixer.control == .user && dj.deck(.a).effectAmount == 0.75)
        mixer.handBack()
        #expect(dj.deck(.a).effects.isEmpty && dj.deck(.a).effectAmount == 0.75)
    }

    @Test func handBackReleasesLatchedReverseOnBothDecks() async throws {
        for _ in 0..<3 { try mixer.add(MixStep(trackID: try await track(bpm: 120), startAt: 4)) }
        try await run(upTo: 10) { mixer.isInTransition }
        try await run(upTo: 2)
        for deck in DeckID.allCases { dj.send(.setReverse(deck, true)) }
        try await run(upTo: 0.25)
        #expect(mixer.control == .user && dj.deck(.a).isReversing && dj.deck(.b).isReversing)
        mixer.handBack()
        try await run(upTo: 0.25)
        #expect(mixer.control == .mixing && !engine.isReversing(.a) && !engine.isReversing(.b))
    }

    @Test func touchingAControlTakesOver() async throws {
        let ids = [try await track(bpm: 120), try await track(bpm: 120), try await track(bpm: 120)]
        for id in ids { try mixer.add(MixStep(trackID: id, beats: 16, startAt: id == ids[1] ? 4 : nil)) }
        try await run(upTo: 20) { mixer.isInTransition }
        try await run(upTo: 1)
        dj.send(.setMainVolume(0.9))
        #expect(mixer.control == .mixing) // not part of the mix
        dj.send(.setCrossfader(0.3))
        #expect(mixer.control == .user)
        try await run(upTo: 2)
        #expect(dj.crossfader == 0.3 && dj.deck(.a).isPlaying && dj.deck(.b).isPlaying)
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: ids[0])) }
        #expect(throws: AutoMixer.Problem.self) { try mixer.stop() }
        mixer.handBack()
        try await run(upTo: 60) { mixer.control == .idle }
        #expect(mixer.played == ids)
    }

    @Test func controllerTakesOverOnPurposeOnly() async throws {
        let mapping = DJ2GO2(dj: dj)
        mapping.handle(MIDIMessage(0xBF, 0x08, 64))
        let first = try await track(bpm: 120), second = try await track(bpm: 120)
        try mixer.add(MixStep(trackID: first))
        try mixer.add(MixStep(trackID: second))
        try await run(upTo: 1)
        mapping.handle(MIDIMessage(0xBF, 0x08, 65)) // jitter
        #expect(mixer.control == .mixing)
        for value in UInt8(66)...72 { mapping.handle(MIDIMessage(0xBF, 0x08, value)) }
        #expect(mixer.control == .user)
    }

    @Test func refusesImpossiblePlansAndSkipsMissingFiles() async throws {
        let slow = try await track(bpm: 90), fast = try await track(bpm: 124), double = try await track(bpm: 180)
        try mixer.add(MixStep(trackID: slow))
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: fast, style: .blend)) }
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: 999)) }
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: double, beats: 1000)) }
        #expect(throws: AutoMixer.Problem.self) { try mixer.add(MixStep(trackID: double, playSeconds: 1)) }
        try FileManager.default.removeItem(at: library.track(double)!.url)
        try mixer.add(MixStep(trackID: double))
        try mixer.add(MixStep(trackID: fast, style: .cut, startAt: 3))
        try await run(upTo: 10) { mixer.played.count == 2 }
        #expect(mixer.played == [slow, fast])
        #expect(mixer.lastProblem != nil)
    }

    @Test func harmonicSearchFiltersBeforeLimiting() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = try LibraryStore(path: path)
        let keys: [Int?] = [0, nil, 6, 21, 7]
        let saved = try store.insert(keys.enumerated().map { index, key in
            var track = Track(url: URL(filePath: "/test/\(index)"), title: "Test", artist: "", album: "",
                              duration: 60, bpm: 120 + Double(index), bpmSource: .manual, isAnalyzed: true)
            track.key = key.flatMap(MusicalKey.init(rawValue:))
            return track
        })
        let server = AgentServer(dj: DJController(engine: engine, library: try Library(path: path)))
        var args = AgentRequest.Arguments()
        args.compatible_with = saved[0].id
        args.limit = 1
        let request = AgentRequest(tool: "search_library", arguments: args)
        let reply = await server.handle(try JSONDecoder().decode(AgentRequest.self, from: JSONEncoder().encode(request)))
        #expect(reply.text.contains(#""total":2"#) && reply.text.contains(#""camelot":"8A""#))
        args.min_bpm = 124
        let filtered = await server.handle(AgentRequest(tool: "search_library", arguments: args))
        #expect(filtered.text.contains(#""total":1"#) && filtered.text.contains(#""camelot":"9B""#))
        for id in [saved[1].id, 999] {
            args.compatible_with = id
            #expect(await server.handle(AgentRequest(tool: "search_library", arguments: args)).isError)
        }
    }

    @Test func agentsTalkOverTheSocket() async throws {
        let id = try await track(bpm: 120)
        let path = NSTemporaryDirectory() + "dj\(UInt32.random(in: 0...999_999)).sock"
        defer { unlink(path) }
        let server = AgentServer(dj: dj)
        try server.start(path: path)
        #expect(throws: POSIXError.self) { try AgentServer(dj: dj).start(path: path) } // taken
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)

        func ask(_ tool: String, _ change: (inout AgentRequest.Arguments) -> Void = { _ in }) async throws -> AgentReply {
            var arguments = AgentRequest.Arguments()
            change(&arguments)
            let data = try JSONEncoder().encode(AgentRequest(tool: tool, arguments: arguments))
            return try JSONDecoder().decode(
                AgentReply.self, from: await Task.detached { try LocalSocket.request(data, path: path) }.value)
        }
        #expect(try await ask("search_library") { $0.min_bpm = 119 }.text.contains(#""track_id":\#(id)"#))
        #expect(try await ask("search_library") { $0.min_bpm = 121 }.text.contains(#""total":0"#))
        let energy = try #require(library.track(id)?.energy)
        let match = try await ask("search_library") { $0.min_energy = energy; $0.max_energy = energy }
        #expect(match.text.contains(#""energy":\#(energy)"#))
        let invalid = try await ask("search_library") { $0.min_energy = 11 }
        #expect(invalid.isError)
        let details = try await ask("get_track") { $0.track_id = id }
        #expect(details.text.contains(#""sections":[{"#) && details.text.contains(#""kind":"main""#) && details.text.contains(#""highlights":[{"#))
        #expect(details.text.contains("phrase_start"))
        #expect(try await ask("queue_track") { $0.track_id = 12_345 }.isError)
        #expect(try await ask("queue_track") { $0.track_id = id }.text.contains(#""control":"agent""#))
        try await run(upTo: 1)
        #expect(dj.deck(.a).isPlaying)
        dj.send(.pause(.a))
        #expect(try await ask("stop_music").isError)
        #expect(try await ask("wait") { $0.seconds = 0.1 }.text.contains(#""control":"user""#))
    }
}
