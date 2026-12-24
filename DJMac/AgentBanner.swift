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
                    if let progress = mixer.progress {
                        TransitionProgress(progress: progress).transition(.opacity)
                    } else {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in Text(plan(mixer)).lineLimit(1) }
                            .transition(.opacity)
                    }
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
            .frame(height: 40)
            .animation(.smooth(duration: 0.3), value: mixer.isInTransition)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func plan(_ mixer: AutoMixer) -> String {
        guard let step = mixer.queue.first, let track = dj.library.track(step.trackID) else {
            return "Agent is mixing: nothing queued after this track"
        }
        let style = (mixer.nextStyle ?? step.style).label.lowercased()
        guard let start = mixer.nextStart, let deck = [.a, .b].first(where: { dj.deck($0).isPlaying }) else {
            return "Agent is mixing: next \(track.title) (\(style))"
        }
        let seconds = Int(max(start - dj.position(deck), 0) / (1 + dj.deck(deck).tempo))
        return "Agent is mixing: \(track.title) in \(seconds / 60):\(String(format: "%02d", seconds % 60)) (\(style))"
    }
}

extension MixStyle {
    var label: String { rawValue.replacingOccurrences(of: "_", with: " ").capitalized }
}

/// A bar that fills over the transition, with a mark where the new track takes over.
private struct TransitionProgress: View {
    let progress: AutoMixer.Progress

    var body: some View {
        let from = progress.from, to = from.other
        let left = Int((progress.handover - progress.beat).rounded(.up))
        HStack(spacing: 10) {
            Text(progress.style.label).fontWeight(.semibold)
            Text(from.label).fontWeight(.bold).foregroundStyle(from.color)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.groove)
                    Capsule().fill(LinearGradient(colors: [from.color, to.color], startPoint: .leading, endPoint: .trailing))
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: geo.size.width * progress.beat / max(progress.beats, 1))
                        }
                        .animation(.linear(duration: 0.1), value: progress.beat)
                    Rectangle().fill(.white).frame(width: 2)
                        .offset(x: (geo.size.width - 2) * progress.handover / max(progress.beats, 1))
                }
            }
            .frame(height: 8)
            Text(to.label).fontWeight(.bold).foregroundStyle(to.color)
            Text(left > 0 ? "Drop in \(left)" : "Fading out")
                .monospacedDigit().foregroundStyle(.secondary).frame(width: 80, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Transition from \(from.label) to \(to.label): \(progress.style.label)")
    }
}
