import Foundation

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
        var rows = records(text, delimiter: delimiter)
        guard !rows.isEmpty else { throw ExternalLibrary.ImportError.csv }
        let names = rows.removeFirst().map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard Set(names).count == names.count, !names.contains("") else { throw ExternalLibrary.ImportError.csv }
        let link = names.firstIndex(of: "url"), path = names.firstIndex(of: "path")
        let title = names.firstIndex(of: "title"), artist = names.firstIndex(of: "artist")
        guard link != nil || path != nil || (title != nil && artist != nil) else { throw ExternalLibrary.ImportError.csv }
        let lookup = Dictionary(grouping: tracks) { Identity($0.title, $0.artist) }
        return rows.enumerated().map { index, row in
            // Missing trailing fields count as empty.
            func value(_ column: Int?) -> String {
                guard let column, column < row.count else { return "" }
                return row[column].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let raw = value(link).isEmpty ? value(path) : value(link)
            let label = [value(title), value(artist)].filter { !$0.isEmpty }.joined(separator: " — ")
            func entry(_ path: String?, _ issue: String? = nil) -> Entry {
                Entry(path: path, label: "#\(index + 1) " + label, issue: issue)
            }
            guard row.dropFirst(names.count).allSatisfy(\.isEmpty) else { return entry(nil, "Too many columns") }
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

    /// Splits CSV text into rows, ignoring blank lines. A field with misplaced quotes is read
    /// literally, so one bad row can't fail the file or swallow the rows after it.
    private static func records(_ text: String, delimiter: Character) -> [[String]] {
        let chars = Array(text)
        func endsField(_ i: Int) -> Bool {
            i >= chars.count || chars[i] == delimiter || ["\n", "\r", "\r\n"].contains(chars[i])
        }
        /// Reads a quoted field, or returns nil if its closing quote is missing or misplaced.
        func quoted(from start: Int) -> (String, Int)? {
            var i = start + 1, field = ""
            while i < chars.count {
                if chars[i] != "\"" {
                    field.append(chars[i])
                    i += 1
                } else if i + 1 < chars.count, chars[i + 1] == "\"" {
                    field.append("\"")
                    i += 2
                } else {
                    return endsField(i + 1) ? (field, i + 1) : nil
                }
            }
            return nil
        }
        var rows: [[String]] = [], row: [String] = []
        var i = 0
        while i < chars.count || !row.isEmpty {
            if i < chars.count, chars[i] == "\"", let (field, end) = quoted(from: i) {
                row.append(field)
                i = end
            } else {
                let start = i
                while !endsField(i) { i += 1 }
                row.append(String(chars[start..<i]))
            }
            if i < chars.count, chars[i] == delimiter {
                i += 1
            } else {
                if row != [""] { rows.append(row) }
                row = []
                i += 1
            }
        }
        return rows
    }
}
