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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(preview?.name ?? url.lastPathComponent).font(.title2.bold()).lineLimit(1)
            if let preview {
                let fresh = preview.files.filter { library.track(at: $0) == nil }.count
                Text("\(fresh) new  ·  \(preview.files.count - fresh) already in library  ·  \(preview.skipped) unavailable or unsupported  ·  \(preview.duplicates) repeated")
                    .font(.callout).foregroundStyle(.secondary)
                if !preview.files.isEmpty {
                    List(preview.files, id: \.self) { file in
                        HStack {
                            Text(file.lastPathComponent).lineLimit(1).help(file.path)
                            Spacer()
                            if library.track(at: file) != nil { Image(systemName: "checkmark").foregroundStyle(.secondary) }
                        }
                    }.frame(height: 220)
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
                            try await library.importList(preview)
                            select(preview.id)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(importing || library.importing.isActive || preview?.files.isEmpty != false)
            }
        }
        .frame(width: 500, alignment: .leading).padding(20)
        .interactiveDismissDisabled(importing)
        .task {
            do { preview = try await ExternalLibrary.preview(url) }
            catch { self.error = error.localizedDescription }
        }
    }
}
