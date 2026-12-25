import Foundation
import Observation
import UniformTypeIdentifiers

/// The user's track collection. Files stay where they are; only their details are stored.
@MainActor
@Observable
public final class Library {
    public nonisolated static let bpmRange = 40.0...250.0

    public struct Progress: Sendable, Equatable {
        public var done = 0
        public var total = 0
        public var isActive: Bool { done < total }
    }

    public private(set) var tracks: [Track] = []
    public private(set) var importedLists: [String: [Track.ID]] = [:]
    public private(set) var importing = Progress()
    public private(set) var analyzing = Progress()
    public private(set) var error: String?

    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private var indexByID: [Track.ID: Int] = [:]
    @ObservationIgnored private var idByPath: [String: Track.ID] = [:]
    @ObservationIgnored private var pathsBeingImported: Set<String> = []
    @ObservationIgnored private var analysisQueue: [Track.ID] = []
    @ObservationIgnored private var activeAnalysis: Set<Track.ID> = []
    @ObservationIgnored private var failedAnalysis: Set<Track.ID> = []
    @ObservationIgnored private var analysis: Task<Void, Never>?

    /// - Parameter path: database file, or ":memory:" for a temporary library.
    public init(path: String) throws {
        store = try LibraryStore(path: path)
        tracks = try store.all()
        importedLists = try store.importedLists()
        reindex()
    }

    /// Opens the library in Application Support, creating it if needed.
    public static func standard() throws -> Library {
        let folder = URL.applicationSupportDirectory.appending(path: "DJMac")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try Library(path: folder.appending(path: "library.sqlite").path)
    }

    public func mixHistory() throws -> String? { try store.history() }
    public func saveMixHistory(_ json: String) { attempt { try store.saveHistory(json) } }

    // MARK: Lookup

    public func track(_ id: Track.ID) -> Track? { indexByID[id].map { tracks[$0] } }

    public func track(at url: URL) -> Track? { idByPath[url.standardizedFileURL.path].flatMap(track) }

