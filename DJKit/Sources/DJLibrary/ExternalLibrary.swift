import Foundation
import SQLite3
import UniformTypeIdentifiers

/// A read-only preview. Only regular, local audio files are candidates for import.
public struct ExternalLibrary: Identifiable, Sendable {
    public let source: URL
    public var id: String { source.path }
    public var name: String { Self.name(source) }
    public let files: [URL]
    public let skipped: Int
    public let duplicates: Int
    public let skippedEntries: [String]
    public var isDjay: Bool { source.lastPathComponent == "MediaLibrary.db" }
    private(set) var djayCues: [URL: [Int: Double]] = [:]

    public static func name(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "csv": "djay · " + url.deletingPathExtension().lastPathComponent
        case "crate": "Serato · " + url.deletingPathExtension().lastPathComponent
        case "db", "djaymedialibrary": "djay · Local tracks"
        default: "Serato · Library"
        }
    }

    public enum ImportError: LocalizedError {
        case unsupported, invalid, busy, csv
        public var errorDescription: String? {
            switch self {
            case .unsupported: "Choose a Serato .crate, database V2, djay Media Library or playlist CSV."
            case .csv: "Choose a djay playlist CSV with URL, Path or Title and Artist columns."
            case .invalid: "Could not read this library format. Check the source file and try again."
            case .busy: "Another import is in progress. Try again when it finishes."
            }
        }
    }

    public static func preview(_ url: URL, matching tracks: [Track] = []) async throws -> Self {
        try await Task.detached(priority: .utility) { try Self(reading: url, matching: tracks) }.value
    }

    private init(reading url: URL, matching tracks: [Track]) throws {
        guard url.isFileURL else { throw ImportError.unsupported }
        let paths: [String?]
        var entries: [DjayPlaylist.Entry] = []
        var root = URL(filePath: "/")
        if url.pathExtension.lowercased() == "csv" {
            source = url.standardizedFileURL
            entries = try DjayPlaylist.entries(from: source, tracks: tracks)
            paths = entries.map(\.path)
        } else if url.pathExtension.lowercased() == "crate" || url.lastPathComponent == "database V2" {
            source = url.standardizedFileURL
            paths = try Self.serato(url)
            // A crate on a removable volume can refer to paths relative to that volume.
            let parts = source.pathComponents
            if parts.count >= 5, parts[1] == "Volumes", parts[3] == "_Serato_" {
                root = URL(filePath: "/Volumes").appending(component: parts[2], directoryHint: .isDirectory)
            }
        } else if url.pathExtension.lowercased() == "djaymedialibrary" || url.lastPathComponent == "MediaLibrary.db" {
            source = url.lastPathComponent == "MediaLibrary.db" ? url : url.appending(path: "MediaLibrary.db")
            paths = try Self.djay(source, cues: &djayCues)
        } else {
            throw ImportError.unsupported
        }
        let known = Dictionary(tracks.map { ($0.url.path, $0.url) }, uniquingKeysWith: { first, _ in first })
        // Reading the disk path of every track is slow. Only do it for files without an exact match.
        lazy var knownOnDisk = Dictionary(
            tracks.compactMap { track in Self.diskPath(track.url).map { ($0, track.url) } },
            uniquingKeysWith: { first, _ in first })
        var seen = Set<String>(), found: [URL] = []
        var matchedCues: [URL: [Int: Double]] = [:]
        var repeats = 0
        var issues: [String] = []
        func skip(_ index: Int, reason: String) {
            guard !entries.isEmpty else { return }
            let entry = entries[index]
            issues.append(entry.label + " · " + (entry.issue ?? reason))
        }
        for (index, path) in paths.enumerated() {
            guard let path, !path.isEmpty, !path.contains("\0"), !path.contains("://"),
                  !path.split(separator: "/").contains("..") else {
                skip(index, reason: "Invalid file path")
                continue
            }
            let file = URL(filePath: path, relativeTo: root).absoluteURL.standardizedFileURL
            guard let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .audio),
                  !type.conforms(to: .midi), !type.conforms(to: .m3uPlaylist),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  FileManager.default.isReadableFile(atPath: file.path) else {
                skip(index, reason: "Unavailable or unsupported file")
                continue
            }
            let onDisk = Self.diskPath(file) ?? file.path
            if seen.insert(onDisk).inserted {
                // Prefer the library's own URL. Otherwise only correct letter case and keep symlinks as given.
                let match = known[file.path] ?? knownOnDisk[onDisk]
                    ?? (onDisk.caseInsensitiveCompare(file.path) == .orderedSame ? URL(filePath: onDisk) : file)
                found.append(match)
                matchedCues[match] = djayCues[file]
            } else {
                repeats += 1
                skip(index, reason: "Repeated file")
            }
        }
        skippedEntries = issues
        files = found
        djayCues = matchedCues
        duplicates = repeats
        skipped = paths.count - found.count - repeats
    }

    /// The path as stored on disk, with its real letter case and symlinks resolved.
    private static func diskPath(_ url: URL) -> String? {
        // A fresh URL avoids stale cached resource values.
        guard let path = try? URL(filePath: url.path).resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
        else { return nil }
        return URL(filePath: path).standardizedFileURL.path
    }

    /// Both observed formats use tagged records with a big-endian byte count.
    private static func serato(_ url: URL) throws -> [String?] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        func records(_ bytes: Data, visit: (String, Data) -> Void) throws {
            var i = bytes.startIndex
            while i < bytes.endIndex {
                guard bytes.endIndex - i >= 8 else { throw ImportError.invalid }
                let tag = String(decoding: bytes[i..<(i + 4)], as: UTF8.self)
                let size = bytes[(i + 4)..<(i + 8)].reduce(0) { $0 * 256 + Int($1) }
                i += 8
                guard size <= bytes.endIndex - i else { throw ImportError.invalid }
                visit(tag, bytes[i..<(i + size)])
                i += size
            }
        }
        var rows: [Data] = []
        var version = false
        try records(data) { tag, body in
            if tag == "vrsn" { version = true }
            if tag == "otrk" { rows.append(body) }
        }
        guard version else { throw ImportError.invalid }
        let field = url.pathExtension.lowercased() == "crate" ? "ptrk" : "pfil"
        return try rows.map { row in
            var path: String?
            try records(row) { tag, value in
                if tag == field, value.count.isMultiple(of: 2) {
                    path = String(data: value, encoding: .utf16BigEndian)
                }
            }
            return path
        }
    }

    private static func djay(_ url: URL, cues: inout [URL: [Int: Double]]) throws -> [String?] {
        // Keep SQLite's shared-memory files entirely outside the source package.
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let copy = folder.appending(path: "MediaLibrary.db")
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw ImportError.invalid }
        try fm.copyItem(at: url, to: copy)
        if fm.fileExists(atPath: url.path + "-wal") {
            guard try URL(filePath: url.path + "-wal").resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else { throw ImportError.invalid }
            try fm.copyItem(atPath: url.path + "-wal", toPath: copy.path + "-wal")
        }
        // SQLite must be able to create a missing WAL file, even if the source was read-only.
        for path in [copy.path, copy.path + "-wal"] where fm.fileExists(atPath: path) {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw ImportError.invalid }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        // Old or simplified exports may only have file references. Never join by title.
        let hasKey = sqlite3_table_column_metadata(db, nil, "database2", "key", nil, nil, nil, nil, nil) == SQLITE_OK
        let query = hasKey ? """
            SELECT location.data, location.key, user.data
            FROM database2 AS location
            LEFT JOIN database2 AS user ON user.collection = 'mediaItemUserData' AND user.key = location.key
            WHERE location.collection = 'localMediaItemLocations' ORDER BY location.rowid
            """ : "SELECT data FROM database2 WHERE collection = 'localMediaItemLocations' ORDER BY rowid"
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { throw ImportError.invalid }
        let marker = Data("file:///".utf8)
        var paths: [String?] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return paths
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(statement, 0) else { paths.append(nil); continue }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                guard let start = data.range(of: marker)?.lowerBound,
                      let raw = String(data: data[start...].prefix(while: { $0 >= 32 }), encoding: .utf8),
                      let file = URL(string: raw), file.isFileURL, file.path != "/" else {
                    paths.append(nil)
                    continue
                }
                paths.append(file.path)
                if hasKey, let key = sqlite3_column_text(statement, 1),
                   sqlite3_column_bytes(statement, 2) <= 1_048_576, let blob = sqlite3_column_blob(statement, 2) {
                    let record = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 2)))
                    let slots = DjayCues.parse(record, id: String(cString: key))
                    if !slots.isEmpty { cues[file.standardizedFileURL] = slots }
                }
            default: throw ImportError.invalid
            }
        }
    }
}

extension ExternalLibrary {
    public var canScanCues: Bool {
        if isDjay { return !djayCues.isEmpty }
        return (source.lastPathComponent == "database V2" || source.pathExtension.lowercased() == "crate")
            && files.contains { $0.pathExtension.lowercased() == "mp3" }
    }

    public func scanCues() async throws -> [URL: [Int: Double]] {
        if isDjay { return djayCues }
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
