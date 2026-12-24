import DJCore
import SwiftUI

/// Shown while an agent mixes, and after the user took over from it.
struct AgentBanner: View {
    let dj: DJController

    var body: some View {
        let mixer = dj.autoMixer
        if mixer.control != .idle {
            HStack(spacing: 12) {
                Image(systemName: mixer.control == .mixing ? "wand.and.stars" : "hand.raised.fill")
                if mixer.control == .mixing {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in Text(plan(mixer)).lineLimit(1) }
                    Spacer()
                    Button("Take Over") { mixer.takeOver() }
                        .help("Moving any deck or mixer control does the same")
                } else {
                    Text("You have the mix")
                    Spacer()
                    Button("Let Agent Mix") { mixer.handBack() }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func plan(_ mixer: AutoMixer) -> String {
        if mixer.isInTransition { return "Agent is mixing: transition running" }
        guard let step = mixer.queue.first, let track = dj.library.track(step.trackID) else {
            return "Agent is mixing: nothing queued after this track"
        }
        let style = step.style.rawValue.replacingOccurrences(of: "_", with: " ")
        guard let start = mixer.nextStart, let deck = [.a, .b].first(where: { dj.deck($0).isPlaying }) else {
            return "Agent is mixing: next \(track.title) (\(style))"
        }
        let seconds = Int(max(start - dj.position(deck), 0) / (1 + dj.deck(deck).tempo))
        return "Agent is mixing: \(track.title) in \(seconds / 60):\(String(format: "%02d", seconds % 60)) (\(style))"
    }
}