    /// Tracks containing every word of the query, in any order, ignoring case and accents.
    public func search(_ query: String) -> [Track] {
        let words = Track.fold(query).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return tracks }
        return tracks.filter { track in words.allSatisfy { track.searchKey.contains($0) } }
    }

    // MARK: Import

    /// Adds files, and everything inside folders. Tracks already in the library are skipped.
    public func importFiles(_ urls: [URL]) async {
        let found = await Task.detached { Self.audioFiles(in: urls) }.value
        await importAudio(found)
    }

    /// Keep a source-ordered snapshot, reusing existing tracks and their manual metadata.
    public func importList(_ preview: ExternalLibrary, cues: [URL: [Int: Double]] = [:]) async throws {
        guard !preview.files.isEmpty else { throw ExternalLibrary.ImportError.invalid }
        guard !importing.isActive else { throw ExternalLibrary.ImportError.busy }
        await importAudio(preview.files)
        let ids = preview.files.compactMap { track(at: $0)?.id }
        guard ids.count == preview.files.count else { throw ExternalLibrary.ImportError.invalid }
        // Check again after tag reads. The user may have set cues during the preview.
        var additions: [Track.ID: [Int: Double]] = [:]
        for id in ids {
            guard let track = track(id), let slots = cues[track.url] else { continue }
            additions[id] = slots.filter { slot, seconds in
                (0..<Track.hotCueSlots).contains(slot) && track.hotCues[slot] == nil
                    && seconds >= 0 && seconds < track.duration
            }
        }
        try store.replaceList(preview.id, ids: ids, cues: additions)
        for (id, slots) in additions {
            if let index = indexByID[id] {
                tracks[index].hotCues.merge(slots) { current, _ in current }
            }
        }
        importedLists[preview.id] = ids
    }

    public func removeList(_ source: String) {
        attempt {
            try store.replaceList(source, ids: [])
            importedLists[source] = nil
        }
    }

    private func importAudio(_ found: [URL]) async {
        let new = found.filter { idByPath[$0.path] == nil && !pathsBeingImported.contains($0.path) }
        guard !new.isEmpty else { return }
        pathsBeingImported.formUnion(new.map(\.path))
        if !importing.isActive { importing = Progress() }
        importing.total += new.count

        var batch: [Track] = []
        await Self.forEachConcurrent(new, limit: 4) { url in
            await Self.makeTrack(url)
        } handle: { track in
            batch.append(track)
            if batch.count >= 50 {
                self.add(batch)
                batch = []
            }
        }
        add(batch)
        pathsBeingImported.subtract(new.map(\.path))
        analyzeMissing()
    }

    private func add(_ batch: [Track]) {
        attempt {
            let saved = try store.insert(batch)
            tracks += saved
            reindex()
        }
        importing.done += batch.count
    }

    public func remove(_ ids: Set<Track.ID>) {
        attempt {
            try store.delete(ids)
            tracks.removeAll { ids.contains($0.id) }
            importedLists = try store.importedLists()
            reindex()
        }
    }

    // MARK: BPM

    /// Sets the BPM by hand.
    public func setBPM(_ bpm: Double, for id: Track.ID) {
        guard Self.bpmRange.contains(bpm), var track = track(id) else { return }
        track.bpm = bpm
        track.bpmSource = .manual
        save([track])
    }

    /// Marks a point in the track as the first beat of a bar.
    public func setFirstBeat(_ seconds: Double, for id: Track.ID) {
        guard seconds.isFinite, var track = track(id) else { return }
        track.firstBeat = seconds
        save([track])
    }

    /// - Parameter seconds: nil clears the slot.
    public func setHotCue(_ slot: Int, _ seconds: Double?, for id: Track.ID) {
        guard (0..<Track.hotCueSlots).contains(slot), let index = indexByID[id] else { return }
        attempt {
            try store.setHotCue(slot, seconds, for: id)
            tracks[index].hotCues[slot] = seconds
        }
    }

    public func setExplicit(_ isExplicit: Bool, for ids: Set<Track.ID>) {
        attempt {
            try store.setExplicit(isExplicit, for: ids)
            for index in ids.compactMap({ indexByID[$0] }) { tracks[index].isExplicit = isExplicit }
        }
    }

    /// Runs detection again, replacing tagged and manual values.
    public func redetectBPM(_ ids: Set<Track.ID>) {
        // Invalidate both running jobs and results still waiting in the save batch.
        activeAnalysis.subtract(ids)
        failedAnalysis.subtract(ids)
        save(ids.compactMap(track).map {
            var track = $0
            track.bpm = nil
            track.bpmSource = nil
            track.firstBeat = nil
            track.isAnalyzed = false
            return track
        })
        analyzeMissing()
    }

    /// Finds musical keys, BPM and beat positions in the background for every track not analyzed yet.
    public func analyzeMissing() {
        let queued = Set(analysisQueue).union(activeAnalysis).union(failedAnalysis)
        let missing = tracks.filter { !$0.isAnalyzed && !queued.contains($0.id) }.map(\.id)
        guard !missing.isEmpty else { return }
        if !analyzing.isActive { analyzing = Progress() }
        analysisQueue += missing
        analyzing.total += missing.count
        guard analysis == nil else { return }
        analysis = Task {
            while !analysisQueue.isEmpty { await analyzeQueue() }
            analysis = nil
        }
    }

    public func waitForAnalysis() async { await analysis?.value }

    private func analyzeQueue() async {
        let jobs = analysisQueue.compactMap { id in track(id).map { (id: id, url: $0.url, bpm: $0.bpm, isTag: $0.bpmSource == .tag) } }
        analyzing.done += analysisQueue.count - jobs.count // removed meanwhile
        analysisQueue.removeAll()
        activeAnalysis = Set(jobs.map(\.id))
        var results: [Track] = []
        var lastSave = ContinuousClock.now
        let limit = max(ProcessInfo.processInfo.activeProcessorCount / 3, 1)

        func flush() {
            // A manual edit can also land while a completed analysis waits in this batch.
            save(results.compactMap { result in
                guard activeAnalysis.contains(result.id), let current = track(result.id) else { return nil }
                var merged = result
                if current.bpmSource == .manual {
                    merged.bpm = current.bpm
                    merged.bpmSource = .manual
                }
                merged.firstBeat = current.firstBeat ?? result.firstBeat
                return merged
            })
            activeAnalysis.subtract(results.map(\.id))
            results = []
            lastSave = .now
        }

        await Self.forEachConcurrent(jobs, limit: limit) { job in
            let analysis = try? BPMDetector.analyze(url: job.url, knownBPM: job.bpm, isTag: job.isTag)
            return (id: job.id, analysis: analysis, genre: await TrackTags.read(job.url).genre)
        } handle: { result in
            self.analyzing.done += 1
            guard self.activeAnalysis.contains(result.id), var track = self.track(result.id) else { return }
            guard let analysis = result.analysis else {
                // Keep previous metadata. Retry on next launch or explicit re-detection.
                self.failedAnalysis.insert(result.id)
                return
            }
            track.isAnalyzed = true
            // Keep values the user set while this was running.
            track.key = analysis.key
            track.genre = result.genre ?? track.genre
            track.energy = analysis.energy
            if let grid = analysis.grid {
                if track.bpm == nil {
                    track.bpm = grid.bpm
                    track.bpmSource = .detected
                } else if track.bpmSource == .tag {
                    track.bpm = grid.bpm
                }
                if track.firstBeat == nil { track.firstBeat = grid.firstBeat }
            }
            results.append(track)
            // Saving in batches keeps the track list from redrawing constantly.
            if ContinuousClock.now - lastSave > .milliseconds(500) { flush() }
        }
        flush()
        activeAnalysis.removeAll()
    }

    // MARK: Internals

    private func save(_ changed: [Track]) {
        guard !changed.isEmpty else { return }
        attempt {
            try store.updateAnalysis(changed)
            for track in changed {
                guard let index = indexByID[track.id] else { continue }
                // These may have changed while results were waiting.
                let hotCues = tracks[index].hotCues, isExplicit = tracks[index].isExplicit
                tracks[index] = track
                tracks[index].hotCues = hotCues
                tracks[index].isExplicit = isExplicit
            }
        }
    }

    private func reindex() {
        indexByID = Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($1.id, $0) })
        idByPath = Dictionary(tracks.map { ($0.url.path, $0.id) }, uniquingKeysWith: { first, _ in first })
    }

    private func attempt(_ body: () throws -> Void) {
        do {
            try body()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private nonisolated static func makeTrack(_ url: URL) async -> Track {
        let tags = await TrackTags.read(url)
        return Track(
            url: url, title: tags.title ?? url.deletingPathExtension().lastPathComponent,
            artist: tags.artist ?? "", album: tags.album ?? "", duration: tags.duration,
            bpm: tags.bpm, bpmSource: tags.bpm == nil ? nil : .tag, isAnalyzed: false)
    }

    private nonisolated static func audioFiles(in urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        func add(_ url: URL) {
            let url = url.standardizedFileURL
            guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .audio),
                  !type.conforms(to: .midi), !type.conforms(to: .m3uPlaylist),
                  seen.insert(url.path).inserted else { return }
            result.append(url)
        }
        for url in urls where url.isFileURL {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let files = FileManager.default.enumerator(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
                while let file = files?.nextObject() as? URL { add(file) }
            } else if FileManager.default.fileExists(atPath: url.path) {
                add(url)
            }
        }
        return result
    }

    /// Runs `work` off the main actor for up to `limit` items at once.
    private static func forEachConcurrent<Item: Sendable, Output: Sendable>(
        _ items: [Item], limit: Int,
        work: @escaping @Sendable (Item) async -> Output,
        handle: (Output) -> Void
    ) async {
        await withTaskGroup(of: Output.self) { group in
            var remaining = items.makeIterator()
            func addNext() {
                guard let item = remaining.next() else { return }
                group.addTask(priority: .utility) { await work(item) }
            }
            for _ in 0..<limit { addNext() }
            while let output = await group.next() {
                handle(output)
                addNext()
            }
        }
    }
}
