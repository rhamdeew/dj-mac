import CryptoKit
import Foundation

/// Only finalized results are eligible for reuse. Work directories live on the same volume
/// so publishing a validated file is a single rename, even when two decks finish together.
public struct StemCache: Sendable {
    public static let standard = StemCache(directory: URL.cachesDirectory.appending(path: "DJMac/Stems"))
    let directory: URL
    public let byteLimit: Int

    public func limited(to bytes: Int) -> StemCache {
        StemCache(directory: directory, byteLimit: bytes)
    }

    public init(directory: URL, byteLimit: Int = 4 * 1024 * 1024 * 1024) {
        self.directory = directory
        self.byteLimit = byteLimit
    }

    /// Hash the deck's actual decoded audio. Renames reuse the cache and edits invalidate it.
    func file(for source: LoadedTrack) throws -> URL {
        var hash = SHA256()
        let track = source.header.pointee
        hash.update(data: Data("htdemucs-v1-\(track.sampleRate)-\(track.frames)".utf8))
        for channel in [track.left, track.right] {
            for start in stride(from: 0, to: track.frames, by: 262_144) {
                try Task.checkCancellation()
                let count = min(track.frames - start, 262_144)
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: channel + start, count: count * MemoryLayout<Float>.stride))
            }
        }
        let name = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: name + ".f32")
    }

    func read(_ file: URL, frames: Int) throws -> StemSamples? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let samples = try StemSamples(file: file, frames: frames)
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return samples
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Eviction, truncation or a disk error should cause a fresh separation.
            return nil
        }
    }

    func beginWork() throws -> URL {
        let folder = directory.appending(path: "work-\(getpid())-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    public func cleanInterruptedJobs() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent.hasPrefix("work-") {
            let parts = item.lastPathComponent.split(separator: "-", maxSplits: 2)
            guard parts.count == 3, let pid = pid_t(parts[1]), pid > 0, UUID(uuidString: String(parts[2])) != nil,
                  kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? fm.removeItem(at: item)
        }
    }

    func publish(_ output: URL, as file: URL) throws {
        guard try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= byteLimit else { return }
        guard rename(output.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try trim(to: byteLimit)
    }

    private func entries() throws -> [(url: URL, size: Int, date: Date)] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        var entries: [(url: URL, size: Int, date: Date)] = []
        for url in urls where url.pathExtension == "f32" {
            let key = url.deletingPathExtension().lastPathComponent
            guard key.count == 64, key.allSatisfy({ $0.isHexDigit }) else { continue }
            guard let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true,
                  let size = info.fileSize, let date = info.contentModificationDate else { continue }
            entries.append((url, size, date))
        }
        return entries
    }

    public func usage() throws -> Int { try entries().reduce(0) { $0 + $1.size } }

    public func trim(to byteLimit: Int) throws {
        let fm = FileManager.default
        let entries = try entries()
        var total = entries.reduce(0) { $0 + $1.size }
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            if total <= byteLimit { break }
            do {
                try fm.removeItem(at: entry.url)
                total -= entry.size
            } catch { continue }
        }
    }
}
