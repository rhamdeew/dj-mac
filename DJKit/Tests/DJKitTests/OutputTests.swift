import AVFoundation
import Foundation
import Testing
@testable import DJAudio
@testable import DJCore
@testable import DJLibrary

struct ClockBridgeTests {
    /// Two simulated devices whose clocks differ, for two minutes.
    @Test(arguments: [(48_000.0, 1.0003), (44_100, 0.9997), (96_000, 1)])
    func survivesDifferentClocks(readerRate: Double, writerSpeed: Double) {
        let bridge = ClockBridge()
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 1024), r = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
        defer { l.deallocate(); r.deallocate() }
        let writerRate = 44_100 * writerSpeed
        var written = 0, read = 0, last: Float = 0, steepest: Float = 0, silent = 0
        while Double(read) / readerRate < 120 {
            if Double(written + 470) / writerRate <= Double(read + 512) / readerRate {
                for i in 0..<470 { l[i] = Float(0.5 * sin(2 * .pi * 200 * Double(written + i) / 44_100)); r[i] = l[i] }
                bridge.process(l, r, count: 470)
                written += 470
                #expect(l[100] == 0) // not heard on the main device
            } else {
                bridge.read(l, r, count: 512, ratio: 44_100 / readerRate)
                for i in 0..<512 {
                    steepest = max(steepest, abs(l[i] - last))
                    last = l[i]
                }
                if (0..<512).allSatisfy({ l[$0] == 0 }) { silent += 1 }
                read += 512
            }
        }
        #expect(bridge.dropouts.load(ordering: .relaxed) == 0)
        #expect(silent < 10)
        #expect(steepest < 0.5 * 2 * .pi * 200 / Float(readerRate) * 1.05)
    }

    @Test func recoversAfterTheWriterPauses() {
        let bridge = ClockBridge()
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 512), r = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { l.deallocate(); r.deallocate() }
        func write() { for i in 0..<512 { l[i] = 0.5; r[i] = 0.5 }; bridge.process(l, r, count: 512) }
        func read() -> Float { bridge.read(l, r, count: 512, ratio: 1); return l[511] }
        for _ in 0..<20 { write(); _ = read() }
        #expect(read() >= 0)
        for _ in 0..<20 { _ = read() }
        #expect(read() == 0) // no old audio repeating
        var level: Float = 0
        for _ in 0..<20 { write(); level = read() }
        #expect(level > 0.49)
    }
}

@MainActor
struct HeadphoneTests {
    let engine: MixEngine
    let dj: DJController

    init() throws {
        engine = try MixEngine(offline: true)
        dj = try DJController(engine: engine, library: Library(path: ":memory:"))
    }

    private func load(_ deck: DeckID, _ frequency: Double) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441_000)!
        buffer.frameLength = 441_000
        for i in 0..<441_000 { buffer.floatChannelData![0][i] = Float(0.2 * sin(2 * .pi * frequency * Double(i) / 44_100)) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        dj.send(.load(deck, url))
        await dj.waitForLoad(deck)
        dj.send(.play(deck))
    }

    /// Renders one second and returns the frequency heard on each output, 0 for silence.
    private func listen() throws -> (main: Double, headphones: Double) {
        var main: [Float] = [], phones: [Float] = []
        for _ in 0..<86 {
            main += try engine.renderOffline(frames: 512)
            phones += engine.readHeadphonesOffline(frames: 512)
        }
        func frequency(_ x: ArraySlice<Float>) -> Double {
            guard x.map(abs).max()! > 0.001 else { return 0 }
            return Double(zip(x, x.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count) * 44_100 / Double(x.count)
        }
        return (frequency(main.suffix(22_050)), frequency(phones.suffix(22_050)))
    }

    @Test func cueIsHeardOnlyInHeadphones() async throws {
        try await load(.a, 300)
        try await load(.b, 2000)
        dj.send(.setCrossfader(-1)) // the audience hears only A
        dj.send(.setHeadphoneMix(0))
        var heard = try listen()
        #expect(abs(heard.main - 300) < 5 && heard.headphones == 0)

        dj.send(.setHeadphoneCue(.b, true))
        heard = try listen()
        #expect(abs(heard.main - 300) < 5 && abs(heard.headphones - 2000) < 5)

        dj.send(.setVolume(.b, 0)) // cue is taken before the volume fader
        #expect(abs(try listen().headphones - 2000) < 5)

        dj.send(.setHeadphoneMix(1))
        #expect(abs(try listen().headphones - 300) < 5)
    }

    @Test func oneDeviceNeverServesBothOutputs() throws {
        let settings = try #require(UserDefaults(suiteName: "djmac-test-\(UUID().uuidString)"))
        let dj = try DJController(engine: engine, library: Library(path: ":memory:"), settings: settings)
        dj.send(.setMainOutput("speakers"))
        dj.send(.setHeadphoneOutput("earphones"))
        let next = try DJController(engine: engine, library: Library(path: ":memory:"), settings: settings)
        #expect(next.mainOutput == "speakers" && next.headphoneOutput == "earphones")
        next.send(.setHeadphoneOutput("speakers"))
        #expect(next.mainOutput == nil && next.headphoneOutput == "speakers")
        next.send(.setMainOutput("speakers"))
        #expect(next.mainOutput == "speakers" && next.headphoneOutput == nil)
        next.send(.setMainOutput(nil))
        #expect(settings.string(forKey: "mainOutput") == nil)
    }
}
