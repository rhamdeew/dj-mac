import DJAudio
import DJCore
import DJLibrary
import SwiftUI

/// Both decks scrolling past one shared playhead. Matching beat lines mean matching beats.
struct ParallelWaveforms: View {
    let dj: DJController
    /// Seconds of sound across the full width.
    @State private var span = 8.0

    private static let spans = 2.0...32.0

    var body: some View {
        VStack(spacing: 2) {
            ScrollingWaveform(dj: dj, id: .a, span: span)
            ScrollingWaveform(dj: dj, id: .b, span: span)
        }
        .overlay {
            Rectangle().fill(.white).frame(width: 2).allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 4) {
                zoomButton("Zoom out", icon: "minus", factor: 2)
                zoomButton("Zoom in", icon: "plus", factor: 0.5)
            }
            .padding(6)
        }
    }

    private func zoomButton(_ name: String, icon: String, factor: Double) -> some View {
        Button { span *= factor } label: {
            Image(systemName: icon).frame(width: 22, height: 22)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!Self.spans.contains(span * factor))
        .help(name)
        .accessibilityLabel(name)
    }
}

private struct ScrollingWaveform: View {
    let dj: DJController
    let id: DeckID
    let span: Double

    @GestureState private var isDragging = false
    @State private var lastX: CGFloat?

    var body: some View {
        let deck = dj.deck(id)
        let grid = dj.beatGrid(id)
        let hotCues = dj.track(on: id)?.hotCues ?? [:]
        // Track seconds per second heard. Scaling by it makes equal BPMs equally spaced.
        let speed = 1 + deck.tempo
        GeometryReader { geo in
            TimelineView(.animation) { _ in
                let position = dj.displayPosition(id)
                Canvas { context, size in
                    guard deck.isLoaded else { return }
                    let secondsPerPoint = span * speed / size.width
                    func x(_ seconds: Double) -> CGFloat { size.width / 2 + (seconds - position) / secondsPerPoint }
                    if let loop = deck.loop {
                        context.fill(
                            Path(CGRect(x: x(loop.lowerBound), y: 0,
                                        width: x(loop.upperBound) - x(loop.lowerBound), height: size.height)),
                            with: .color(id.color.opacity(0.25)))
                    }
                    draw(deck.waveform, position: position, secondsPerPoint: secondsPerPoint, in: context, size: size)
                    if let grid {
                        draw(grid, duration: deck.duration, position: position,
                             secondsPerPoint: secondsPerPoint, in: context, size: size)
                    }
                    for (slot, seconds) in hotCues where abs(x(seconds) - size.width / 2) < size.width / 2 + 20 {
                        context.fill(Path(CGRect(x: x(seconds) - 1, y: 0, width: 2, height: size.height)),
                                     with: .color(cueColors[slot]))
                        let tag = CGRect(x: x(seconds), y: size.height - 16, width: 14, height: 16)
                        context.fill(Path(tag), with: .color(cueColors[slot]))
                        context.draw(Text("\(slot + 1)").font(.system(size: 11, weight: .bold)).foregroundStyle(.black),
                                     at: CGPoint(x: tag.midX, y: tag.midY))
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($isDragging) { _, state, _ in state = true }
                .onChanged { drag in
                    if let lastX {
                        let moved = (lastX - drag.location.x) / geo.size.width * span * speed
                        dj.send(.scratchMove(id, moved))
                    } else {
                        dj.send(.scratchBegin(id))
                    }
                    lastX = drag.location.x
                })
            .onChange(of: isDragging) { _, dragging in
                guard !dragging else { return }
                lastX = nil
                dj.send(.scratchEnd(id))
            }
        }
        .background(Theme.groove)
        .overlay(alignment: .topLeading) {
            Text(id.label).font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
                .frame(width: 18, height: 18)
                .background(id.color, in: RoundedRectangle(cornerRadius: 4))
                .padding(6)
        }
        .accessibilityElement()
        .accessibilityLabel("Scrolling waveform, deck \(id.label)")
    }

    private func draw(
        _ waveform: WaveformDetail, position: Double, secondsPerPoint: Double, in context: GraphicsContext, size: CGSize
    ) {
        let rate = WaveformDetail.pointsPerSecond
        // Columns are fixed to the track, not the screen, so they do not shimmer while scrolling.
        let perColumn = max(Int((2 * secondsPerPoint * rate).rounded()), 1)
        let columnWidth = Double(perColumn) / rate / secondsPerPoint
        let half = size.width / 2 * secondsPerPoint
        let first = max(Int((position - half) * rate) / perColumn, 0)
        let last = min(Int((position + half) * rate) / perColumn, (waveform.peaks.count - 1) / perColumn)
        guard first <= last else { return }

        var peaks = Path(), lows = Path()
        for column in first...last {
            let from = column * perColumn, to = min(from + perColumn, waveform.peaks.count)
            let x = size.width / 2 + (Double(from) / rate - position) / secondsPerPoint
            func bar(_ values: [Float]) -> CGRect {
                var level: Float = 0
                for index in from..<to { level = max(level, values[index]) }
                let height = max(CGFloat(level) * (size.height - 6), 1)
                return CGRect(x: x, y: (size.height - height) / 2, width: max(columnWidth * 0.8, 1), height: height)
            }
            peaks.addRect(bar(waveform.peaks))
            lows.addRect(bar(waveform.lows))
        }
        context.fill(peaks, with: .color(id.color.opacity(0.35)))
        context.fill(lows, with: .color(id.color))
    }

    private func draw(
        _ grid: BeatGrid, duration: Double, position: Double, secondsPerPoint: Double,
        in context: GraphicsContext, size: CGSize
    ) {
        let period = 60 / grid.bpm
        // Too dense to read when zoomed far out: keep only the bar lines.
        let step = period / secondsPerPoint < 12 ? 4 : 1
        let half = size.width / 2 * secondsPerPoint
        let first = Int(((max(position - half, 0) - grid.firstBeat) / period).rounded(.up))
        let last = Int(((min(position + half, duration) - grid.firstBeat) / period).rounded(.down))
        guard first <= last else { return }

        var beats = Path(), bars = Path()
        for beat in first...last where beat % step == 0 {
            let time = grid.firstBeat + Double(beat) * period
            let x = size.width / 2 + (time - position) / secondsPerPoint
            if beat % 4 == 0 {
                bars.addRect(CGRect(x: x - 1, y: 0, width: 2, height: size.height))
            } else {
                beats.addRect(CGRect(x: x - 0.5, y: 0, width: 1, height: size.height))
            }
        }
        context.fill(beats, with: .color(.white.opacity(0.4)))
        context.fill(bars, with: .color(.white.opacity(0.85)))
    }
}
