import Foundation
import TabularData

/// Resolve an exported djay playlist without consulting streaming providers.
/// Only use metadata when no URL is given and exactly one library track matches.
enum DjayPlaylist {
    private struct Identity: Hashable {
        let title: String
        let artist: String

        init(_ title: String, _ artist: String) {
            self.title = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.artist = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    struct Entry {
        let path: String?
        let label: String
        let issue: String?
    }

    static func entries(from url: URL, tracks: [Track]) throws -> [Entry] {
        let bytes = try Data(contentsOf: url)
        let utf16 = bytes.starts(with: [255, 254]) || bytes.starts(with: [254, 255])
        guard var text = String(data: bytes, encoding: utf16 ? .utf16 : .utf8) else {
            throw ExternalLibrary.ImportError.csv
        }
        if text.first == "\u{feff}" { text.removeFirst() }
        guard let header = text.split(maxSplits: 1, whereSeparator: \.isNewline).first else { throw ExternalLibrary.ImportError.csv }
        let delimiter: Character = header.contains("\t") ? "\t" : header.contains(";") ? ";" : ","
        let names = header.split(separator: delimiter, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        guard Set(names).count == names.count, !names.contains("") else { throw ExternalLibrary.ImportError.csv }
        func column(_ name: String) -> String? {
            names.first { $0.trimmingCharacters(in: .whitespaces).lowercased() == name }
        }
        let link = column("url") ?? column("path")
        let title = column("title"), artist = column("artist")
        guard link != nil || (title != nil && artist != nil) else { throw ExternalLibrary.ImportError.csv }
        let options = CSVReadingOptions(nilEncodings: [""], delimiter: delimiter)
        let types = Dictionary(uniqueKeysWithValues: names.map { ($0, CSVType.string) })
        let table = try DataFrame(csvData: Data(text.utf8), types: types, options: options)
        let columns = Set(table.columns.map(\.name))
        guard Set(names) == columns else { throw ExternalLibrary.ImportError.csv }
        let lookup = Dictionary(grouping: tracks) { Identity($0.title, $0.artist) }
        return table.rows.enumerated().map { index, row in
            func value(_ key: String?) -> String {
                guard let key, let field = row[key] as? String else { return "" }
                return field.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let raw = value(link)
            let label = [value(title), value(artist)].filter { !$0.isEmpty }.joined(separator: " — ")
            func entry(_ path: String?, _ issue: String? = nil) -> Entry {
                Entry(path: path, label: "#\(index + 1) " + label, issue: issue)
            }
            if raw.hasPrefix("/") && !raw.hasPrefix("//") { return entry(raw) }
            if !raw.isEmpty {
                guard let file = URL(string: raw), file.isFileURL,
                      ["", "localhost"].contains(file.host ?? ""), file.path.hasPrefix("/") else {
                    return entry(nil, "No local file link")
                }
                return entry(file.path)
            }
            let identity = Identity(value(title), value(artist))
            guard !identity.title.isEmpty, !identity.artist.isEmpty,
                  let hits = lookup[identity] else { return entry(nil, "No library match") }
            guard hits.count == 1 else { return entry(nil, "Multiple library matches") }
            return entry(hits[0].url.path)
        }
    }
}
