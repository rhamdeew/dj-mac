import AVFoundation

public struct TrackTags: Sendable {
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
        tags.artist = await string(.commonIdentifierArtist, in: common)
        tags.album = await string(.commonIdentifierAlbumName, in: common)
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
