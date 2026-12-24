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
                                let track = dj.library.track(step.trackID)
                                HStack {
                                    Text("\(i + 1)").monospacedDigit().foregroundStyle(.secondary)
                                        .frame(minWidth: 16, alignment: .trailing)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(track?.title ?? "Unavailable").fontWeight(.medium)
                                        if let artist = track?.artist, !artist.isEmpty {
                                            Text(artist).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.lineLimit(1)
                                    Spacer()
                                    if i > 0 {
                                        Text(step.style.label).font(.caption).fixedSize()
                                            .padding(.horizontal, 7).padding(.vertical, 3)
                                            .background(.secondary.opacity(0.14), in: Capsule())
                                    }
                                }
                            }
                            Divider()
                        }
                    }
                }
                .frame(height: min(310, CGFloat(dj.autoMixer.history.reduce(0) { $0 + 65 + 48 * $1.steps.count })))
            }
        }.frame(width: 350, alignment: .leading).padding(16)
    }
}
