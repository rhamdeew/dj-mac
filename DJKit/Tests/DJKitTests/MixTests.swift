import AVFoundation
import Foundation
import Testing
@testable import DJAudio
@testable import DJCore
import DJLibrary

@MainActor
struct MixTests {
    let engine: MixEngine
    let dj: DJController

    init() throws {
        engine = try MixEngine(offline: true)
        dj = try DJController(engine: engine, library: Library(path: ":memory:"))
    }

    private func sine(_ frequency: Double, seconds: Double = 4, rate: Double = 44_100, level: Float = 0.25) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let count = Int(seconds * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<count {
            buffer.floatChannelData![0][i] = level * Float(sin(2 * .pi * frequency * Double(i) / rate))
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        ])
        try file.write(from: buffer)
        return url
    }

    private func load(_ deck: DeckID, _ url: URL) async throws {
        dj.send(.load(deck, url))
        await dj.waitForLoad(deck)
        try FileManager.default.removeItem(at: url)
        #expect(dj.deck(deck).error == nil)
    }

    private func rms(_ x: some Collection<Float>) -> Float {
        (x.reduce(0) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
    }

    private func frequency(_ x: ArraySlice<Float>) -> Double {
        let crossings = zip(x, x.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        return Double(crossings) * MixEngine.sampleRate / Double(x.count)
    }

    @Test func recordingCapturesMasterWithoutCueOrSpeakerVolume() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try await load(.a, sine(440))
        try await load(.b, sine(2000))
        dj.send(.setCrossfader(-1))
        dj.send(.setMainVolume(0))
        dj.send(.setHeadphoneCue(.b, true))
        dj.send(.setHeadphoneMix(0))
        dj.send(.play(.b))
        _ = try engine.renderOffline(frames: 8192)
        dj.startRecording(to: url)
        #expect(dj.recordingURL == url)
        _ = try engine.renderOffline(frames: 11_025)
        dj.send(.play(.a))
        let muted = try engine.renderOffline(frames: 44_100)
        #expect(rms(muted) < 0.0001)
        dj.refresh()
        #expect(dj.recordedSeconds == 1)
        dj.stopRecording()
        #expect(dj.recordingError == nil && dj.recordingURL == nil)
        let file = try AVAudioFile(forReading: url)
        #expect(file.length == 55_125 && file.fileFormat.channelCount == 2)
        #expect(file.fileFormat.streamDescription.pointee.mBitsPerChannel == 24)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 55_125))
        try file.read(into: buffer)
        for channel in 0..<2 {
            let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![channel], count: Int(buffer.frameLength)))
            #expect(rms(samples.prefix(10_000)) < 0.0001)
            #expect(abs(frequency(samples.suffix(22_050)) - 440) < 5)
        }
    }

    @Test func recordingFlushesPartialBlocksAndResetsBetweenTakes() throws {
        for frames in [12_345, 513] {
            let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            try engine.startRecording(to: url)
            #expect(throws: MixRecorder.Problem.self) { try engine.startRecording(to: url) }
            _ = try engine.renderOffline(frames: frames)
            try engine.stopRecording()
            _ = try engine.renderOffline(frames: 512)
            #expect(try AVAudioFile(forReading: url).length == Int64(frames))
        }
    }

    @Test func recordingPreservesMixAcrossRingWrap() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try await load(.a, sine(330, seconds: 9))
        dj.send(.play(.a))
        dj.send(.setEffect(.a, .flanger, true))
        try engine.startRecording(to: url)
        var mix: [Float] = []
        for _ in 0..<4 {
            mix += try engine.renderOffline(frames: 88_200)
            try await Task.sleep(for: .milliseconds(100))
        }
        try engine.stopRecording()
        let file = try AVAudioFile(forReading: url)
        #expect(file.length == Int64(mix.count))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(mix.count)))
        try file.read(into: buffer)
        let recorded = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        let error = zip(mix, recorded).reduce(Float.zero) { max($0, abs($1.0 - $1.1)) }
        #expect(error < 0.00001)
    }

    @Test func silentUntilPlayedThenSilentWhenPaused() async throws {
        try await load(.a, sine(440))
        #expect(try rms(engine.renderOffline(frames: 8192)) == 0)
        dj.send(.play(.a))
        #expect(try rms(engine.renderOffline(frames: 22_050).suffix(8192)) > 0.05)
        dj.send(.pause(.a))
        #expect(try rms(engine.renderOffline(frames: 22_050).suffix(8192)) < 0.0001)
    }

    @Test(arguments: [44_100.0, 48_000.0]) func tempoChangesPitchAndPosition(rate: Double) async throws {
        try await load(.a, sine(1000, rate: rate))
        dj.send(.setKeyLock(.a, false))
        dj.send(.setTempo(.a, 0.05))
        dj.send(.play(.a))
        let out = try engine.renderOffline(frames: 88_200)
        #expect(abs(frequency(out.suffix(44_100)) - 1050) < 3)
        #expect(abs(dj.position(.a) - 2.1) < 0.02)
    }

    @Test func crossfaderIsolatesDecks() async throws {
        try await load(.a, sine(300))
        try await load(.b, sine(2000))
        dj.send(.play(.a))
        dj.send(.play(.b))
        dj.send(.setCrossfader(-1))
        #expect(abs(frequency(try engine.renderOffline(frames: 44_100).suffix(22_050)) - 300) < 5)
        dj.send(.setCrossfader(1))
        #expect(abs(frequency(try engine.renderOffline(frames: 44_100).suffix(22_050)) - 2000) < 5)
    }

    @Test(arguments: [(EQBand.low, 50.0), (.mid, 1000.0), (.high, 12_000.0)])
    func eqCutsItsBand(band: EQBand, frequency: Double) async throws {
        try await load(.a, sine(frequency))
        dj.send(.play(.a))
        let flat = rms(try engine.renderOffline(frames: 22_050).suffix(8192))
        dj.send(.setEQ(.a, band, -1))
        let cut = rms(try engine.renderOffline(frames: 22_050).suffix(8192))
        #expect(cut < flat * 0.05)
    }

    @Test func bassSwapKeepsLowEndThroughTheHandover() async throws {
        try await load(.a, sine(40))
        try await load(.b, sine(80))
        for deck in DeckID.allCases { dj.perform(.play(deck)) }
        var levels: [Float] = []
        for tick in 0...10 {
            // At 120 BPM the last 50 ms tick before the drop can fall at beat 15.95.
            let moves = MixStyle.bassSwap.moves(at: 14.95 + Double(tick) / 10, of: 32, lead: 0.1)
            if tick == 10 { #expect(moves.old.low == -1 && moves.new.low == 0) }
            dj.perform(.setCrossfader(2 * moves.fader - 1))
            for (deck, channel) in [(DeckID.a, moves.old), (.b, moves.new)] {
                dj.perform(.setEQ(deck, .low, channel.low))
                dj.perform(.setEQ(deck, .mid, channel.mid))
                dj.perform(.setEQ(deck, .high, channel.high))
            }
            if tick == 0 { _ = try engine.renderOffline(frames: 4410) }
            levels.append(rms(try engine.renderOffline(frames: 2205)))
        }
        #expect(levels.min()! > 0.75 * levels.first!)
        #expect(levels.max()! < 1.25 * levels.first!)
    }

    @Test func pauseAndSeekDoNotClick() async throws {
        try await load(.a, sine(100))
        dj.send(.play(.a))
        var out = try engine.renderOffline(frames: 10_000)
        dj.send(.seek(.a, 2.0025)) // a different point in the wave cycle
        out += try engine.renderOffline(frames: 10_000)
        #expect(dj.position(.a) > 2)
        dj.send(.pause(.a))
        out += try engine.renderOffline(frames: 10_000)
        let jump = zip(out, out.dropFirst()).map { abs($0 - $1) }.max()!
        #expect(jump < 0.01)
    }

    @Test func stopsAtEndAndReplays() async throws {
        try await load(.a, sine(440, seconds: 0.5))
        dj.send(.play(.a))
        _ = try engine.renderOffline(frames: 44_100)
        dj.refresh()
        #expect(!dj.deck(.a).isPlaying)
        dj.send(.play(.a))
        _ = try engine.renderOffline(frames: 4410)
        #expect(dj.deck(.a).isPlaying)
        #expect(abs(dj.position(.a) - 0.1) < 0.01)
    }

    @Test func limiterPreventsClipping() async throws {
        try await load(.a, sine(200, level: 1))
        try await load(.b, sine(200, level: 1))
        dj.send(.play(.a))
        dj.send(.play(.b))
        let peak = try engine.renderOffline(frames: 44_100).suffix(22_050).map(abs).max()!
        #expect(peak <= 1.0)
    }

    @Test func failedLoadKeepsCurrentTrack() async throws {
        try await load(.a, sine(440))
        dj.send(.load(.a, URL(filePath: "/nonexistent.mp3")))
        await dj.waitForLoad(.a)
        #expect(dj.deck(.a).error != nil)
        #expect(dj.deck(.a).isLoaded)
        #expect(!dj.deck(.a).isLoading)
    }

    @Test(arguments: [0.05, -0.05]) func nudgeShiftsPlayingTrackThenRestoresSpeed(amount: Double) async throws {
        try await load(.a, sine(1000))
        dj.send(.play(.a))
        _ = try engine.renderOffline(frames: 22_050)
        dj.send(.nudge(.a, amount))
        let out = try engine.renderOffline(frames: 44_100)
        #expect(abs(dj.position(.a) - (1.5 + amount)) < 0.002)
        #expect(abs(frequency(out.suffix(8820)) - 1000) < 10)
    }

    @Test func nudgeMovesStoppedTrackSilently() async throws {
        try await load(.a, sine(1000))
        dj.send(.seek(.a, 1))
        _ = try engine.renderOffline(frames: 4410)
        dj.send(.nudge(.a, 0.25))
        #expect(rms(try engine.renderOffline(frames: 4410)) == 0)
        #expect(abs(dj.position(.a) - 1.25) < 0.001)
    }

    @Test func scratchFollowsHandThenPlaybackResumes() async throws {
        try await load(.a, sine(1000))
        dj.send(.play(.a))
        _ = try engine.renderOffline(frames: 44_100)
        dj.send(.scratchBegin(.a))
        let held = try engine.renderOffline(frames: 22_050)
        #expect(rms(held.suffix(4410)) < 0.001)
        #expect(abs(dj.position(.a) - 1) < 0.05)

        // Pull back half a second at normal speed: audible, same pitch, backwards.
        let start = dj.position(.a)
        var out: [Float] = []
        for _ in 0..<50 {
            dj.send(.scratchMove(.a, -0.01))
            out += try engine.renderOffline(frames: 441)
        }
        #expect(abs(frequency(out.suffix(11_025)) - 1000) < 60)
        _ = try engine.renderOffline(frames: 22_050)
        #expect(abs(dj.position(.a) - (start - 0.5)) < 0.005)

        dj.send(.scratchEnd(.a))
        out = try engine.renderOffline(frames: 44_100)
        #expect(dj.deck(.a).isPlaying)
        #expect(abs(frequency(out.suffix(22_050)) - 1000) < 3)
    }

    @Test func scratchStaysInsideTrack() async throws {
        try await load(.a, sine(500, seconds: 1))
        dj.send(.scratchBegin(.a))
        dj.send(.scratchMove(.a, -5))
        _ = try engine.renderOffline(frames: 44_100)
        #expect(dj.position(.a) == 0)
        dj.send(.scratchMove(.a, 50))
        _ = try engine.renderOffline(frames: 44_100)
        dj.send(.scratchEnd(.a))
        _ = try engine.renderOffline(frames: 4410)
        #expect(abs(dj.position(.a) - 1) < 0.001)
        #expect(!dj.deck(.a).isPlaying)
    }

    @Test(arguments: [(1000.0, 0.08, 44_100.0), (1000, -0.08, 48_000), (60, 0.05, 44_100), (60, -0.03, 44_100)])
    func keyLockKeepsPitchAndLevel(pitch: Double, tempo: Double, rate: Double) async throws {
        try await load(.a, sine(pitch, seconds: 6, rate: rate))
        dj.send(.setTempo(.a, tempo))
        dj.send(.play(.a))
        let out = try engine.renderOffline(frames: 4 * 44_100).suffix(3 * 44_100)
        #expect(abs(frequency(out) - pitch) < pitch * 0.005 + 0.5)
        #expect(abs(dj.position(.a) - 4 * (1 + tempo)) < 0.001)
        // Splices must neither drop the level nor click.
        let levels = stride(from: out.startIndex, to: out.endIndex - 2205, by: 2205).map { rms(out[$0..<($0 + 2205)]) }
        #expect(levels.min()! > levels.max()! * 0.85)
        let steepest = 2 * Float.pi * Float(pitch / 44_100) * out.max()!
        #expect(zip(out, out.dropFirst()).map { abs($0 - $1) }.max()! < steepest * 1.3)
    }

    @Test func keyLockKeepsBeatsInTime() async throws {
        // A short 200 Hz blip every half second.
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441_000)!
        buffer.frameLength = 441_000
        for i in 0..<441_000 {
            let t = Double(i % 22_050) / 44_100
            buffer.floatChannelData![0][i] = t < 0.05 ? Float(0.4 * sin(2 * .pi * 200 * t)) : 0
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        try await load(.a, url)
        dj.send(.setTempo(.a, 0.06))
        dj.send(.play(.a))
        let out = try engine.renderOffline(frames: 8 * 44_100)
        for beat in 1..<16 {
            let expected = Int(Double(beat) * 0.5 / 1.06 * 44_100)
            let onset = try #require(out[(expected - 4410)...].firstIndex { abs($0) > 0.03 })
            #expect(abs(onset - expected) < 700, "beat \(beat) off by \((onset - expected) * 1000 / 44_100) ms")
        }
    }

    @Test func togglingKeyLockDoesNotClick() async throws {
        try await load(.a, sine(100))
        dj.send(.setTempo(.a, 0.08))
        dj.send(.play(.a))
        var out = try engine.renderOffline(frames: 20_000)
        for on in [false, true, false] {
            dj.send(.setKeyLock(.a, on))
            out += try engine.renderOffline(frames: 7000)
        }
        #expect(zip(out, out.dropFirst()).map { abs($0 - $1) }.max()! < 0.02)
    }

    @Test func loopDoesNotClick() async throws {
        try await load(.a, sine(100))
        engine.setLoop(1...1.4975, on: .a) // ends at a different point in the wave
        dj.send(.seek(.a, 1))
        dj.send(.play(.a))
        let out = try engine.renderOffline(frames: 3 * 44_100)
        #expect(dj.position(.a) < 1.5)
        #expect(zip(out, out.dropFirst()).map { abs($0 - $1) }.max()! < 0.01)
    }

    @Test func normalSpeedKeepsFullTreble() async throws {
        try await load(.a, sine(15_000))
        dj.send(.setCrossfader(-1))
        dj.send(.play(.a))
        let out = try engine.renderOffline(frames: 88_200)
        #expect(abs(rms(out[8820..<17_640]) - rms(out.suffix(8820))) < 0.0001)
        #expect(abs(rms(out.suffix(8820)) - 0.1768) < 0.002)
    }
}
