import Foundation

/// Read only ID3 object frames. Skip artwork and audio, and ignore unsupported tag variants.
/// Format reference: https://github.com/Holzhaus/serato-tags/blob/main/docs/serato_markers2.md
enum SeratoCues {
    private static let prefix = Data("\0application/octet-stream\0\0Serato Markers2\0\u{1}\u{1}".utf8)

    static func read(_ file: URL) throws -> [Int: Double] {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 10), header.count == 10,
              header.starts(with: "ID3".utf8), (2...4).contains(header[3]),
              header[5] & 0xC0 == 0, let length = size(header.suffix(4), syncSafe: true) else { return [:] }
        let end = 10 + length
        guard try handle.seekToEnd() >= UInt64(end) else { return [:] }
        let short = header[3] == 2
        let headerSize = short ? 6 : 10
        var offset = 10
        while offset + headerSize <= end {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(offset))
            guard let frame = try handle.read(upToCount: headerSize), frame.count == headerSize, frame[0] != 0,
                  let count = size(short ? frame[3..<6] : frame[4..<8], syncSafe: header[3] == 4),
                  count > 0, count <= end - offset - headerSize else { return [:] }
            offset += headerSize + count
            guard frame.starts(with: (short ? "GEO" : "GEOB").utf8), short || frame[9] == 0,
                  count <= 1_048_576, let object = try handle.read(upToCount: count),
                  object.count == count, object.starts(with: prefix) else { continue }
            let encoded = object.dropFirst(prefix.count).prefix { $0 != 0 }
            var base64 = Data(encoded.filter { $0 != 10 && $0 != 13 })
            if base64.count % 4 == 1 { base64.append(65) }
            while base64.count % 4 != 0 { base64.append(61) }
            guard let bytes = Data(base64Encoded: base64) else { return [:] }
            return parse(bytes)
        }
        return [:]
    }

    private static func size(_ bytes: Data, syncSafe: Bool = false) -> Int? {
        if syncSafe && bytes.contains(where: { $0 > 127 }) { return nil }
        return bytes.reduce(0) { $0 * (syncSafe ? 128 : 256) + Int($1) }
    }

    static func parse(_ data: Data) -> [Int: Double] {
        guard data.starts(with: [1, 1]) else { return [:] }
        var rest = data.dropFirst(2)
        var cues: [Int: Double] = [:]
        while let first = rest.first, first != 0 {
            guard let zero = rest.firstIndex(of: 0) else { return [:] }
            let isCue = rest[..<zero].elementsEqual("CUE".utf8)
            rest = rest[(zero + 1)...]
            guard rest.count >= 4, let length = size(rest.prefix(4)), length <= rest.count - 4 else { return [:] }
            let body = rest.dropFirst(4).prefix(length)
            rest = rest.dropFirst(4 + length)
            guard isCue, length >= 13, body.first == 0, body.last == 0 else { continue }
            let slot = Int(body[body.startIndex + 1])
            guard slot < Track.hotCueSlots, cues[slot] == nil,
                  let ms = size(body.dropFirst(2).prefix(4)) else { continue }
            cues[slot] = Double(ms) / 1000
        }
        return cues
    }
}

extension ExternalLibrary {
    public var canScanCues: Bool {
        (source.lastPathComponent == "database V2" || source.pathExtension.lowercased() == "crate")
            && files.contains { $0.pathExtension.lowercased() == "mp3" }
    }

    public func scanCues() async throws -> [URL: [Int: Double]] {
        guard canScanCues else { return [:] }
        let worker = Task.detached(priority: .utility) {
            var result: [URL: [Int: Double]] = [:]
            for file in files where file.pathExtension.lowercased() == "mp3" {
                try Task.checkCancellation()
                if let cues = try? SeratoCues.read(file), !cues.isEmpty { result[file] = cues }
            }
            return result
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
