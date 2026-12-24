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

    /// A 24-second tone in the library, with a hand-made beat grid.
    private func track(bpm: Double, firstBeat: Double = 0) async throws -> Track.ID {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "\(UUID().uuidString).caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let count = 24 * 44_100
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<count { buffer.floatChannelData![0][i] = 0.3 * sinf(Float(i) * 0.06) }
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

    @Test func playsFiveTracksUnattended() async throws {
        var ids: [Track.ID] = []
        for bpm in [120.0, 124, 122, 90, 60] { ids.append(try await track(bpm: bpm, firstBeat: 0.1)) }
        for (id, style) in zip(ids, [MixStyle.blend, .bassSwap, .filter, .echo, .cut]) {
            try mixer.add(MixStep(trackID: id, style: style, beats: 8))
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
        #expect(time > 80 && time < 120)
        for deck in DeckID.allCases {
            #expect(dj.deck(deck).eq.values.allSatisfy { $0 == 0 } && dj.deck(deck).effects.isEmpty && dj.deck(deck).filter == 0)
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
        try FileManager.default.removeItem(at: library.track(double)!.url)
        try mixer.add(MixStep(trackID: double))
        try mixer.add(MixStep(trackID: fast, style: .cut, startAt: 3))
        try await run(upTo: 10) { mixer.played.count == 2 }
        #expect(mixer.played == [slow, fast])
        #expect(mixer.lastProblem != nil)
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
        #expect(try await ask("get_track") { $0.track_id = id }.text.contains("sections_32_beats"))
        #expect(try await ask("queue_track") { $0.track_id = 12_345 }.isError)
        #expect(try await ask("queue_track") { $0.track_id = id }.text.contains(#""control":"agent""#))
        try await run(upTo: 1)
        #expect(dj.deck(.a).isPlaying)
        dj.send(.pause(.a))
        #expect(try await ask("stop_music").isError)
        #expect(try await ask("wait") { $0.seconds = 0.1 }.text.contains(#""control":"user""#))
    }
}
