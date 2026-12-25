import Foundation

public enum BPMSource: String, Codable, Sendable {
    /// Read from the file's tags.
    case tag
    case detected
    /// Set by the user. Never overwritten automatically.
    case manual
}

public struct Track: Identifiable, Sendable, Equatable {
    public typealias ID = Int64

    public internal(set) var id: ID
    public let url: URL
    public let title: String
    public let artist: String
    public let album: String
    public let duration: Double
    public internal(set) var bpm: Double?
    public internal(set) var key: MusicalKey?
    public internal(set) var energy: Int?
    public internal(set) var genre = ""
    public var sortEnergy: Int { energy ?? 0 }
    public var sortKey: Int { key?.wheelOrder ?? -1 }
    public internal(set) var bpmSource: BPMSource?
    /// Seconds to the first beat of a bar.
    public internal(set) var firstBeat: Double?
    /// Saved positions in seconds, by slot (0..<`hotCueSlots`).
    public internal(set) var hotCues: [Int: Double] = [:]
    /// True once detection has run, even if it found nothing.
    public internal(set) var isAnalyzed: Bool

    /// Marked by the user. False only means that nobody marked it.
    public internal(set) var isExplicit = false

    public static let hotCueSlots = 4

    let searchKey: String

    init(
        id: ID = 0, url: URL, title: String, artist: String, album: String, duration: Double,
        bpm: Double?, bpmSource: BPMSource?, firstBeat: Double? = nil, isAnalyzed: Bool
    ) {
        self.id = id
        self.url = url
        self.title = TrackTags.repairedTitle(title, url: url)
        self.artist = artist
        self.album = album
        self.duration = duration
        self.bpm = bpm
        self.bpmSource = bpmSource
        self.firstBeat = firstBeat
        self.isAnalyzed = isAnalyzed
        searchKey = Self.fold([self.title, artist, album, url.lastPathComponent].joined(separator: "\n"))
    }

    public var beatGrid: BeatGrid? {
        guard let bpm, let firstBeat else { return nil }
        return BeatGrid(bpm: bpm, firstBeat: firstBeat)
    }

    /// Sorts tracks without a BPM first.
    public var sortBPM: Double { bpm ?? 0 }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
