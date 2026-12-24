import Foundation

public enum Stem: Int, CaseIterable, Sendable, Codable {
    case vocals, drums, bass, other
}

public enum SeparationError: LocalizedError {
    case missingWorker, failed(String), invalidOutput

    public var errorDescription: String? {
        switch self {
        case .missingWorker: "Set up the local Demucs environment as described in README.md."
        case .failed(let reason): "Stem separation failed. \(reason)"
        case .invalidOutput: "The separator returned an incomplete set of stems."
        }
    }
}

/// Three stereo planes in one allocation. The fourth part is the residual of the original mix.
final class StemSamples: @unchecked Sendable {
    let data: UnsafeMutablePointer<Float>

    init(file: URL, frames: Int) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let bytes = frames * 6 * MemoryLayout<Float>.stride
        guard try handle.seekToEnd() == bytes else { throw SeparationError.invalidOutput }
        try handle.seek(toOffset: 0)
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: frames * 6)
        do {
            var offset = 0
            while offset < bytes {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: min(1 << 20, bytes - offset)), !chunk.isEmpty else {
                    throw SeparationError.invalidOutput
                }
                chunk.copyBytes(to: UnsafeMutableRawPointer(samples).advanced(by: offset).assumingMemoryBound(to: UInt8.self),
                                count: chunk.count)
                offset += chunk.count
            }
        } catch {
            samples.deallocate()
            throw error
        }
        data = samples
    }

    deinit { data.deallocate() }
}

extension LoadedTrack {
    static var workerPython: URL {
        if let path = ProcessInfo.processInfo.environment["DJMAC_STEMS_PYTHON"] { return URL(filePath: path) }
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return root.appending(path: ".build/stems/bin/python")
    }

    /// Cache-only lookup for live sets. A miss must never start the separator.
    public func cachedStems(in cache: StemCache) throws -> LoadedTrack? {
        let file = try cache.file(for: self)
        guard let stems = try cache.read(file, frames: header.pointee.frames) else { return nil }
        return LoadedTrack(original: self, stems: stems)
    }

    /// The caller runs this off the main actor. No audio leaves the machine.
    public func separatingStems(cache: StemCache = .standard, requireCache: Bool = false) async throws -> LoadedTrack {
        let file = try cache.file(for: self)
        if let stems = try cache.read(file, frames: header.pointee.frames) {
            return LoadedTrack(original: self, stems: stems)
        }
        let python = Self.workerPython
        guard FileManager.default.isExecutableFile(atPath: python.path),
              let script = Bundle.module.url(forResource: "separate", withExtension: "py") else {
            throw SeparationError.missingWorker
        }
        let folder = try cache.beginWork()
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "input.f32")
        let track = header.pointee
        try Task.checkCancellation()
        try writeInput(to: input)
        let process = Process()
        process.executableURL = python
        process.arguments = ["-I", script.path, folder.path, String(Int(track.sampleRate)), String(getpid())]
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["HF_HUB_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1", "OMP_NUM_THREADS": "2"]
        ) { _, new in new }
        process.qualityOfService = .utility
        let log = folder.appending(path: "worker.log")
        try Data().write(to: log)
        let errors = try FileHandle(forWritingTo: log)
        defer { try? errors.close() }
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        do {
            while process.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        } catch {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        guard process.terminationStatus == 0 else {
            let reason = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").last
            throw SeparationError.failed(reason.map { String($0.prefix(240)) } ?? "Check the offline model installation.")
        }
        let output = folder.appending(path: "parts.f32")
        let stems = try StemSamples(file: output, frames: track.frames)
        try Task.checkCancellation()
        // The current deck can still use the samples if caching fails.
        do { try cache.publish(output, as: file) }
        catch {
            if requireCache { throw error }
            NSLog("Could not cache stems: %@", error.localizedDescription)
        }
        if requireCache && !FileManager.default.fileExists(atPath: file.path) {
            throw SeparationError.failed("Could not retain cached parts. Check the cache size limit.")
        }
        return LoadedTrack(original: self, stems: stems)
    }

    private func writeInput(to url: URL) throws {
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let source = header.pointee
        for channel in [source.left, source.right] {
            for offset in stride(from: 0, to: source.frames, by: 262_144) {
                try Task.checkCancellation()
                let count = min(262_144, source.frames - offset)
                let bytes = Data(bytesNoCopy: channel + offset, count: count * MemoryLayout<Float>.stride, deallocator: .none)
                try handle.write(contentsOf: bytes)
            }
        }
    }
}
