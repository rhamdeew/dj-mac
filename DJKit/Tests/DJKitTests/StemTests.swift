import AVFoundation
import Foundation
import Testing
@testable import DJAudio
@testable import DJCore
import DJLibrary

@MainActor
struct StemTests {
    private let cacheRoot = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func fixture(rate: Double = 44_100, level: Double = 0.2, seconds: Int = 2) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let count = Int(rate) * seconds
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for i in 0..<count {
            let value = Float(level * sin(2 * .pi * 440 * Double(i) / rate))
            buffer.floatChannelData![0][i] = value
            buffer.floatChannelData![1][i] = value * 0.5
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
        return url
    }

    private func source() throws -> LoadedTrack {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        return try LoadedTrack(url: url)
    }

    @Test func independentStemsStayInTimeAndResetOnLoad() throws {
        let dry = try source()
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).f32")
        defer { try? FileManager.default.removeItem(at: url) }
        let h = dry.header.pointee
        var data = Data()
        for scale: Float in [0.1, 0.2, 0.3] {
            for channel in [h.left, h.right] {
                let samples = (0..<h.frames).map { channel[$0] * scale }
                samples.withUnsafeBytes { data.append(contentsOf: $0) }
            }
        }
        try data.write(to: url)
        let separated = LoadedTrack(original: dry, stems: try StemSamples(file: url, frames: h.frames))
        let renderer = DeckRenderer(outputRate: 44_100)
        renderer.setTrack(dry)
        renderer.isPlaying = true
        var l = [Float](repeating: 0, count: 4410), r = l
        func render() { renderer.render(frameCount: 4410, left: &l, right: &r) }
        render()
        #expect(renderer.installStems(separated))
        render()
        #expect(abs(renderer.position - 0.2) < 0.0001)
        #expect(l[250] == h.left[4660])
        for (index, solo) in Stem.allCases.enumerated() {
            for part in Stem.allCases { renderer.setStem(part, gain: part == solo ? 1 : 0) }
            render()
            let peak = l.suffix(3000).max()!
            #expect(abs(peak - Float(index + 1) * 0.02) < 0.0001)
            #expect(abs(r.suffix(3000).max()! - peak / 2) < 0.0001)
        }
        renderer.releaseStems()
        render()
        renderer.collectRetired()
        #expect(abs(l.suffix(3000).max()! - 0.2) < 0.0001)
        #expect(abs(renderer.position - 0.7) < 0.0001)
        renderer.setTrack(try source())
        #expect(!renderer.installStems(separated))
        renderer.isPlaying = true
        render()
        #expect(abs(l.max()! - 0.2) < 0.0001)
    }

    @Test(arguments: [false, true])
    func overlappingVocalsTradeAtHandover(takeOver: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = StemCache(directory: cacheRoot)
        let url = try fixture(seconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try LoadedTrack(url: url)
        let h = source.header.pointee
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        // A vocal line lasting six seconds, followed by an instrumental section.
        var parts = Data(bytes: h.left, count: 6 * 44100 * 4)
        parts.count = h.frames * 24
        try parts.write(to: cache.file(for: source))
        let engine = try MixEngine(offline: true)
        let library = try Library(path: ":memory:")
        let dj = DJController(engine: engine, library: library, stemCache: cache)
        await library.importFiles([url])
        await library.waitForAnalysis()
        let id = try #require(library.track(at: url)?.id)
        library.setBPM(120, for: id)
        library.setFirstBeat(0, for: id)
        dj.setStemsEnabled(true)
        let mixer = dj.autoMixer
        try mixer.add(MixStep(trackID: id, entryAt: 0))
        try mixer.add(MixStep(trackID: id, style: .bassSwap, beats: 12, startAt: 2, entryAt: 0))
        func run(_ ticks: Int) async throws {
            for _ in 0..<ticks {
                dj.refresh()
                for deck in DeckID.allCases {
                    await dj.waitForLoad(deck)
                    await dj.waitForSeparation(deck)
                }
                _ = try engine.renderOffline(frames: 2205)
            }
        }
        try await run(62)
        #expect(dj.deck(.a).stemGains[.vocals] == 1)
        #expect((dj.deck(.b).stemGains[.vocals] ?? 1) < 0.15)
        #expect(mixer.control == .mixing)
        if takeOver {
            dj.send(.setStemGain(.b, .vocals, 0.4))
            #expect(mixer.control == .user)
            mixer.handBack()
            #expect(dj.deck(.b).stemGains[.vocals] == 0.4)
            return
        }
        try await run(52)
        #expect((dj.deck(.a).stemGains[.vocals] ?? 1) < 0.15)
        #expect(dj.deck(.b).stemGains[.vocals] == 1)
        try await run(28)
        #expect(mixer.isInTransition)
        #expect(dj.deck(.a).stemGains[.vocals] == 1)
        try await run(24)
        #expect(!mixer.isInTransition)
        #expect(dj.deck(.b).stemGains.values.allSatisfy { $0 == 1 })
    }

    @Test func plansMoveStemsAndBringThemBack() async throws {
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = StemCache(directory: cacheRoot)
        let url = try fixture(seconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try LoadedTrack(url: url)
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        try Data(count: source.header.pointee.frames * 24).write(to: cache.file(for: source))
        let engine = try MixEngine(offline: true), library = try Library(path: ":memory:")
        let dj = DJController(engine: engine, library: library, stemCache: cache)
        await library.importFiles([url])
        await library.waitForAnalysis()
        let id = try #require(library.track(at: url)?.id)
        library.setBPM(120, for: id)
        library.setFirstBeat(0, for: id)
        dj.setStemsEnabled(true)
        let mixer = dj.autoMixer
        try mixer.add(MixStep(trackID: id, entryAt: 0))
        try mixer.add(MixStep(trackID: id, style: .drumSwap, beats: 8, startAt: 2, entryAt: 0))
        func run(until done: () -> Bool) async throws {
            for _ in 0..<200 where !done() {
                dj.refresh()
                for deck in DeckID.allCases {
                    await dj.waitForLoad(deck)
                    await dj.waitForSeparation(deck)
                }
                _ = try engine.renderOffline(frames: 2205)
            }
        }
        try await run { (mixer.progress?.beat ?? 0) >= 2 }
        #expect(mixer.progress?.style == .drumSwap && mixer.latest?.lacksStems == false)
        #expect(dj.deck(.b).stemGains == [.vocals: 1, .drums: 0, .bass: 0, .other: 1])
        #expect(dj.deck(.a).stemGains.values.allSatisfy { $0 == 1 })
        try await run { (mixer.progress?.beat ?? 0) >= 5 }
        #expect(dj.deck(.a).stemGains == [.vocals: 1, .drums: 0, .bass: 0, .other: 1])
        #expect(dj.deck(.b).stemGains.values.allSatisfy { $0 == 1 })
        try await run { !mixer.isInTransition }
        #expect(dj.deck(.a).stemGains.values.allSatisfy { $0 == 1 } && dj.deck(.b).isPlaying)
    }

    @Test func batchUsesCacheAndSurvivesUnavailableTracks() async throws {
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = StemCache(directory: cacheRoot)
        let url = try fixture(), missing = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try LoadedTrack(url: url)
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        try Data(count: source.header.pointee.frames * 24).write(to: cache.file(for: source))
        let library = try Library(path: ":memory:")
        await library.importFiles([url, missing])
        await library.waitForAnalysis()
        try FileManager.default.removeItem(at: missing)
        let dj = DJController(engine: try MixEngine(offline: true), library: library, stemCache: cache)
        let ids = Set(library.tracks.map(\.id))
        dj.prepareBatch(ids)
        #expect(!dj.hasPendingStemJobs)
        dj.setStemsEnabled(true)
        dj.prepareBatch(ids)
        await dj.waitForBatch()
        #expect(dj.batchDone == 2 && dj.batchFailures.count == 1)
        #expect(!dj.hasPendingStemJobs && dj.autoMixer.control == .idle)
        dj.prepareBatch(ids)
        await dj.shutdownStems()
        #expect(!dj.hasPendingStemJobs && dj.batchTrack == nil)
        #expect(try cache.usage() > 0)
        try cache.trim(to: 0)
        #expect(try cache.usage() == 0)
    }

    @Test func automixChecksCacheOncePerLoadAndOnlyWhenEnabled() async throws {
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = StemCache(directory: cacheRoot)
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MixEngine(offline: true)
        let library = try Library(path: ":memory:")
        let dj = DJController(engine: engine, library: library, stemCache: cache)
        await library.importFiles([url])
        await library.waitForAnalysis()
        let id = try #require(library.track(at: url)?.id)
        try dj.autoMixer.add(MixStep(trackID: id))
        try dj.autoMixer.add(MixStep(trackID: id))
        dj.refresh()
        await dj.waitForLoad(.a)
        dj.refresh()
        #expect(!dj.hasPendingStemJobs)
        dj.setStemsEnabled(true)
        dj.refresh()
        await dj.waitForSeparation(.a)
        #expect(dj.deck(.a).stemGains.isEmpty && dj.deck(.a).separationError == nil)
        #expect(!FileManager.default.fileExists(atPath: cacheRoot.path))
        await dj.waitForLoad(.b)
        let source = try #require(engine.source(on: .b))
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        try Data(count: source.header.pointee.frames * 24).write(to: cache.file(for: source))
        dj.refresh()
        await dj.waitForSeparation(.b)
        #expect(dj.deck(.b).stemGains[.vocals] == 1)
        #expect(!dj.hasPendingStemJobs && dj.deck(.a).stemGains.isEmpty)
        #expect(dj.autoMixer.control == .mixing)
        await dj.shutdownStems()
    }

    @Test func cachedStemsLoadWithoutRunningTheWorker() async throws {
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = StemCache(directory: cacheRoot)
        let track = try source()
        let file = try cache.file(for: track)
        let workspace = try cache.beginWork()
        let output = workspace.appending(path: "parts.f32")
        let bytes = track.header.pointee.frames * 6 * MemoryLayout<Float>.stride
        try Data(count: bytes).write(to: output)
        try cache.publish(output, as: file)
        // The same samples at another path should load the cached silent test parts.
        let reopened = StemCache(directory: cacheRoot)
        let copy = try source()
        let result = try await copy.separatingStems(cache: reopened)
        let stem = try #require(result.header.pointee.stems)
        #expect(stem[1024] == 0 && result.header.pointee.id == copy.header.pointee.id)
        let edited = try fixture(level: 0.1)
        defer { try? FileManager.default.removeItem(at: edited) }
        #expect(try reopened.file(for: LoadedTrack(url: edited)) != file)
        try Data(count: 12).write(to: file)
        #expect(try reopened.read(file, frames: track.header.pointee.frames) == nil)
    }

    @Test func cachePrunesOlderEntriesAndOnlyAbandonedWork() throws {
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = StemCache(directory: cacheRoot, byteLimit: 80)
        let active = try cache.beginWork()
        let abandoned = cacheRoot.appending(path: "work-2147483647-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: abandoned, withIntermediateDirectories: false)
        let output = active.appending(path: "parts.f32")
        let first = cacheRoot.appending(path: String(repeating: "a", count: 64) + ".f32")
        let second = cacheRoot.appending(path: String(repeating: "b", count: 64) + ".f32")
        try Data(count: 60).write(to: output)
        try cache.publish(output, as: first)
        try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: first.path)
        try Data(count: 60).write(to: output)
        try cache.publish(output, as: second)
        cache.cleanInterruptedJobs()
        #expect(fm.fileExists(atPath: active.path) && !fm.fileExists(atPath: abandoned.path))
        #expect(fm.fileExists(atPath: second.path) && !fm.fileExists(atPath: first.path))
    }

    @Test func stemsAreOptInEachLaunch() async throws {
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let engine = try MixEngine(offline: true)
        engine.setTrack(try source(), on: .a)
        let dj = try DJController(engine: engine, library: Library(path: ":memory:"), stemCache: StemCache(directory: cacheRoot))
        #expect(!dj.stemsEnabled)
        dj.separateStems(.a)
        #expect(!dj.deck(.a).isSeparating)
        dj.setStemsEnabled(true)
        #expect(dj.stemsEnabled && !dj.deck(.a).isSeparating)
        dj.separateStems(.a)
        #expect(dj.deck(.a).isSeparating)
        dj.setStemsEnabled(false)
        #expect(!dj.stemsEnabled && !dj.deck(.a).isSeparating)
        await dj.shutdownStems()
        #expect(!dj.hasPendingStemJobs)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DJMAC_TEST_STEMS"] == "1"))
    func cancelRunningWorker() async throws {
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let track = try source()
        let cache = StemCache(directory: cacheRoot)
        // Observe the subprocess away from the main actor, which also runs offline mix tests.
        try await Task.detached {
            let job = Task { try await track.separatingStems(cache: cache) }
            defer { job.cancel() }
            let fm = FileManager.default
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                let jobs = (try? fm.contentsOfDirectory(at: cache.directory, includingPropertiesForKeys: nil)) ?? []
                if jobs.contains(where: { fm.fileExists(atPath: $0.appending(path: "worker.log").path) }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(150))
            job.cancel()
            await #expect(throws: CancellationError.self) { _ = try await job.value }
            #expect(try fm.contentsOfDirectory(atPath: cache.directory.path).isEmpty)
        }.value
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DJMAC_TEST_STEMS"] == "1"))
    func localDemucsWorker() async throws {
        let url = try fixture(rate: 48_000)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try MixEngine(offline: true)
        let library = try Library(path: ":memory:")
        await library.importFiles([url])
        await library.waitForAnalysis()
        let id = try #require(library.track(at: url)?.id)
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let cache = StemCache(directory: cacheRoot)
        let dj = DJController(engine: engine, library: library, stemCache: cache)
        try dj.autoMixer.add(MixStep(trackID: id, entryAt: 0))
        dj.refresh()
        await dj.waitForLoad(.a)
        dj.refresh()
        _ = try engine.renderOffline(frames: 4410)
        dj.setStemsEnabled(true)
        dj.separateStems(.a)
        #expect(dj.deck(.a).isSeparating)
        let fm = FileManager.default
        await dj.shutdownStems()
        #expect(!dj.hasPendingStemJobs && !dj.deck(.a).isSeparating && dj.deck(.a).stemGains.isEmpty)
        dj.setStemsEnabled(true)
        dj.separateStems(.a)
        _ = try engine.renderOffline(frames: 4410)
        await dj.waitForSeparation(.a)
        #expect(dj.deck(.a).separationError == nil)
        let files = try fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
        #expect(files.count == 1 && files.first?.pathExtension == "f32")
        #expect(dj.deck(.a).stemGains.count == 4 && dj.autoMixer.control == .mixing)
        #expect(abs(dj.position(.a) - 0.2) < 0.001)
        dj.send(.setStemGain(.a, .other, 0))
        #expect(dj.autoMixer.control == .user)
        let mixed = try engine.renderOffline(frames: 4410)
        let peak = mixed.suffix(3000).map(abs).max()!
        #expect(peak.isFinite && peak > 0)
        for stem in Stem.allCases { dj.send(.setStemGain(.a, stem, 0)) }
        let muted = try engine.renderOffline(frames: 4410)
        #expect(muted.suffix(2000).allSatisfy { abs($0) < 0.00001 })
        dj.setStemsEnabled(false)
        let restored = try engine.renderOffline(frames: 4410)
        dj.refresh()
        #expect(restored.suffix(2000).map(abs).max()! > 0.1)
        #expect(dj.deck(.a).stemGains.isEmpty && dj.deck(.a).isPlaying)
        dj.send(.load(.a, url))
        await dj.waitForLoad(.a)
        #expect(dj.deck(.a).stemGains.isEmpty)
        let cached = try await LoadedTrack(url: url).separatingStems(cache: StemCache(directory: cacheRoot))
        #expect(cached.header.pointee.stems != nil)
    }
}
