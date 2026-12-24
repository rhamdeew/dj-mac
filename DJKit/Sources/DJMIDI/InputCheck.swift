/// Accumulates mapped inputs only while the controller monitor is visible.
/// Observing MIDI cannot verify physical lights, audio routing or the result of an action.
public struct InputCheck: Sendable {
    public struct Group: Sendable {
        public let label: String
        public let controls: [String]
        fileprivate let inputs: [Input]
    }

    fileprivate enum Gesture: Sendable { case press, hold, turn, slide }

    fileprivate struct Input: Sendable {
        let gesture: Gesture
        let key: UInt16

        init(_ channel: UInt8, _ number: UInt8, _ gesture: Gesture) {
            self.gesture = gesture
            let status: UInt8 = gesture == .turn || gesture == .slide ? 0xB0 : 0x90
            key = UInt16(status | channel) << 8 | UInt16(number)
        }
    }

    public static let groups: [Group] = {
        var groups = [
            Group(label: "Mixer", controls: ["Crossfader", "Main", "Phones"],
                  inputs: [0x08, 0x0A, 0x0C].map { Input(15, $0, .slide) }),
            Group(label: "Library", controls: ["Browse", "Push", "Load A", "Load B"],
                  inputs: [Input(15, 0, .turn), Input(15, 6, .press), Input(15, 2, .press), Input(15, 3, .press)])
        ]
        for channel: UInt8 in [0, 1] {
            let deck = channel == 0 ? "A" : "B"
            groups.append(Group(label: deck + " · Deck", controls: ["Play", "Cue", "Sync", "Phones"],
                                inputs: [Input(channel, 0, .press), Input(channel, 1, .hold),
                                         Input(channel, 2, .press), Input(channel, 0x1B, .press)]))
            groups.append(Group(label: deck + " · Motion", controls: ["Jog", "Touch", "Tempo", "Level"],
                                inputs: [Input(channel, 6, .turn), Input(channel, 6, .hold),
                                         Input(channel, 9, .slide), Input(channel, 0x16, .slide)]))
            let modes: [(String, UInt8, [String])] = [
                ("Hot cue", 0, ["1", "2", "3", "4"]), ("Clear", 8, ["1", "2", "3", "4"]),
                ("Loop", 0x10, ["1", "2", "4", "8"]), ("Manual", 0x20, ["In", "Out", "Toggle", "Half"]),
                ("Sampler", 0x30, ["Echo", "Reverb", "Flanger", "Key"])
            ]
            for (name, base, labels) in modes {
                groups.append(Group(label: deck + " · " + name, controls: labels,
                                    inputs: (1...4).map { Input(channel + 4, base + $0, .press) }))
            }
        }
        return groups
    }()

    private static let gestures = Dictionary(uniqueKeysWithValues:
        groups.flatMap { $0.inputs.map { ($0.key, $0.gesture) } })
    private var first: [UInt16: UInt8] = [:]
    private var seen: Set<UInt16> = []

    public var count: Int { seen.count }
    public static var total: Int { gestures.count }

    public func received(_ group: Group, at index: Int) -> Bool {
        group.inputs.indices.contains(index) && seen.contains(group.inputs[index].key)
    }

    mutating func record(_ message: MIDIMessage) {
        let off = message.status & 0xF0 == 0x80
        let status = off ? message.status | 0x10 : message.status
        let key = UInt16(status) << 8 | UInt16(message.number)
        guard !seen.contains(key), let gesture = Self.gestures[key] else { return }
        let value = message.value
        switch gesture {
        case .press:
            guard !off && value > 0 else { return }
        case .hold:
            if !off && value > 0 { first[key] = value; return }
            guard first[key] != nil else { return }
        case .turn:
            guard value != 0 else { return }
            guard let start = first[key] else { first[key] = value; return }
            guard (start > 64) != (value > 64) else { return }
        case .slide:
            guard let start = first[key] else { first[key] = value; return }
            guard abs(Int(value) - Int(start)) >= 4 else { return }
        }
        seen.insert(key)
    }
}
