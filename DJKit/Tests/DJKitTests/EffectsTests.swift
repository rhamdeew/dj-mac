import AVFoundation
import Foundation
import Testing
@testable import DJAudio
@testable import DJCore
@testable import DJLibrary

@MainActor
struct EffectsTests {
    let engine: MixEngine
    let dj: DJController

    init() throws {
        engine = try MixEngine(offline: true)
        dj = try DJController(engine: engine, library: Library(path: ":memory:"))
        dj.send(.setCrossfader(-1))
    }

    private func play(grid: Bool = false, _ sample: (Double) -> Float) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 176_400)!
        buffer.frameLength = 176_400
        for i in 0..<176_400 { buffer.floatChannelData![0][i] = sample(Double(i) / 44_100) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        if grid {
            await dj.library.importFiles([url])
            await dj.library.waitForAnalysis()
            let id = try #require(dj.library.track(at: url)?.id)
            dj.library.setBPM(120, for: id)
            dj.library.setFirstBeat(0, for: id)
        }
        dj.send(.load(.a, url))
        await dj.waitForLoad(.a)
        dj.send(.play(.a))
    }

    private func sine(_ frequency: Double) -> (Double) -> Float { { Float(0.25 * sin(2 * .pi * frequency * $0)) } }

    /// 50 ms of sound, then silence.
    private let blip: (Double) -> Float = { $0 < 0.05 ? Float(0.4 * sin(2 * .pi * 400 * $0)) : 0 }

    private func render(_ seconds: Double) throws -> [Float] { try engine.renderOffline(frames: Int(seconds * 44_100)) }

    private func rms(_ x: some Collection<Float>) -> Float {
        (x.reduce(0) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
    }

    private func level(_ x: [Float], _ from: Double, _ to: Double) -> Float {
        rms(x[Int(from * 44_100)..<Int(to * 44_100)])
    }

    @Test(arguments: [(-0.7, 5000.0, 60.0), (0.7, 60, 8000)])
    func filterRemovesOneSideOnly(knob: Double, removed: Double, kept: Double) async throws {
        for (frequency, isKept) in [(removed, false), (kept, true)] {
            dj.send(.setFilter(.a, 0))
            try await play(sine(frequency))
            let flat = rms(try render(0.5).suffix(8820))
            dj.send(.setFilter(.a, knob))
            let filtered = rms(try render(1).suffix(8820))
            if isKept { #expect(filtered > flat * 0.7) } else { #expect(filtered < flat * 0.05) }
            dj.send(.setFilter(.a, 0))
            let restored = rms(try render(1).suffix(8820))
            #expect(abs(restored - flat) < flat * 0.01, "\(frequency) Hz: \(flat) became \(restored)")
        }
    }

    @Test func echoRepeatsEveryHalfBeatAndRingsOut() async throws {
        dj.send(.setEffect(.a, .echo, true))
        _ = try render(0.2)
        try await play(blip) // no BPM: 120 is assumed, so half a beat is 0.25 s
        var out = try render(0.4)
        #expect(level(out, 0.15, 0.24) < 0.001)
        #expect(level(out, 0.255, 0.3) > 0.03)
        // Fading the deck away and switching the echo off leaves the tail.
        dj.send(.setCrossfader(1))
        dj.send(.setEffect(.a, .echo, false))
        out = try render(6)
        #expect(level(out, 0.105, 0.15) > 0.01)
        #expect(level(out, 5.5, 5.9) < 0.0001)
    }

    @Test func reverbLeavesATail() async throws {
        dj.send(.setEffectAmount(.a, 1))
        dj.send(.setEffect(.a, .reverb, true))
        _ = try render(0.2)
        try await play(blip)
        #expect(level(try render(1), 0.3, 0.6) > 0.001)
    }

    @Test func flangerSweepsTheSound() async throws {
        try await play(sine(1000))
        _ = try render(0.2)
        dj.send(.setEffectAmount(.a, 1))
        dj.send(.setEffect(.a, .flanger, true))
        let out = try render(3)
        let levels = stride(from: 0.5, to: 2.9, by: 0.05).map { level(out, $0, $0 + 0.05) }
        #expect(levels.max()! > levels.min()! * 2)
        #expect(out.map(abs).max()! < 0.8)
        dj.send(.setEffect(.a, .flanger, false))
        #expect(abs(rms(try render(0.5).suffix(4410)) - 0.177) < 0.005)
    }

    @Test func slipReverseReadsBackwardsAndReturnsOnTime() async throws {
        try await play { time in
            let pulse = (0.65..<0.7).contains(time) || (1.55..<1.6).contains(time)
            return pulse ? Float(0.3 * sin(2 * .pi * 400 * time)) : 0
        }
        _ = try render(1)
        dj.send(.slipReverse(.a, beats: 1)) // no grid, one beat lasts 0.5 seconds
        let out = try render(0.75)
        #expect(level(out, 0.1, 0.25) < 0.001)
        #expect(level(out, 0.31, 0.34) > 0.1)
        #expect(level(out, 0.56, 0.59) > 0.1)
        #expect(abs(dj.position(.a) - 1.75) < 0.001)
    }

    @Test func manualReverseContinuesUntilReleased() async throws {
        try await play(sine(100))
        _ = try render(1.5)
        dj.send(.setReverse(.a, true))
        var out = try render(0.85)
        dj.refresh()
        #expect(dj.deck(.a).isReversing)
        dj.send(.setReverse(.a, false))
        out += try render(0.15)
        dj.refresh()
        #expect(!dj.deck(.a).isReversing)
        #expect(abs(dj.position(.a) - 2.5) < 0.001)
        let jump = zip(out, out.dropFirst()).map { abs($1 - $0) }.max()!
        #expect(jump < 0.02)
        dj.send(.setReverse(.a, true))
        _ = try render(0.1)
        dj.send(.pause(.a))
        _ = try render(0.1)
        #expect(!engine.isReversing(.a))
    }

    @Test func slipRollRepeatsAndRejoinsTheMovingTrack() async throws {
        try await play { time in
            let pulse = (0.50..<0.55).contains(time) || (1.3..<1.35).contains(time)
            return pulse ? Float(0.25 * sin(2 * .pi * 400 * time)) : 0
        }
        _ = try render(0.5)
        dj.send(.setSlipPad(.a, .roll(beats: 0.5)))
        let out = try render(0.75)
        #expect(level(out, 0.26, 0.29) > 0.1 && level(out, 0.51, 0.54) > 0.1)
        #expect(level(out, 0.32, 0.48) < 0.001)
        dj.send(.setSlipPad(.a, nil))
        #expect(level(try render(0.2), 0.06, 0.09) > 0.1)
        #expect(abs(dj.position(.a) - 1.45) < 0.001 && dj.deck(.a).loop == nil)
    }

    @Test func stutterGatesEachEighthAndStopsOnPause() async throws {
        try await play(sine(400))
        _ = try render(0.25)
        dj.send(.setSlipPad(.a, .stutter))
        let out = try render(0.2)
        #expect(level(out, 0.075, 0.095) > 0.1)
        #expect(level(out, 0.112, 0.122) < 0.001)
        dj.send(.pause(.a))
        #expect(dj.deck(.a).slipPad == nil)
    }

    @Test func sliceUsesTheSelectedBeatAndResumesOnRelease() async throws {
        try await play(grid: true) { time in
            (1.5..<1.65).contains(time) ? Float(0.25 * sin(2 * .pi * 400 * time)) : 0
        }
        _ = try render(0.3)
        dj.send(.setSlipPad(.a, .slice(3)))
        let out = try render(0.7)
        #expect(level(out, 0.03, 0.12) > 0.1 && level(out, 0.53, 0.62) > 0.1)
        dj.send(.setSlipPad(.a, nil))
        #expect(level(try render(0.25), 0.05, 0.2) < 0.001)
    }

    @Test func phaserSweepsNotches() async throws {
        try await play(sine(1000))
        dj.send(.setEffectAmount(.a, 1))
        dj.send(.setEffect(.a, .phaser, true))
        let out = try render(2.5)
        let levels = stride(from: 0.05, to: 2.4, by: 0.05).map { level(out, $0, $0 + 0.05) }
        #expect(levels.max()! > 0.15 && levels.min()! < 0.04)
    }

    @Test func pingPongAlternatesChannels() {
        let kernel = EffectsKernel(sampleRate: 44_100)
        kernel.pingPong.value = 1
        var left = [Float](repeating: 0, count: 44_100)
        left[2000] = 1
        var right = left
        kernel.process(&left, &right, count: 44_100)
        let first = 2000 + 11_025, second = first + 11_025
        #expect(left[first] > 0.6 && right[first] == 0)
        #expect(right[second] > 0.3 && left[second] == 0)
    }

    @Test func brakeSlowsForOneBeatAndLeavesAnEcho() async throws {
        try await play { time in time < 0.5 ? Float(0.25 * sin(2 * .pi * 400 * time)) : 0 }
        _ = try render(0.2)
        dj.send(.brakeEcho(.a))
        let out = try render(0.25)
        dj.refresh()
        #expect(dj.deck(.a).isBraking)
        let crossings = zip(out, out.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        #expect((72...78).contains(crossings))
        let tail = try render(0.7)
        dj.refresh()
        #expect(!dj.deck(.a).isBraking && level(tail, 0.3, 0.38) > 0.01)
        #expect(abs(dj.position(.a) - 1.15) < 0.001)
    }

    @Test func switchingEffectsDoesNotClick() async throws {
        try await play(sine(100))
        var out = try render(0.3)
        for effect in Effect.allCases {
            for on in [true, false] {
                dj.send(.setEffect(.a, effect, on))
                out += try render(0.2)
            }
        }
        for knob in [-1.0, 1, 0] {
            dj.send(.setFilter(.a, knob))
            out += try render(0.2)
        }
        #expect(zip(out, out.dropFirst()).map { abs($0 - $1) }.max()! < 0.03)
    }
}
