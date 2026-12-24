import DJLibrary
import SwiftUI

struct ImportListView: View {
    let library: Library
    let url: URL
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var preview: ExternalLibrary?
    @State private var error: String?
    @State private var importing = false
    @State private var includeCues = false
    @State private var cues: [URL: [Int: Double]]?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(preview?.name ?? url.lastPathComponent).font(.title2.bold()).lineLimit(1)
            if let preview {
                let fresh = preview.files.filter { library.track(at: $0) == nil }.count
                Text("\(fresh) new  ·  \(preview.files.count - fresh) already in library  ·  \(preview.skipped) unavailable or unsupported  ·  \(preview.duplicates) repeated")
                    .font(.callout).foregroundStyle(.secondary)
                if preview.source.pathExtension.lowercased() == "csv" {
                    Text("Local file links keep playlist order. Rows without links need a unique title and artist match in DJ Mac.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !preview.files.isEmpty {
                    List(preview.files, id: \.self) { file in
                        HStack {
                            Text(file.lastPathComponent).lineLimit(1).help(file.path)
                            Spacer()
                            if includeCues, let slots = cues?[file] {
                                Text(slots.count == 1 ? "1 cue" : "\(slots.count) cues").font(.caption).foregroundStyle(.secondary)
                            }
                            if library.track(at: file) != nil { Image(systemName: "checkmark").foregroundStyle(.secondary) }
                        }
                    }.frame(height: 220)
                }
                if !preview.skippedEntries.isEmpty {
                    DisclosureGroup("Skipped playlist entries (\(preview.skippedEntries.count))") {
                        ScrollView {
                            LazyVStack(alignment: .leading) {
                                ForEach(preview.skippedEntries.indices, id: \.self) { i in
                                    Text(preview.skippedEntries[i]).font(.caption).textSelection(.enabled)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 100)
                    }
                }
                if preview.canScanCues {
                    Toggle("Import \(preview.isDjay ? "djay" : "Serato") hot cues into empty slots 1–4", isOn: $includeCues)
                        .disabled(importing)
                        .task(id: includeCues) {
                            guard includeCues, cues == nil else { return }
                            do {
                                let result = try await preview.scanCues()
                                if !Task.isCancelled { cues = result }
                            } catch is CancellationError {
                                return
                            } catch {
                                self.error = error.localizedDescription
                                includeCues = false
                            }
                        }
                    if includeCues {
                        if let cues {
                            Text("Found \(cues.values.reduce(0) { $0 + $1.count }) cue points in \(preview.isDjay ? "djay" : "MP3 tags"). Occupied and out-of-range slots are skipped.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            ProgressView("Reading hot cues…").controlSize(.small)
                        }
                    }
                }
                Text("Local audio only. DJ Mac keeps your existing BPM and cues. The source library stays unchanged.")
                    .foregroundStyle(.secondary)
                if library.importedLists[preview.id] != nil {
                    Text("Importing again replaces this list. Tracks stay in All tracks.").foregroundStyle(.orange)
                }
            } else if error == nil {
                ProgressView("Reading library…")
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if importing { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(importing)
                Button("Import List") {
                    guard let preview else { return }
                    importing = true
                    Task {
                        defer { importing = false }
                        do {
                            try await library.importList(preview, cues: includeCues ? cues ?? [:] : [:])
                            select(preview.id)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(importing || library.importing.isActive || preview?.files.isEmpty != false || (includeCues && cues == nil))
            }
        }
        .frame(width: 500, alignment: .leading).padding(20)
        .interactiveDismissDisabled(importing)
        .task {
            do { preview = try await ExternalLibrary.preview(url, matching: library.tracks) }
            catch { self.error = error.localizedDescription }
        }
    }
}
