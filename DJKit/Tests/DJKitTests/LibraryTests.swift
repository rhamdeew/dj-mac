import AVFoundation
import Foundation
import DJRemote
import DJLink
import SQLite3
import Testing
@testable import DJAudio
@testable import DJCore
@testable import DJLibrary

/// Kick on each beat, hi-hat between beats, snare on 2 and 4.
private func drums(bpm: Double, seconds: Double = 40, leadIn: Double = 0, to url: URL) throws {
    let rate = 44_100.0
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    let count = Int(seconds * rate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
    buffer.frameLength = AVAudioFrameCount(count)
    let out = buffer.floatChannelData![0]
    var noise = SystemRandomNumberGenerator()
    for i in 0..<count {
        let time = Double(i) / rate - leadIn
        guard time >= 0 else { out[i] = 0; continue }
        let beat = time * bpm / 60
        let sinceBeat = beat.truncatingRemainder(dividingBy: 1) * 60 / bpm
        let sinceOff = (beat + 0.5).truncatingRemainder(dividingBy: 1) * 60 / bpm
        let hiss = Float.random(in: -1...1, using: &noise)
        var x = 0.6 * Float(sin(2 * .pi * 55 * sinceBeat) * exp(-sinceBeat * 12))
        x += 0.12 * hiss * Float(exp(-sinceOff * 60))
        if Int(beat) % 2 == 1 { x += 0.3 * hiss * Float(exp(-sinceBeat * 25)) }
        out[i] = x
    }
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
}

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "djmac-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

@MainActor
struct LibraryTests {
    @Test func seratoMP3CuesAreBoundedAndUseSeconds() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "markers.mp3")
        func cue(_ slot: UInt8) -> Data {
            Data("CUE\0".utf8) + Data([0, 0, 0, 13, 0, slot, 0, 0, 4, 226, 0, 255, 0, 0, 0, 0, 0])
        }
        let markers = Data([1, 1]) + cue(1) + cue(5) + Data([0])
        #expect(SeratoCues.parse(markers) == [1: 1.25])
        #expect(SeratoCues.parse(markers.dropLast(4)).isEmpty)
        #expect(SeratoCues.parse(Data([1, 1, 65, 0, 255, 255, 255, 255])).isEmpty)
        var object = Data("\0application/octet-stream\0\0Serato Markers2\0\u{1}\u{1}".utf8)
        object += markers.base64EncodedData(options: .lineLength64Characters)
        object += Data(count: 160)
        func size(_ n: Int, syncSafe: Bool) -> [UInt8] {
            let base = syncSafe ? 128 : 256
            return [0, 0, UInt8(n / base), UInt8(n % base)]
        }
        for version: UInt8 in [2, 3, 4] {
            var frame = Data((version == 2 ? "GEO" : "GEOB").utf8)
            frame += size(object.count, syncSafe: version == 4).suffix(version == 2 ? 3 : 4)
            if version != 2 { frame += Data([0, 0]) }
            frame += object
            let tag = Data("ID3".utf8) + Data([version, 0, 0]) + Data(size(frame.count, syncSafe: true)) + frame
            try tag.write(to: file)
            #expect(try SeratoCues.read(file) == [1: 1.25])
            try tag.dropLast().write(to: file)
            #expect(try SeratoCues.read(file).isEmpty)
        }
    }

    @Test func seratoListsKeepOrderAndManualEdits() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appending(path: "Ламбада.aiff")
        let second = folder.appending(path: "Another track.aiff")
        for file in [first, second] {
            try FileManager.default.copyItem(at: URL(filePath: "/System/Library/Sounds/Glass.aiff"), to: file)
        }
        let path = folder.appending(path: "test.sqlite").path
        let crate = folder.appending(path: "My list.crate")
        func record(_ key: String, _ bytes: Data) -> Data {
            var count = UInt32(bytes.count).bigEndian
            return Data(key.utf8) + withUnsafeBytes(of: &count) { Data($0) } + bytes
        }
        func list(_ urls: [URL], key: String = "ptrk") -> Data {
            var data = record("vrsn", Data("test".utf8))
            for file in urls {
                let name = String(file.path.dropFirst())
                data += record("otrk", record(key, name.data(using: .utf16BigEndian)!))
            }
            return data
        }
        let data = list([second, first, second, folder.appending(path: "missing.mp3"), crate])
        try data.write(to: crate)
        let preview = try await ExternalLibrary.preview(crate)
        #expect(preview.files == [second, first])
        #expect(preview.skipped == 2 && preview.duplicates == 1)
        let library = try Library(path: path)
        try await library.importList(preview)
        await library.waitForAnalysis()
        let id = try #require(library.track(at: first)?.id)
        let other = try #require(library.track(at: second)?.id)
        #expect(library.importedLists[preview.id] == [other, id])
        library.setBPM(124, for: id)
        library.setHotCue(0, 0.3, for: id)
        try list([first, second]).write(to: crate)
        let cues: [URL: [Int: Double]] = [
            first: [0: 0.1, 1: 0.4, 2: -1, 3: 600, 4: 0.8],
            second: [0: 0, 3: 0.6],
        ]
        try await library.importList(ExternalLibrary.preview(crate), cues: cues)
        #expect(library.track(id)?.hotCues == [0: 0.3, 1: 0.4])
        #expect(library.track(other)?.hotCues == [0: 0, 3: 0.6])
        let reopened = try Library(path: path)
        #expect(reopened.tracks.count == 2 && reopened.importedLists[preview.id] == [id, other])
        #expect(reopened.track(id)?.bpm == 124 && reopened.track(id)?.hotCues == [0: 0.3, 1: 0.4])
        reopened.remove([other])
        #expect(reopened.importedLists[preview.id] == [id])
        reopened.removeList(preview.id)
        #expect(reopened.importedLists.isEmpty && reopened.track(id) != nil)
        let db = folder.appending(path: "database V2")
        try list([first], key: "pfil").write(to: db)
        let dbPreview = try await ExternalLibrary.preview(db)
        #expect(dbPreview.files == [first])
        try data.dropLast().write(to: crate)
        await #expect(throws: ExternalLibrary.ImportError.self) { try await ExternalLibrary.preview(crate) }
    }

    /// Small TSAF v3 archive with a start marker, numbered cues and an unrelated data field.
    private func cueArchive() -> Data {
        var data = Data("TSAF".utf8) + Data([3, 0, 3, 0]) + Data(count: 12)
        func text(_ value: String) {
            data.append(8)
            data.append(contentsOf: value.utf8)
            data.append(0)
        }
        func word(_ value: UInt32) {
            while data.count % 4 != 0 { data.append(0) }
            var value = value.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        data.append(0x2B)
        text("ADCMediaItemUserData")
        text("local-track")
        text("uuid")
        data.append(0x2B)
        text("ADCCuePoint") // String reference 3
        data.append(0x13)
        word(Float(0.1).bitPattern)
        text("time")
        data.append(0x2E)
        text("number")
        data.append(0)
        text("startPoint")
        data.append(0x0A)
        word(4)
        for (slot, time): (UInt8, Float) in [(1, 0.75), (4, 0.25), (5, 0.5), (2, .nan)] {
            data += Data([0x2B, 5, 3, 0x13])
            word(time.bitPattern)
            data += Data([5, 4])
            data += slot == 1 ? Data([0x2D]) : Data([0x0F, slot])
            data += Data([5, 5, 0])
        }
        text("cuePoints")
        data.append(0x15)
        word(1)
        data += Data([10, 0, 0, 0])
        text("other")
        data.append(0)
        return data
    }

    @Test func djayCuesRequireMatchingIdentityAndCompleteArchive() {
        let data = cueArchive()
        #expect(DjayCues.parse(data, id: "local-track") == [0: 0.75, 3: 0.25])
        #expect(DjayCues.parse(data, id: "different").isEmpty)
        for length in 0..<data.count {
            #expect(DjayCues.parse(data.prefix(length), id: "local-track").isEmpty)
        }
        var unknown = data
        unknown[4] = 4
        #expect(DjayCues.parse(unknown, id: "local-track").isEmpty)
    }

    @Test func djayCuesRespectOptInAndExistingSlots() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Demo.aiff")
        try FileManager.default.copyItem(at: URL(filePath: "/System/Library/Sounds/Glass.aiff"), to: file)
        let db = folder.appending(path: "MediaLibrary.db")
        var handle: OpaquePointer?
        try #require(sqlite3_open(db.path, &handle) == SQLITE_OK)
        let location = file.absoluteString.utf8.map { String(format: "%02x", $0) }.joined()
        let archive = cueArchive().map { String(format: "%02x", $0) }.joined()
        let sql = """
            CREATE TABLE database2(collection TEXT, key TEXT, data BLOB);
            INSERT INTO database2 VALUES ('localMediaItemLocations','local-track',X'\(location)00');
            INSERT INTO database2 VALUES ('mediaItemUserData','local-track',X'\(archive)');
            """
        let status = sqlite3_exec(handle, sql, nil, nil, nil)
        sqlite3_close(handle)
        try #require(status == SQLITE_OK)
        let preview = try await ExternalLibrary.preview(db)
        #expect(preview.isDjay && preview.canScanCues)
        let library = try Library(path: ":memory:")
        try await library.importList(preview)
        await library.waitForAnalysis()
        let track = try #require(library.track(at: file))
        #expect(track.hotCues.isEmpty)
        let cues = try await preview.scanCues()
        #expect(cues[file] == [0: 0.75, 3: 0.25])
        library.setHotCue(0, 0.5, for: track.id)
        try await library.importList(preview, cues: cues)
        #expect(library.track(track.id)?.hotCues == [0: 0.5, 3: 0.25])
    }

    @Test func djayCSVKeepsOrderAndSkipsAmbiguousOrRemoteEntries() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appending(path: "Лето, live.aiff")
        let b = folder.appending(path: "Second.aiff")
        for file in [a, b] {
            try FileManager.default.copyItem(at: URL(filePath: "/System/Library/Sounds/Glass.aiff"), to: file)
        }
        let csv = folder.appending(path: "Weekend.csv")
        let rows = [
            "Title,Artist,Album,Time,BPM,Key,URL",
            "\"Live, \"\"2024\"\"\",Band,,,,,\"\(a.absoluteString)\"",
            "Track,Band,,,,,",
            "Same,Band,,,,,",
            "Track,Band,,,,,https://example.com/song.mp3",
            "Track,Band,,,,,file://remote/music/song.mp3",
            "Duplicate,Band,,,,,\"\(a.path)\"",
        ]
        let content = "\u{feff}" + rows.joined(separator: "\r\n")
        try content.write(to: csv, atomically: true, encoding: .utf8)
        func track(_ url: URL, _ title: String) -> Track {
            Track(url: url, title: title, artist: "BAND", album: "", duration: 1, bpm: nil, bpmSource: nil, isAnalyzed: true)
        }
        let tracks = [track(b, "Track"), track(a, "Same"), track(b, "Same")]
        let preview = try await ExternalLibrary.preview(csv, matching: tracks)
        #expect(preview.name == "djay · Weekend")
        #expect(preview.files == [a, b] && preview.skipped == 3 && preview.duplicates == 1)
        #expect(preview.skippedEntries.count == 4)
        #expect(preview.skippedEntries.first?.contains("Multiple library matches") == true)
        #expect(preview.skippedEntries.last?.contains("Repeated file") == true)
        let library = try Library(path: ":memory:")
        try await library.importList(preview)
        await library.waitForAnalysis()
        let ids = try #require(library.importedLists[preview.id])
        #expect(ids.compactMap { library.track($0)?.url } == [a, b])
        try "Title;Artist\nTrack;Band".write(to: csv, atomically: true, encoding: .utf16)
        let utf16 = try await ExternalLibrary.preview(csv, matching: tracks)
        #expect(utf16.files == [b])
        try "Bad,Columns\n1,2".write(to: csv, atomically: true, encoding: .utf8)
        await #expect(throws: ExternalLibrary.ImportError.self) { try await ExternalLibrary.preview(csv) }
    }

    @Test func djayCSVKeepsGoodRowsAroundBadOnes() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["a", "b", "c", "d"].map { folder.appending(path: $0 + ".aiff") }
        for file in files {
            try FileManager.default.copyItem(at: URL(filePath: "/System/Library/Sounds/Glass.aiff"), to: file)
        }
        let csv = folder.appending(path: "Mixed.csv")
        let rows = [
            "Title,Artist,URL,Path",
            "12\" Mix,Band,,\(files[0].path)",
            "Short,Band",
            "Extra,Band,,\(files[3].path),oops",
            "\"Heroes\" Live,Band,\(files[1].absoluteString),",
            "",
            "\"Unclosed,Band,,\(files[2].path)",
            "\"Two\nlines\",Band,,\(files[3].path)",
        ]
        try rows.joined(separator: "\n").write(to: csv, atomically: true, encoding: .utf8)
        let short = Track(url: files[2], title: "Short", artist: "Band", album: "", duration: 1,
                          bpm: nil, bpmSource: nil, isAnalyzed: true)
        let preview = try await ExternalLibrary.preview(csv, matching: [short])
        #expect(preview.files == [files[0], files[2], files[1], files[3]])
        #expect(preview.skipped == 1 && preview.duplicates == 1)
        #expect(preview.skippedEntries.first == "#3 Extra — Band · Too many columns")
    }

    @Test func importReusesTracksWhenLetterCaseDiffers() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "House/Song.aiff")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/System/Library/Sounds/Glass.aiff"), to: file)
        let other = folder.appending(path: "house/song.aiff")
        // Case-sensitive volumes treat these as different files.
        guard FileManager.default.fileExists(atPath: other.path) else { return }
        let csv = folder.appending(path: "Case.csv")
        try "Path\n\(other.path)\n\(file.path)".write(to: csv, atomically: true, encoding: .utf8)
        let fresh = try await ExternalLibrary.preview(csv)
        #expect(fresh.files.map(\.path) == [file.path] && fresh.duplicates == 1)
        // The library may hold either spelling.
        for stored in [file, other] {
            let library = try Library(path: ":memory:")
            await library.importFiles([stored])
            await library.waitForAnalysis()
            let track = try #require(library.tracks.first)
            let preview = try await ExternalLibrary.preview(csv, matching: library.tracks)
            #expect(preview.files == [track.url])
            try await library.importList(preview)
            #expect(library.tracks.count == 1 && library.importedLists[preview.id] == [track.id])
        }
    }

    @Test func djayReadsWALDatabaseWithoutWALFile() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Song.aiff")
        try FileManager.default.copyItem(at: URL(filePath: "/System/Library/Sounds/Glass.aiff"), to: file)
        let live = folder.appending(path: "live.db")
        var handle: OpaquePointer?
        try #require(sqlite3_open(live.path, &handle) == SQLITE_OK)
        let hex = file.absoluteString.utf8.map { String(format: "%02x", $0) }.joined()
        let sql = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE database2(collection TEXT, data BLOB);
            INSERT INTO database2 VALUES ('localMediaItemLocations', X'\(hex)00');
            PRAGMA wal_checkpoint(TRUNCATE);
            """
        let status = sqlite3_exec(handle, sql, nil, nil, nil)
        sqlite3_close(handle)
        try #require(status == SQLITE_OK)
        // Copy only the database, as in a backup, and make it read-only.
        let db = folder.appending(path: "MediaLibrary.db")
        try FileManager.default.copyItem(at: live, to: db)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: db.path)
        let before = try Data(contentsOf: db)
        #expect(before[18] == 2) // WAL format
        #expect(try await ExternalLibrary.preview(db).files == [file])
        #expect(try Data(contentsOf: db) == before)
        #expect(!FileManager.default.fileExists(atPath: db.path + "-wal"))
    }

    @Test func djayReadsOnlyLocalFileReferences() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Тест track.aiff")
        try FileManager.default.copyItem(at: URL(filePath: "/System/Library/Sounds/Glass.aiff"), to: file)
        let db = folder.appending(path: "MediaLibrary.db")
        var handle: OpaquePointer?
        try #require(sqlite3_open(db.path, &handle) == SQLITE_OK)
        let hex = file.absoluteString.utf8.map { String(format: "%02x", $0) }.joined()
        let sql = """
            CREATE TABLE database2(collection TEXT, data BLOB);
            INSERT INTO database2 VALUES ('localMediaItemLocations', X'0102\(hex)00');
            INSERT INTO database2 VALUES ('globalMediaItemLocations', X'\(hex)00');
            INSERT INTO database2 VALUES ('localMediaItemLocations', X'00');
            """
        let status = sqlite3_exec(handle, sql, nil, nil, nil)
        sqlite3_close(handle)
        try #require(status == SQLITE_OK)
        let before = try Data(contentsOf: db)
        let result = try await ExternalLibrary.preview(db)
        #expect(result.files == [file] && result.skipped == 1 && result.duplicates == 0)
        #expect(try Data(contentsOf: db) == before)
    }

    @Test func smartPlaylistMembershipFollowsMetadata() {
        var track = Track(url: URL(filePath: "/demo"), title: "Test", artist: "", album: "",
                          duration: 10, bpm: 129.9, bpmSource: .manual, isAnalyzed: false)
        #expect(SmartPlaylist.tempo(120).includes(track))
        #expect(!SmartPlaylist.energy(8).includes(track))
        track.bpm = 130
        track.genre = "Trance, Club / House"
        track.energy = 8
        track.key = MusicalKey(rawValue: 0)
        #expect(!SmartPlaylist.tempo(120).includes(track))
        #expect(SmartPlaylist.energy(8).includes(track))
        #expect(SmartPlaylist.genre("Club").includes(track))
        #expect(SmartPlaylist.key("8B").includes(track))
    }

    @Test func energyTracksDensityAndIgnoresSilence() throws {
        var input = BPMDetector.Onsets(rate: 100, delay: 0)
        input.loudness = [0]
        input.full = Array(repeating: 0, count: 1000)
        #expect(BPMDetector.energy(input, bpm: 120) == nil)
        input.loudness = [0.2, 0.6]
        let slow = try #require(BPMDetector.energy(input, bpm: 90))
        for i in stride(from: 10, to: 990, by: 12) { input.full[i] = 4 }
        let busy = try #require(BPMDetector.energy(input, bpm: 140))
        #expect(busy > slow && busy <= 10)
    }

    @Test func repairsConfirmedCyrillicOnly() throws {
        let url = URL(filePath: "/music/04. Техномафия.mp3")
        #expect(TrackTags.repairedTitle("Òåõíîìàôèÿ", url: url) == "Техномафия")
        #expect(TrackTags.repairedTitle("Beyoncé", url: url) == "Beyoncé")
        #expect(TrackTags.repairedTitle("Техномафия", url: url) == "Техномафия")
        #expect(TrackTags.repairedTitle("Ñíåã", url: URL(filePath: "/11. Снег.mp3")) == "Снег")
    }

    @Test func redetectDiscardsRunningTaggedAnalysis() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "wrong-tag.caf")
        try drums(bpm: 124, seconds: 20, to: url)
        let path = folder.appending(path: "library.sqlite").path
        let track = Track(url: url, title: "Test", artist: "", album: "", duration: 20,
                          bpm: 100, bpmSource: .tag, isAnalyzed: false)
        let id = try LibraryStore(path: path).insert([track])[0].id
        let library = try Library(path: path)
        library.analyzeMissing()
        // Let the already scheduled main-actor task snapshot the tagged tempo.
        await Task { @MainActor in }.value
        library.redetectBPM([id])
        await library.waitForAnalysis()
        let saved = try #require(try Library(path: path).track(id))
        #expect(saved.bpm == 124 && saved.bpmSource == .detected)
        #expect(saved.firstBeat != nil && !library.analyzing.isActive)
    }

    @Test func unavailableTrackKeepsKeyAndRetriesAfterReopen() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "library.sqlite").path
        let url = folder.appending(path: "offline.caf")
        var track = Track(url: url, title: "Test", artist: "", album: "", duration: 20,
                          bpm: nil, bpmSource: nil, isAnalyzed: false)
        track.key = MusicalKey(rawValue: 9)
        let id = try LibraryStore(path: path).insert([track])[0].id
        let library = try Library(path: path)
        library.analyzeMissing()
        await library.waitForAnalysis()
        #expect(library.track(id)?.key == track.key && library.track(id)?.isAnalyzed == false)
        #expect(library.analyzing.done == 1 && !library.analyzing.isActive)
        let reopened = try Library(path: path)
        #expect(reopened.track(id)?.key == track.key)
        try drums(bpm: 120, seconds: 20, to: url)
        reopened.analyzeMissing()
        await reopened.waitForAnalysis()
        #expect(reopened.track(id)?.bpm == 120 && reopened.track(id)?.isAnalyzed == true)
    }

    @Test func keyColumnFollowsCamelotOrder() {
        var track = Track(url: URL(filePath: "/test"), title: "", artist: "", album: "", duration: 0,
                          bpm: nil, bpmSource: nil, isAnalyzed: false)
        let tracks = (0..<24).map { value in
            track.key = MusicalKey(rawValue: value)
            return track
        }
        let sorted = tracks.sorted { $0.sortKey < $1.sortKey }.compactMap { $0.key?.wheel }
        #expect(sorted == (1...12).flatMap { ["\($0)A", "\($0)B"] })
    }

    @Test func keyDetectionAndCompatibility() throws {
        let detector = try #require(KeyDetector())
        // Independent frequency probes, each in its own FFT frame.
        for hz in [261.63, 329.63, 392.0] {
            detector.add((0..<16_384).map { Float(sin(2 * .pi * hz * Double($0) / 44_100)) }, rate: 44_100)
        }
        let c = try #require(detector.key)
        #expect(c.name == "C" && c.wheel == "8B")
        let am = try #require(KeyDetector.estimate([3, 0, 0, 0, 4, 0, 0, 0, 0, 5, 0, 0]))
        #expect(am.name == "Am" && am.wheel == "8A" && c.matches(am))
        #expect(c.matches(MusicalKey(rawValue: 7)!))
        #expect(!c.matches(MusicalKey(rawValue: 6)!))
        #expect(MusicalKey(rawValue: 4)!.matches(MusicalKey(rawValue: 11)!)) // 12B to 1B
        #expect(KeyDetector.estimate(Array(repeating: 1, count: 12)) == nil)
        #expect(KeyDetector.estimate(Array(repeating: 0, count: 12)) == nil)
    }

    @Test func musicalKeySurvivesLibraryUpdates() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "keys.sqlite").path
        let store = try LibraryStore(path: path)
        var track = Track(url: folder.appending(path: "test.caf"), title: "Test", artist: "", album: "",
                          duration: 60, bpm: 120, bpmSource: .manual, firstBeat: 0.3, isAnalyzed: true)
        track.key = MusicalKey(rawValue: 0)
        track.energy = 8
        track.genre = "House"
        let id = try store.insert([track])[0].id
        let library = try Library(path: path)
        library.setBPM(124, for: id)
        let saved = try #require(try Library(path: path).track(id))
        #expect(saved.energy == 8 && saved.genre == "House")
        #expect(saved.key == track.key && saved.firstBeat == 0.3 && saved.bpm == 124)
    }

    @Test func explicitMarksSurviveAnalysisAndRelaunch() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "explicit.sqlite").path
        do { // a library from before the mark
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            sqlite3_open(path, &db)
            #expect(sqlite3_exec(db, """
                CREATE TABLE tracks (id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL UNIQUE, title TEXT NOT NULL,
                    artist TEXT NOT NULL, album TEXT NOT NULL, duration REAL NOT NULL, bpm REAL, bpm_source TEXT,
                    analyzed INTEGER NOT NULL DEFAULT 0, first_beat REAL, musical_key INTEGER, energy INTEGER, genre TEXT);
                INSERT INTO tracks (path, title, artist, album, duration, bpm, analyzed) VALUES
                    ('/a', 'A', '', '', 60, 120, 1), ('/b', 'B', '', '', 60, 120, 1);
                """, nil, nil, nil) == SQLITE_OK)
        }
        let library = try Library(path: path)
        #expect(library.tracks.map(\.isExplicit) == [false, false] && library.tracks.allSatisfy(\.isAnalyzed))
        library.setExplicit(true, for: [1])
        library.setBPM(124, for: 1)
        #expect(library.error == nil)
        let reopened = try Library(path: path)
        #expect(reopened.track(1)?.isExplicit == true && reopened.track(1)?.bpm == 124 && reopened.track(2)?.isExplicit == false)

        let server = AgentServer(dj: DJController(engine: try MixEngine(offline: true), library: reopened))
        var args = AgentRequest.Arguments()
        let all = await server.handle(AgentRequest(tool: "search_library", arguments: args))
        #expect(all.text.contains(#""total":2"#) && all.text.contains(#""explicit":true"#))
        args.exclude_explicit = true
        let clean = await server.handle(AgentRequest(tool: "search_library", arguments: args))
        #expect(clean.text.contains(#""total":1"#) && clean.text.contains(#""title":"B""#) && !clean.text.contains("explicit"))
        reopened.setExplicit(false, for: [1])
        #expect(try Library(path: path).track(1)?.isExplicit == false)
    }

    @Test(arguments: [85.0, 93.5, 100, 124, 128, 140]) func detectsBPM(bpm: Double) throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "drums.caf")
        try drums(bpm: bpm, leadIn: 1.3, to: url)
        let found = try #require(try BPMDetector.detect(url: url))
        #expect(abs(found.bpm - bpm) < 0.1, "found \(found)")
        #expect(abs(found.firstBeat - 1.3) < 0.01, "found \(found)")
    }

    /// Accents three half beats apart, as in much dance music, must not win over the beat itself.
    @Test(arguments: [79.8, 90.15, 145.3, 160.3]) func syncopationDoesNotMisleadTheTempo(bpm: Double) throws {
        var envelope = [Float](repeating: 0, count: 18_000)
        func hit(_ beat: Double, _ level: Float) {
            let at = beat * 6000 / bpm, index = Int(at)
            guard index + 1 < envelope.count else { return }
            envelope[index] += level * Float(1 - at + Double(index))
            envelope[index + 1] += level * Float(at - Double(index))
        }
        for beat in 0..<Int(180 * bpm / 60) { hit(Double(beat), 0.6) }
        for bar in 0..<Int(180 * bpm / 240) { for beat in [0, 1.5, 3] { hit(Double(bar) * 4 + beat, 1.5) } }
        let found = try #require(BPMDetector.tempo(envelope: envelope, rate: 100))
        let octave = log2(found / bpm)
        #expect(abs(octave - octave.rounded()) < 0.001, "found \(found)")
    }

    @Test func roundedTagsAreCorrectedWithinReason() throws {
        var envelope = [Float](repeating: 0, count: 18_000)
        for beat in 0..<400 { envelope[Int((Double(beat) * 6000 / 135.25).rounded())] = 1 }
        #expect(abs(BPMDetector.corrected(tag: 135, envelope: envelope, rate: 100) - 135.25) < 0.02)
        #expect(abs(BPMDetector.corrected(tag: 120, envelope: envelope, rate: 100) - 120) < 1.1) // never far from the tag
    }

    @Test func silenceHasNoBPM() {
        #expect(BPMDetector.tempo(envelope: Array(repeating: 0, count: 5000), rate: 100) == nil)
        #expect(BPMDetector.tempo(envelope: [], rate: 100) == nil)
    }

    @Test func importsFoldersOnceAndPersists() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sub = folder.appending(path: "Sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try drums(bpm: 120, seconds: 20, to: folder.appending(path: "Café Nights.caf"))
        try drums(bpm: 100, seconds: 20, to: sub.appending(path: "Deep Blue.caf"))
        try Data("x".utf8).write(to: folder.appending(path: "cover.jpg"))
        let database = folder.appending(path: "library.sqlite").path

        let library = try Library(path: database)
        await library.importFiles([folder])
        await library.importFiles([folder, sub])
        await library.waitForAnalysis()
        #expect(library.error == nil)
        #expect(library.tracks.count == 2)
        #expect(!library.importing.isActive && !library.analyzing.isActive)
        #expect(library.search("cafe").map(\.bpm) == [120])
        #expect(library.search("BLUE deep").map(\.bpm) == [100])
        #expect(library.search("deep nights").isEmpty)

        let id = library.search("deep")[0].id
        library.setBPM(50, for: id)
        library.setBPM(9999, for: id)
        library.setHotCue(2, 1.5, for: id)
        library.remove([library.search("cafe")[0].id])

        let reopened = try Library(path: database)
        #expect(reopened.tracks == library.tracks)
        #expect(reopened.tracks.map(\.bpm) == [50])
        #expect(reopened.tracks[0].bpmSource == .manual)
        #expect(reopened.tracks[0].hotCues == [2: 1.5])

        reopened.redetectBPM([id])
        await reopened.waitForAnalysis()
        #expect(reopened.track(id)?.bpm == 100)
        #expect(reopened.track(id)?.hotCues == [2: 1.5])
    }

    @Test func upgradesOldDatabase() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "old.sqlite").path
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, """
            CREATE TABLE tracks (id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL UNIQUE, title TEXT NOT NULL,
                artist TEXT NOT NULL, album TEXT NOT NULL, duration REAL NOT NULL, bpm REAL, bpm_source TEXT,
                analyzed INTEGER NOT NULL DEFAULT 0);
            INSERT INTO tracks VALUES (7, '/x.mp3', 'X', '', '', 60, 123.5, 'manual', 1);
            """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let library = try Library(path: path)
        let track = try #require(library.track(7))
        #expect(track.bpm == 123.5 && track.bpmSource == .manual)
        #expect(!track.isAnalyzed && track.firstBeat == nil)
        library.setFirstBeat(0.25, for: 7)
        #expect(try Library(path: path).track(7)?.beatGrid == BeatGrid(bpm: 123.5, firstBeat: 0.25))
    }

    @Test func tappingSetsTrackBPM() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "a.caf")
        try drums(bpm: 100, seconds: 20, to: url)
        let library = try Library(path: ":memory:")
        await library.importFiles([url])
        await library.waitForAnalysis()
        let dj = DJController(engine: try MixEngine(offline: true), library: library)
        dj.send(.load(.a, url))
        await dj.waitForLoad(.a)
        dj.send(.setTempo(.a, 0.05))
        #expect(abs(dj.currentBPM(.a)! - 105) < 0.01)

        // Tapping 126 while playing 5% fast means the track itself is 120.
        let start = ContinuousClock.now
        for i in 0..<8 { dj.tap(.a, at: start + .seconds(60.0 / 126 * Double(i))) }
        #expect(dj.trackBPM(.a) == 120)
        #expect(dj.freeDeck == .b)
    }
}
