import DJAudio
import DJCore
import SwiftUI

/// Turns with the music. Drag the centre to scratch, the outer ring to nudge.
struct JogWheel: View {
    let dj: DJController
    let id: DeckID

    private enum Zone { case platter, ring }

    @GestureState private var isDragging = false
    @State private var zone: Zone?
    @State private var lastAngle = 0.0

    /// One turn at 33⅓ RPM, as on a record.
    private static let secondsPerTurn = 1.8
    /// The ring is for fine alignment: 1 ms per degree.
    private static let nudgePerTurn = 0.36
    private static let platterSize = 0.72

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                Circle().fill(Color(white: 0.17))
                Circle().strokeBorder(id.color.opacity(zone == .ring ? 1 : 0.5), lineWidth: 2)
                TimelineView(.animation) { _ in
                    face(size: size)
                        .rotationEffect(.degrees(dj.displayPosition(id) / Self.secondsPerTurn * 360))
                }
            }
            .frame(width: size, height: size)
            .position(center)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($isDragging) { _, state, _ in state = true }
                .onChanged { drag in
                    let dx = drag.location.x - center.x, dy = drag.location.y - center.y
                    let angle = atan2(dy, dx)
                    if let zone {
                        // The angle is meaningless right at the centre.
                        guard hypot(dx, dy) > 6 else { return }
                        let turns = remainder(angle - lastAngle, 2 * .pi) / (2 * .pi)
                        dj.send(zone == .platter
                            ? .scratchMove(id, turns * Self.secondsPerTurn)
                            : .nudge(id, turns * Self.nudgePerTurn))
                    } else {
                        let isPlatter = hypot(dx, dy) < size / 2 * Self.platterSize
                        zone = isPlatter ? .platter : .ring
                        if isPlatter { dj.send(.scratchBegin(id)) }
                    }
                    lastAngle = angle
                })
            .onChange(of: isDragging) { _, dragging in
                guard !dragging else { return }
                if zone == .platter { dj.send(.scratchEnd(id)) }
                zone = nil
            }
        }
        .help("Drag the centre to scratch. Drag the outer ring to nudge the beat.")
        .accessibilityElement()
        .accessibilityLabel("Jog wheel \(id.label)")
        .accessibilityAdjustableAction { dj.send(.nudge(id, $0 == .increment ? 0.01 : -0.01)) }
    }

    private func face(size: CGFloat) -> some View {
        ZStack {
            // Grip marks on the ring.
            ForEach(0..<24, id: \.self) { mark in
                Capsule().fill(Color(white: 0.4)).frame(width: 2, height: size * 0.07)
                    .offset(y: -size * 0.43)
                    .rotationEffect(.degrees(Double(mark) * 15))
            }
            Circle().fill(Theme.groove).frame(width: size * Self.platterSize)
            Circle().strokeBorder(id.color, lineWidth: zone == .platter ? 2 : 0).frame(width: size * Self.platterSize)
            Capsule().fill(id.color).frame(width: 4, height: size * 0.2).offset(y: -size * 0.24)
            Circle().fill(id.color).frame(width: size * 0.12)
        }
    }
}
