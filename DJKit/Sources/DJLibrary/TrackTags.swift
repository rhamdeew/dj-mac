import AVFoundation

public struct TrackTags: Sendable {
    public var genre: String?
    public var title: String?
    public var artist: String?
    public var album: String?
    public var bpm: Double?
    public var duration = 0.0

    public static func read(_ url: URL) async -> TrackTags {
        let asset = AVURLAsset(url: url)
        var tags = TrackTags()
        let common = (try? await asset.load(.commonMetadata)) ?? []
        let all = (try? await asset.load(.metadata)) ?? []
        tags.title = await string(.commonIdentifierTitle, in: common)
        tags.title = tags.title.map { repairedTitle($0, url: url) }
        tags.artist = await string(.commonIdentifierArtist, in: common)
        tags.album = await string(.commonIdentifierAlbumName, in: common)
        for id in [AVMetadataIdentifier.id3MetadataContentType, .iTunesMetadataUserGenre] {
            if let genre = await string(id, in: all) {
                tags.genre = genre
                break
            }
        }
        for id in [AVMetadataIdentifier.id3MetadataBeatsPerMinute, .iTunesMetadataBeatsPerMin] {
            if let value = await number(id, in: all), Library.bpmRange.contains(value) {
                tags.bpm = value
                break
            }
        }
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            tags.duration = duration.seconds
        }
        return tags
    }

    /// Legacy ID3 titles sometimes contain Windows-1251 bytes decoded as Latin-1.
    /// Require independent evidence from the filename before changing the displayed text.
    static func repairedTitle(_ title: String, url: URL) -> String {
        guard title.unicodeScalars.contains(where: { $0.value >= 192 && $0.value <= 255 }),
              let bytes = title.data(using: .isoLatin1),
              let candidate = String(data: bytes, encoding: .windowsCP1251) else { return title }
        func letters(_ text: String) -> String { text.lowercased().filter { $0.isLetter } }
        let name = letters(url.deletingPathExtension().lastPathComponent)
        let decoded = letters(candidate)
        guard decoded.count >= 3, name.contains(decoded) else { return title }
        return candidate
    }

    private static func string(_ id: AVMetadataIdentifier, in items: [AVMetadataItem]) async -> String? {
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first,
              let text = try? await item.load(.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    private static func number(_ id: AVMetadataIdentifier, in items: [AVMetadataItem]) async -> Double? {
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first else { return nil }
        if let text = try? await item.load(.stringValue),
           let value = Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) {
            return value
        }
        return (try? await item.load(.numberValue))?.doubleValue
    }
}
