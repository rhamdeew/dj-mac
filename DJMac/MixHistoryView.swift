import DJCore
import SwiftUI

struct MixHistoryView: View {
    let dj: DJController
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mix history").font(.headline)
            if let error { Text(error).foregroundStyle(.orange) }
            if dj.autoMixer.history.isEmpty {
                Text("Agent sets appear here as tracks start playing.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(dj.autoMixer.history) { mix in
                            HStack {
                                Text(mix.date.formatted(date: .abbreviated, time: .shortened)).bold()
                                Spacer()
                                Button("Replay") {
                                    do { try dj.autoMixer.replay(mix); dismiss() }
                                    catch { self.error = error.localizedDescription }
                                }
                            }
                            ForEach(mix.steps.indices, id: \.self) { i in
                                let step = mix.steps[i]
                                HStack {
                                    Text(dj.library.track(step.trackID)?.title ?? "Unavailable").lineLimit(1)
                                    Spacer()
                                    if i > 0 { Text(step.style.label).foregroundStyle(.secondary) }
                                }
                            }
                            Divider()
                        }
                    }
                }.frame(height: 310)
            }
        }.frame(width: 350, alignment: .leading).padding(16)
    }
}
