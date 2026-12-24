import DJAudio
import SwiftUI

enum Theme {
    static let background = Color(red: 0.07, green: 0.07, blue: 0.08)
    static let panel = Color(red: 0.12, green: 0.12, blue: 0.135)
    static let groove = Color(red: 0.045, green: 0.045, blue: 0.05)
    static let cap = Color(red: 0.80, green: 0.80, blue: 0.82)
}

/// Hot cue colours, by slot.
let cueColors = [
    Color(red: 0.95, green: 0.32, blue: 0.38), Color(red: 0.40, green: 0.85, blue: 0.45),
    Color(red: 0.72, green: 0.50, blue: 1.0), Color(red: 1.0, green: 0.88, blue: 0.30),
]

extension DeckID {
    var label: String { rawValue.uppercased() }
    var color: Color {
        self == .a ? Color(red: 1.0, green: 0.62, blue: 0.20) : Color(red: 0.25, green: 0.78, blue: 0.95)
    }
}
