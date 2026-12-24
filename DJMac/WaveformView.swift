import SwiftUI

/// Whole-track overview. Click or drag to seek.
struct WaveformView: View {
    let overview: [Float]
    let duration: Double
    let tint: Color
    let hotCues: [Int: Double]
    let loop: ClosedRange<Double>?
    let position: () -> Double
    let onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                WaveformShape(peaks: overview).fill(tint.opacity(0.35))
                if duration > 0 {
                    if let loop {
                        Rectangle().fill(.white.opacity(0.3))
                            .frame(width: max((loop.upperBound - loop.lowerBound) / duration * geo.size.width, 2))
                            .offset(x: loop.lowerBound / duration * geo.size.width)
                    }
                    ForEach(hotCues.sorted { $0.key < $1.key }, id: \.key) { slot, seconds in
                        Rectangle().fill(cueColors[slot]).frame(width: 3)
                            .offset(x: seconds / duration * geo.size.width - 1.5)
                    }
                }
                TimelineView(.animation(minimumInterval: 1 / 60)) { _ in
                    let x = duration > 0 ? position() / duration * geo.size.width : 0
                    ZStack(alignment: .leading) {
                        WaveformShape(peaks: overview).fill(tint)
                            .mask(alignment: .leading) { Rectangle().frame(width: max(x, 0)) }
                        if duration > 0 {
                            Rectangle().fill(.white).frame(width: 2).offset(x: x - 1)
                        }
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                guard duration > 0 else { return }
                onSeek(min(max(drag.location.x / geo.size.width, 0), 1) * duration)
            })
        }
        .background(Theme.groove, in: RoundedRectangle(cornerRadius: 6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("Track overview")
    }
}

private struct WaveformShape: Shape {
    let peaks: [Float]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !peaks.isEmpty else { return path }
        let columns = max(Int(rect.width / 3), 1)
        for column in 0..<columns {
            let from = column * peaks.count / columns
            let to = max((column + 1) * peaks.count / columns, from + 1)
            let peak = CGFloat(peaks[from..<min(to, peaks.count)].max() ?? 0)
            let height = max(peak * (rect.height - 8), 1)
            path.addRect(CGRect(x: CGFloat(column) * 3, y: rect.midY - height / 2, width: 2, height: height))
        }
        return path
    }
}
