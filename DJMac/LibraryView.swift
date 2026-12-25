import AppKit
import DJAudio
import DJCore
import DJLibrary
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    let dj: DJController
    @FocusState.Binding var isTyping: Bool

    @State private var showHistory = false
    @State private var source: String?
    @State private var externalURL: URL?
    @State private var playlist = SmartPlaylist.all
    @State private var query = ""
    @State private var order = [KeyPathComparator(\Track.artist, comparator: .localizedStandard)]
    /// Imported lists sort separately. Empty means source order.
    @State private var listOrder: [KeyPathComparator<Track>] = []
    @State private var isImporting = false
    @State private var isDropTarget = false
    @State private var editedTrack: Track?
    @State private var bpmText = ""

    private var library: Library { dj.library }

    private var activeSource: String? {
        source.flatMap { library.importedLists[$0] == nil ? nil : $0 }
    }

    private var playlistName: String {
        activeSource.map { ExternalLibrary.name(URL(filePath: $0)) } ?? playlist.name
    }

    private var filteredRows: [Track] {
        let matches = library.search(query)
        if let source = activeSource, let ids = library.importedLists[source] {
            let matching = Set(matches.map(\.id))
            let rows = ids.filter(matching.contains).compactMap(library.track)
            return listOrder.isEmpty ? rows : rows.sorted(using: listOrder)
        }
        return matches.filter(playlist.includes).sorted(using: order)
    }

    private func selectSource(_ path: String) {
        source = path
        playlist = .all
        listOrder = []
        query = ""
    }

    var body: some View {
        let rows = filteredRows
        let played = Set(dj.playedTracks)
        VStack(spacing: 0) {
            toolbar(count: rows.count)
            table(rows, played: played)
                .overlay { emptyState(isEmpty: rows.isEmpty) }
                .onChange(of: rows.map(\.id), initial: true) { _, ids in dj.visibleTracks = ids }
        }
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10).strokeBorder(.white, lineWidth: isDropTarget ? 2 : 0)
        }
        .dropDestination(for: URL.self) { urls, _ in
            dj.send(.importFiles(urls))
            return true
        } isTargeted: { isDropTarget = $0 }
        .fileImporter(
            isPresented: $isImporting, allowedContentTypes: [.audio, .folder], allowsMultipleSelection: true
        ) { result in
            if case let .success(urls) = result { dj.send(.importFiles(urls)) }
        }
        .sheet(isPresented: Binding(get: { externalURL != nil }, set: { if !$0 { externalURL = nil } })) {
            if let externalURL { ImportListView(library: library, url: externalURL, select: selectSource) }
        }
        .alert("Set BPM", isPresented: Binding(get: { editedTrack != nil }, set: { if !$0 { editedTrack = nil } }),
               presenting: editedTrack) { track in
            TextField("BPM", text: $bpmText)
            Button("Set") {
                if let bpm = Double(bpmText.replacingOccurrences(of: ",", with: ".")) {
                    dj.send(.setBPM(track.id, bpm))
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { track in
            Text("\(track.title)\nFrom \(Int(Library.bpmRange.lowerBound)) to \(Int(Library.bpmRange.upperBound)).")
        }
    }

    private var playlists: some View {
        Menu {
            Button("All tracks") { source = nil; playlist = .all }
            if !library.importedLists.isEmpty {
                Menu("Imported") {
                    ForEach(library.importedLists.keys.sorted(), id: \.self) { path in
                        Button(ExternalLibrary.name(URL(filePath: path))) { selectSource(path) }
                            .help(path)
                    }
                }
            }
            if let path = activeSource {
                Button("Restore Import Order") { listOrder = [] }
                Button("Remove List Only") { library.removeList(path) }
            }
            Divider()
            playlistMenu("Energy", library.tracks.compactMap { $0.energy.map(SmartPlaylist.energy) })
            playlistMenu("Tempo", library.tracks.compactMap { $0.bpm.map { .tempo(Int($0) / 10 * 10) } })
            playlistMenu("Camelot", library.tracks.compactMap { $0.key.map { .key($0.wheel) } })
            playlistMenu("Genre", library.tracks.flatMap { $0.genres.map(SmartPlaylist.genre) })
        } label: {
            Label(playlistName, systemImage: "music.note.list").lineLimit(1)
        }
        .frame(maxWidth: 200, alignment: .leading)
        .help(playlistName + " · Smart playlists update as your library changes")
    }

    private func playlistMenu(_ title: String, _ groups: [SmartPlaylist]) -> some View {
        let counts = Dictionary(grouping: groups, by: { $0 }).mapValues(\.count)
        let sorted = counts.keys.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Menu(title) {
            ForEach(sorted, id: \.self) { item in
                Button("\(item.name)  ·  \(counts[item] ?? 0)") { source = nil; playlist = item }
            }
        }.disabled(sorted.isEmpty)
    }

    private func toolbar(count: Int) -> some View {
        HStack(spacing: 12) {
            playlists
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search title, artist or album", text: $query)
                .textFieldStyle(.plain)
                .focused($isTyping)
                .onExitCommand {
                    query = ""
                    isTyping = false
                }
            if let title = dj.batchTrack {
                ProgressView(value: Double(dj.batchDone), total: Double(dj.batchTotal)).frame(width: 72)
                Text("Stems \(dj.batchDone + 1)/\(dj.batchTotal)").help(title)
                Button("Cancel") { dj.cancelBatch() }
            } else if dj.stemsEnabled && !dj.batchFailures.isEmpty {
                Text("\(dj.batchFailures.count) failed").foregroundStyle(.orange)
                    .help(dj.batchFailures.joined(separator: "\n"))
            } else if let error = library.error {
                Text(error).foregroundStyle(.red).lineLimit(1).help(error)
            } else if library.importing.isActive {
                progress("Importing", library.importing)
            } else if library.analyzing.isActive {
                progress("Analyzing", library.analyzing)
            } else {
                Text("\(count) tracks").foregroundStyle(.secondary)
            }
            Button { showHistory = true } label: { Image(systemName: "clock.arrow.circlepath") }
                .help("Mix history").accessibilityLabel("Mix history")
                .popover(isPresented: $showHistory) { MixHistoryView(dj: dj) }
            SettingsLink { Image(systemName: "gearshape") }
                .help("Settings").accessibilityLabel("Settings")
            Menu {
                Button("Audio Files or Folders…") { isImporting = true }
                Button("Serato or djay…") {
                    let panel = NSOpenPanel()
                    panel.title = "Choose a Serato crate, database V2, djay library or playlist CSV"
                    panel.directoryURL = URL.musicDirectory
                    panel.canChooseDirectories = true
                    panel.begin { if $0 == .OK { externalURL = panel.url } }
                }
            } label: {
                Text("Import…")
            } primaryAction: { isImporting = true }
        }
        .padding(12)
        .background {
            Button("Search") { isTyping = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true)
        }
    }

    private func progress(_ label: String, _ progress: Library.Progress) -> some View {
        HStack(spacing: 8) {
            Text("\(label) \(progress.done) of \(progress.total)").monospacedDigit()
            ProgressView(value: Double(progress.done), total: Double(progress.total)).frame(width: 100)
        }
        .foregroundStyle(.secondary)
    }

    private func table(_ rows: [Track], played: Set<Track.ID>) -> some View {
        ScrollViewReader { scroll in
        Table(of: Track.self, selection: Binding(get: { dj.librarySelection }, set: { dj.librarySelection = $0 }),
              sortOrder: activeSource == nil ? $order : $listOrder) {
            TableColumn("Title", value: \.title, comparator: .localizedStandard) { track in
                HStack(spacing: 6) {
                    ForEach(DeckID.allCases.filter { dj.deck($0).url?.standardizedFileURL == track.url }, id: \.self) {
                        Text($0.label).font(.system(size: 10, weight: .bold)).foregroundStyle(.black)
                            .frame(width: 16, height: 16)
                            .background($0.color, in: RoundedRectangle(cornerRadius: 3))
                    }
                    Text(track.title).foregroundStyle(played.contains(track.id) ? .secondary : .primary)
                    if track.isExplicit {
                        Text("E").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                            .frame(width: 13, height: 13)
                            .background(.secondary, in: RoundedRectangle(cornerRadius: 3))
                            .help("Explicit").accessibilityLabel("Explicit")
                    }
                    if played.contains(track.id) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(.green)
                            .help("Played since DJ Mac was opened").accessibilityLabel("Played")
                    }
                }
            }
            .width(min: 160, ideal: 250)
            TableColumn("Artist", value: \.artist, comparator: .localizedStandard)
                .width(min: 100, ideal: 135)
            TableColumn("BPM", value: \.sortBPM) { track in
                Text(track.bpm.map { $0.formatted(.number.precision(.fractionLength(1))) } ?? "–")
                    .monospacedDigit()
                    .foregroundStyle(track.bpm == nil ? .secondary : .primary)
            }
            .width(60)
            TableColumn("Key", value: \.sortKey) { track in
                Text(track.key.map { "\($0.wheel)  \($0.name)" } ?? "–")
                    .help("Estimated Camelot code and musical key")
            }
            .width(82)
            TableColumn("Energy", value: \.sortEnergy) { track in
                Text(track.energy.map { "\($0)/10" } ?? "–").monospacedDigit()
                    .help("Estimated from attacks, sustained level and tempo")
            }.width(60)
            TableColumn("Time", value: \.duration) { track in
                Text(Duration.seconds(track.duration), format: .time(pattern: .minuteSecond)).monospacedDigit()
            }
            .width(60)
            TableColumn("Album", value: \.album, comparator: .localizedStandard)
                .width(min: 80, ideal: 125)
        } rows: {
            ForEach(rows) { track in
                TableRow(track).draggable(track.url)
            }
        }
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: Track.ID.self) { ids in
            menu(ids)
        } primaryAction: { ids in
            guard let track = ids.first.flatMap(library.track), let deck = dj.freeDeck else { return NSSound.beep() }
            dj.send(.load(deck, track.url))
        }
        .onDeleteCommand {
            let selected = rows.map(\.id).filter(dj.librarySelection.contains)
            if !selected.isEmpty { dj.send(.removeTracks(selected)) }
        }
        .onChange(of: dj.librarySelection) { _, ids in
            if ids.count == 1, let id = ids.first { scroll.scrollTo(id) }
        }
        }
    }

    @ViewBuilder private func menu(_ ids: Set<Track.ID>) -> some View {
        let tracks = ids.compactMap(library.track)
        if tracks.count == 1, let track = tracks.first {
            Button("Load on Deck A") { dj.send(.load(.a, track.url)) }
            Button("Load on Deck B") { dj.send(.load(.b, track.url)) }
            Divider()
            Button("Set BPM…") {
                bpmText = track.bpm.map { $0.formatted(.number.grouping(.never)) } ?? ""
                editedTrack = track
            }
        }
        if !tracks.isEmpty {
            if tracks.contains(where: { !$0.isExplicit }) {
                Button("Mark as Explicit") { library.setExplicit(true, for: ids) }
            }
            if tracks.contains(where: \.isExplicit) {
                Button("Mark as Not Explicit") { library.setExplicit(false, for: ids) }
            }
            if !ids.isDisjoint(with: dj.playedTracks) {
                Button("Mark as Not Played") { dj.forgetPlayed(ids) }
            }
            Divider()
            if dj.stemsEnabled {
                Button(tracks.count == 1 ? "Prepare Stems" : "Prepare Stems for \(tracks.count) Tracks") { dj.prepareBatch(ids) }
                    .disabled(dj.batchTrack != nil)
                Divider()
            }
            Button("Double BPM") { scaleBPM(tracks, by: 2) }
            Button("Halve BPM") { scaleBPM(tracks, by: 0.5) }
            Button("Detect BPM and Beats Again") { dj.send(.redetectBPM(tracks.map(\.id))) }
            Divider()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(tracks.map(\.url)) }
            Button("Remove from Library") { dj.send(.removeTracks(tracks.map(\.id))) }
        }
    }

    private func scaleBPM(_ tracks: [Track], by factor: Double) {
        for track in tracks {
            if let bpm = track.bpm { dj.send(.setBPM(track.id, bpm * factor)) }
        }
    }

    @ViewBuilder private func emptyState(isEmpty: Bool) -> some View {
        if library.tracks.isEmpty, !library.importing.isActive {
            Text("Drop a music folder here, or choose Import").foregroundStyle(.secondary)
        } else if isEmpty, query.isEmpty {
            Text("No tracks in \(playlistName)").foregroundStyle(.secondary)
        } else if isEmpty, !query.isEmpty {
            Text("No tracks match “\(query)”").foregroundStyle(.secondary)
        }
    }
}
