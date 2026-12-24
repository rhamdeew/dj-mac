import Foundation

/// A live library grouping. Membership follows edits, imports and background analysis.
public enum SmartPlaylist: Hashable, Sendable {
    case all, tempo(Int), key(String), genre(String), energy(Int)

    public var name: String {
        switch self {
        case .all: "All tracks"
        case .tempo(let start): "\(start)–\(start + 9) BPM"
        case .key(let code): "Key \(code)"
        case .genre(let name): name
        case .energy(let score): "Energy \(score)/10"
        }
    }

    public func includes(_ track: Track) -> Bool {
        switch self {
        case .all: true
        case .tempo(let start): track.bpm.map { Int($0) / 10 * 10 == start } ?? false
        case .key(let code): track.key?.wheel == code
        case .genre(let name): track.genres.contains(name)
        case .energy(let score): track.energy == score
        }
    }
}

extension Track {
    public var genres: [String] {
        genre.components(separatedBy: CharacterSet(charactersIn: ",;/"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}
