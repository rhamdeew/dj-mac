import Foundation
import SQLite3

public struct StoreError: LocalizedError {
    let message: String
    public var errorDescription: String? { "Library database error: \(message)" }
}

/// SQLite storage for tracks. Use from one thread at a time.
final class LibraryStore {
    private enum Value {
        case int(Int64), double(Double), text(String), null
    }

    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// - Parameter path: a file path, or ":memory:" for a temporary library.
    init(path: String) throws {
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            let error = lastError
            sqlite3_close(db)
            db = nil
            throw error
        }
        try run("PRAGMA journal_mode = WAL")
        try run("""
            CREATE TABLE IF NOT EXISTS tracks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                path TEXT NOT NULL UNIQUE,
                title TEXT NOT NULL,
                artist TEXT NOT NULL,
                album TEXT NOT NULL,
                duration REAL NOT NULL,
                bpm REAL,
                bpm_source TEXT,
                analyzed INTEGER NOT NULL DEFAULT 0,
                first_beat REAL,
                musical_key INTEGER, energy INTEGER, genre TEXT,
                explicit INTEGER NOT NULL DEFAULT 0
            )
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS hot_cues (
                track_id INTEGER NOT NULL,
                slot INTEGER NOT NULL,
                seconds REAL NOT NULL,
                PRIMARY KEY (track_id, slot)
            )
            """)
        try run("CREATE TABLE IF NOT EXISTS mix_history (id INTEGER PRIMARY KEY, payload TEXT NOT NULL)")
        try run("""
            CREATE TABLE IF NOT EXISTS imported_tracks (
                source TEXT NOT NULL, position INTEGER NOT NULL, track_id INTEGER NOT NULL,
                PRIMARY KEY (source, position)
            )
            """)
        try run("CREATE INDEX IF NOT EXISTS imported_track_id ON imported_tracks(track_id)")
        // Libraries from before beat grids: add the column and analyze every track again.
        var columns: Set<String> = []
        try run("SELECT name FROM pragma_table_info('tracks')") { columns.insert(String(cString: sqlite3_column_text($0, 0))) }
        if !columns.contains("explicit") { try run("ALTER TABLE tracks ADD COLUMN explicit INTEGER NOT NULL DEFAULT 0") }
        if !columns.contains("energy") || !columns.contains("genre") {
            try transaction {
                if !columns.contains("energy") { try run("ALTER TABLE tracks ADD COLUMN energy INTEGER") }
                if !columns.contains("genre") { try run("ALTER TABLE tracks ADD COLUMN genre TEXT") }
                try run("UPDATE tracks SET analyzed = 0")
            }
        }
        if !columns.contains("first_beat") {
            try transaction {
                try run("ALTER TABLE tracks ADD COLUMN first_beat REAL")
                try run("UPDATE tracks SET analyzed = 0")
            }
        }
        if !columns.contains("musical_key") {
            try transaction {
                try run("ALTER TABLE tracks ADD COLUMN musical_key INTEGER")
                try run("UPDATE tracks SET analyzed = 0")
            }
        }
    }

    deinit { sqlite3_close(db) }

    func importedLists() throws -> [String: [Track.ID]] {
        var lists: [String: [Track.ID]] = [:]
        try run("SELECT source, track_id FROM imported_tracks ORDER BY source, position") { row in
            lists[String(cString: sqlite3_column_text(row, 0)), default: []].append(sqlite3_column_int64(row, 1))
        }
        return lists
    }

    func replaceList(_ source: String, ids: [Track.ID], cues: [Track.ID: [Int: Double]] = [:]) throws {
        try transaction {
            try run("DELETE FROM imported_tracks WHERE source = ?", [.text(source)])
            for (position, id) in ids.enumerated() {
                try run("INSERT INTO imported_tracks VALUES (?, ?, ?)", [.text(source), .int(Int64(position)), .int(id)])
                for (slot, seconds) in cues[id] ?? [:] {
                    try run("INSERT OR IGNORE INTO hot_cues (track_id, slot, seconds) VALUES (?, ?, ?)",
                            [.int(id), .int(Int64(slot)), .double(seconds)])
                }
            }
        }
    }

    func history() throws -> String? {
        var value: String?
        try run("SELECT payload FROM mix_history WHERE id = 1") { value = String(cString: sqlite3_column_text($0, 0)) }
        return value
    }

    func saveHistory(_ payload: String) throws {
        try run("INSERT OR REPLACE INTO mix_history (id, payload) VALUES (1, ?)", [.text(payload)])
    }

    func all() throws -> [Track] {
        var cues: [Track.ID: [Int: Double]] = [:]
        try run("SELECT track_id, slot, seconds FROM hot_cues") { row in
            cues[sqlite3_column_int64(row, 0), default: [:]][Int(sqlite3_column_int64(row, 1))] = sqlite3_column_double(row, 2)
        }
        var tracks: [Track] = []
        try run("SELECT id, path, title, artist, album, duration, bpm, bpm_source, analyzed, first_beat, musical_key, energy, genre, explicit FROM tracks") { row in
            func text(_ column: Int32) -> String { sqlite3_column_text(row, column).map { String(cString: $0) } ?? "" }
            var track = Track(
                id: sqlite3_column_int64(row, 0), url: URL(filePath: text(1)),
                title: text(2), artist: text(3), album: text(4), duration: sqlite3_column_double(row, 5),
                bpm: sqlite3_column_type(row, 6) == SQLITE_NULL ? nil : sqlite3_column_double(row, 6),
                bpmSource: BPMSource(rawValue: text(7)),
                firstBeat: sqlite3_column_type(row, 9) == SQLITE_NULL ? nil : sqlite3_column_double(row, 9),
                isAnalyzed: sqlite3_column_int(row, 8) != 0)
            if sqlite3_column_type(row, 10) != SQLITE_NULL {
                track.key = MusicalKey(rawValue: Int(sqlite3_column_int(row, 10)))
            }
            if sqlite3_column_type(row, 11) != SQLITE_NULL { track.energy = Int(sqlite3_column_int(row, 11)) }
            track.genre = text(12)
            track.isExplicit = sqlite3_column_int(row, 13) != 0
            track.hotCues = cues[track.id] ?? [:]
            tracks.append(track)
        }
        return tracks
    }

    /// Returns the tracks with their new ids.
    func insert(_ tracks: [Track]) throws -> [Track] {
        try transaction {
            try tracks.map { track in
                try run(
                    """
                    INSERT INTO tracks (path, title, artist, album, duration, bpm, bpm_source, analyzed, first_beat, musical_key, energy, genre)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [.text(track.url.path), .text(track.title), .text(track.artist), .text(track.album),
                     .double(track.duration)] + Self.analysisValues(track))
                var saved = track
                saved.id = sqlite3_last_insert_rowid(db)
                return saved
            }
        }
    }

    func updateAnalysis(_ tracks: [Track]) throws {
        try transaction {
            for track in tracks {
                try run("UPDATE tracks SET bpm = ?, bpm_source = ?, analyzed = ?, first_beat = ?, musical_key = ?, energy = ?, genre = ? WHERE id = ?",
                        Self.analysisValues(track) + [.int(track.id)])
            }
        }
    }

    func setExplicit(_ isExplicit: Bool, for ids: Set<Track.ID>) throws {
        try transaction {
            for id in ids { try run("UPDATE tracks SET explicit = ? WHERE id = ?", [.int(isExplicit ? 1 : 0), .int(id)]) }
        }
    }

    /// - Parameter seconds: nil clears the slot.
    func setHotCue(_ slot: Int, _ seconds: Double?, for id: Track.ID) throws {
        if let seconds {
            try run("INSERT OR REPLACE INTO hot_cues (track_id, slot, seconds) VALUES (?, ?, ?)",
                    [.int(id), .int(Int64(slot)), .double(seconds)])
        } else {
            try run("DELETE FROM hot_cues WHERE track_id = ? AND slot = ?", [.int(id), .int(Int64(slot))])
        }
    }

    func delete(_ ids: Set<Track.ID>) throws {
        try transaction {
            for id in ids {
                try run("DELETE FROM tracks WHERE id = ?", [.int(id)])
                try run("DELETE FROM hot_cues WHERE track_id = ?", [.int(id)])
                try run("DELETE FROM imported_tracks WHERE track_id = ?", [.int(id)])
            }
        }
    }

    private static func analysisValues(_ track: Track) -> [Value] {
        [track.bpm.map(Value.double) ?? .null, track.bpmSource.map { .text($0.rawValue) } ?? .null,
         .int(track.isAnalyzed ? 1 : 0), track.firstBeat.map(Value.double) ?? .null,
         track.key.map { .int(Int64($0.rawValue)) } ?? .null,
         track.energy.map { .int(Int64($0)) } ?? .null, .text(track.genre)]
    }

    private var lastError: StoreError { StoreError(message: String(cString: sqlite3_errmsg(db))) }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try run("BEGIN")
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func run(_ sql: String, _ values: [Value] = [], row: ((OpaquePointer) -> Void)? = nil) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw lastError }
        defer { sqlite3_finalize(statement) }
        for (index, value) in zip(Int32(1)..., values) {
            switch value {
            case let .int(value): sqlite3_bind_int64(statement, index, value)
            case let .double(value): sqlite3_bind_double(statement, index, value)
            case let .text(value): sqlite3_bind_text(statement, index, value, -1, Self.transient)
            case .null: sqlite3_bind_null(statement, index)
            }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row?(statement)
            case SQLITE_DONE: return
            default: throw lastError
            }
        }
    }
}
