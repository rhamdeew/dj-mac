import AVFoundation
import Foundation
import Testing
@testable import DJAudio
@testable import DJCore
@testable import DJLibrary

@MainActor
struct SyncTests {
    let engine: MixEngine
    let library: Library
    let dj: DJController

    init() throws {
        engine = try MixEngine(offline: true)
        library = try Library(path: ":memory:")
        dj = DJController(engine: engine, library: library)
    }

    /// Loads a quiet 20-second file with a hand-made beat grid.
    private func load(_ deck: DeckID, bpm: Double, firstBeat: Double) async throws {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 882_000)!
        buffer.frameLength = 882_000
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        await library.importFiles([url])
        await library.waitForAnalysis()
        let id = try #require(library.track(at: url)).id
        library.setBPM(bpm, for: id)
        library.setFirstBeat(firstBeat, for: id)
        dj.send(.load(deck, url))
        await dj.waitForLoad(deck)
    }

    private func render(_ seconds: Double) throws { _ = try engine.renderOffline(frames: Int(seconds * 44_100)) }

    private func error(_ deck: DeckID) -> Double {
        dj.beatError(deck, position: engine.position(deck), otherPosition: engine.position(deck.other))!
    }

    @Test(arguments: [(124.0, 122.0), (122, 135), (140, 70), (70, 140), (128, 128)])
    func matchesTempoAndBeats(leader: Double, follower: Double) async throws {
        try await load(.a, bpm: leader, firstBeat: 0.1)
        try await load(.b, bpm: follower, firstBeat: 0.37)
        dj.send(.play(.a))
        dj.send(.play(.b))
        try render(1.23)
        dj.send(.setSync(.b, true))
        try render(0.1)
        let ratio = dj.currentBPM(.a)! / dj.currentBPM(.b)!
        #expect([0.5, 1, 2].contains { abs(ratio - $0) < 1e-9 })
        #expect(abs(error(.b)) < 0.0005)
        try render(8)
        #expect(abs(error(.b)) < 0.0005)
        #expect(abs(dj.deck(.b).tempo) <= dj.deck(.b).tempoRange)
    }

    @Test func startsOnTheBeat() async throws {
        try await load(.a, bpm: 120, firstBeat: 0)
        try await load(.b, bpm: 120, firstBeat: 0)
        dj.send(.play(.a))
        try render(3.1)
        dj.send(.setSync(.b, true))
        dj.send(.play(.b))
        try render(0.5)
        #expect(abs(error(.b)) < 0.0005)
        #expect(dj.position(.b) >= 0.5)
    }

    /// Lets the controller tick while audio runs, as in the app.
    private func run(_ seconds: Double) throws {
        for _ in 0..<Int(seconds / 0.05) {
            dj.refresh()
            try render(0.05)
        }
    }

    @Test func fadingOverRestoresNextTracksSpeedAndHandsOverLead() async throws {
        try await load(.a, bpm: 120, firstBeat: 0)
        try await load(.b, bpm: 126, firstBeat: 0.2)
        dj.send(.setCrossfader(-1))
        dj.send(.play(.a))
        try render(1)
        dj.send(.setSync(.b, true))
        dj.send(.play(.b))
        try run(1)
        #expect(dj.syncLeader == .a)
        #expect(abs(dj.currentBPM(.a)! - 120) < 1e-6 && abs(dj.currentBPM(.b)! - 120) < 1e-6)

        dj.send(.setCrossfader(0))
        try run(2)
        #expect(abs(dj.currentBPM(.a)! - 123) < 0.01 && abs(dj.currentBPM(.b)! - 123) < 0.01)

        dj.send(.setCrossfader(1))
        try run(2)
        #expect(dj.syncLeader == .b)
        #expect(abs(dj.deck(.b).tempo) < 1e-9)
        #expect(abs(dj.currentBPM(.a)! - 126) < 1e-6)
        try await Task.sleep(for: .milliseconds(550))
        try run(1)
        #expect(abs(error(.a)) < 0.006)

        // And back again: A returns to its own speed.
        dj.send(.setCrossfader(-1))
        try run(2.5)
        #expect(dj.syncLeader == .a)
        #expect(abs(dj.deck(.a).tempo) < 1e-9)
    }

    @Test func tempoNeverJumps() async throws {
        try await load(.a, bpm: 120, firstBeat: 0)
        try await load(.b, bpm: 126, firstBeat: 0)
        dj.send(.play(.a))
        dj.send(.play(.b))
        dj.send(.setTempo(.a, 0.03))
        dj.send(.setSync(.b, true)) // crossfader in the middle
        try run(1)
        #expect(abs(dj.currentBPM(.a)! - 123.6) < 1e-6)
        dj.send(.setCrossfader(1))
        var last = dj.currentBPM(.a)!
        for _ in 0..<60 {
            try run(0.05)
            #expect(abs(dj.currentBPM(.a)! - last) < 0.2)
            last = dj.currentBPM(.a)!
        }
        #expect(abs(last - 126) < 1e-6)
    }

    @Test func volumeFadersBlendToo() async throws {
        try await load(.a, bpm: 120, firstBeat: 0)
        try await load(.b, bpm: 126, firstBeat: 0)
        dj.send(.setVolume(.b, 0))
        dj.send(.play(.a))
        dj.send(.play(.b))
        dj.send(.setSync(.b, true))
        dj.send(.setVolume(.b, 1))
        dj.send(.setVolume(.a, 0))
        try run(2.5)
        #expect(dj.syncLeader == .b)
        #expect(abs(dj.currentBPM(.b)! - 126) < 1e-6)
    }

    @Test func audibleDeckLeadsWhicheverButtonIsPressed() async throws {
        try await load(.a, bpm: 120, firstBeat: 0)
        try await load(.b, bpm: 126, firstBeat: 0)
        dj.send(.play(.a))
        dj.send(.play(.b))
        dj.send(.setCrossfader(-1))
        dj.send(.setSync(.a, true))
        #expect(dj.syncLeader == .a)
        #expect(dj.deck(.a).tempo == 0)
        dj.send(.setSync(.a, false))
        dj.send(.setCrossfader(1))
        dj.send(.setSync(.a, true))
        #expect(dj.syncLeader == .b)
    }

    @Test func eitherTempoFaderMovesBothDecks() async throws {
        try await load(.a, bpm: 120, firstBeat: 0)
        try await load(.b, bpm: 125, firstBeat: 0)
        dj.send(.setSync(.b, true))
        dj.send(.setTempo(.a, 0.05))
        #expect(abs(dj.currentBPM(.b)! - 126) < 1e-6)
        dj.send(.setTempo(.b, 0.02))
        #expect(abs(dj.currentBPM(.a)! - 127.5) < 1e-6)
        #expect(dj.syncLeader == .a)
        dj.send(.setSync(.b, false))
        dj.send(.setTempo(.a, 0))
        #expect(abs(dj.deck(.b).tempo - 0.02) < 1e-9)
    }

    @Test func realignsAfterSeekButKeepsNudge() async throws {
        try await load(.a, bpm: 120, firstBeat: 0)
        try await load(.b, bpm: 120, firstBeat: 0)
        dj.send(.play(.a))
        dj.send(.play(.b))
        dj.send(.setSync(.b, true))
        try render(1)
        dj.send(.seek(.b, 5.2))
        try render(0.2)
        try await Task.sleep(for: .milliseconds(200))
        dj.refresh()
        try render(0.2)
        #expect(abs(error(.b)) < 0.002)

        dj.send(.nudge(.b, 0.02))
        try render(1)
        try await Task.sleep(for: .milliseconds(550))
        dj.refresh() // adopts the offset
        dj.refresh() // must not undo it
        try render(1)
        #expect(abs(error(.b) + 0.02) < 0.002)
    }

    @Test func loadingANewTrackNeverChangesThePlayingDeck() async throws {
        try await load(.a, bpm: 120, firstBeat: 0)
        try await load(.b, bpm: 125, firstBeat: 0)
        dj.send(.setSync(.b, true))
        dj.send(.play(.b))
        let tempo = dj.deck(.b).tempo
        try await load(.a, bpm: 122, firstBeat: 0)
        try run(0.5)
        #expect(dj.syncLeader == .b)
        #expect(dj.deck(.b).tempo == tempo)
        #expect(abs(dj.currentBPM(.a)! - dj.currentBPM(.b)!) < 1e-6)
    }

    @Test func needsBothBeatGrids() async throws {
        try await load(.a, bpm: 120, firstBeat: 0)
        dj.send(.setSync(.a, true))
        #expect(dj.syncLeader == nil)
    }
}
