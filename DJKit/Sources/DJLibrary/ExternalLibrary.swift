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

    public static func name(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "crate": "Serato · " + url.deletingPathExtension().lastPathComponent
        case "db", "djaymedialibrary": "djay · Local tracks"
        default: "Serato · Library"
        }
    }

    public enum ImportError: LocalizedError {
        case unsupported, invalid, busy
        public var errorDescription: String? {
            switch self {
            case .unsupported: "Choose a Serato .crate, database V2, or a djay Media Library."
            case .invalid: "Could not read this library format. Check the source file and try again."
            case .busy: "Another import is in progress. Try again when it finishes."
            }
        }
    }

    public static func preview(_ url: URL) async throws -> Self {
        try await Task.detached(priority: .utility) { try Self(reading: url) }.value
    }

    private init(reading url: URL) throws {
        guard url.isFileURL else { throw ImportError.unsupported }
        let paths: [String?]
        var root = URL(filePath: "/")
        if url.pathExtension.lowercased() == "crate" || url.lastPathComponent == "database V2" {
            source = url.standardizedFileURL
            paths = try Self.serato(url)
            // A crate on a removable volume can refer to paths relative to that volume.
            let parts = source.pathComponents
            if parts.count >= 5, parts[1] == "Volumes", parts[3] == "_Serato_" {
                root = URL(filePath: "/Volumes").appending(component: parts[2], directoryHint: .isDirectory)
            }
        } else if url.pathExtension.lowercased() == "djaymedialibrary" || url.lastPathComponent == "MediaLibrary.db" {
            source = url.lastPathComponent == "MediaLibrary.db" ? url : url.appending(path: "MediaLibrary.db")
            paths = try Self.djay(source)
        } else {
            throw ImportError.unsupported
        }
        var seen = Set<String>(), found: [URL] = []
        var repeats = 0
        for path in paths {
            guard let path, !path.isEmpty, !path.contains("\0"), !path.contains("://"),
                  !path.split(separator: "/").contains("..") else { continue }
            let file = URL(filePath: path, relativeTo: root).absoluteURL.standardizedFileURL
            guard let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .audio),
                  !type.conforms(to: .midi), !type.conforms(to: .m3uPlaylist),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  FileManager.default.isReadableFile(atPath: file.path) else { continue }
            if seen.insert(file.path).inserted { found.append(file) } else { repeats += 1 }
        }
        files = found
        duplicates = repeats
        skipped = paths.count - found.count - repeats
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

    private static func djay(_ url: URL) throws -> [String?] {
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
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw ImportError.invalid }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = "SELECT data FROM database2 WHERE collection = 'localMediaItemLocations' ORDER BY rowid"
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
            default: throw ImportError.invalid
            }
        }
    }
}
