import Synchronization

/// Momentary performance pads. The deck's transport continues beneath the repeated fragment.
public enum SlipPad: Codable, Equatable, Sendable {
    case roll(beats: Double)
    case stutter
    case slice(Int)
}

/// One control writer, one audio reader. Ignore incomplete changes until the next render block.
final class SlipPadControl: Sendable {
    private let version = Atomic<UInt64>(0)
    private let start = Atomic<UInt64>(0)
    private let duration = Atomic<UInt64>(0)
    private let gate = Atomic<Bool>(false)

    func set(start: Double, duration: Double, gated: Bool) {
        version.wrappingAdd(1, ordering: .sequentiallyConsistent)
        self.start.store(start.bitPattern, ordering: .sequentiallyConsistent)
        self.duration.store(duration.bitPattern, ordering: .sequentiallyConsistent)
        gate.store(gated, ordering: .sequentiallyConsistent)
        version.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }

    func update(_ voice: inout SlipVoice, sampleRate: Double) {
        let v = version.load(ordering: .sequentiallyConsistent)
        guard v != voice.version, v % 2 == 0 else { return }
        let from = Double(bitPattern: start.load(ordering: .sequentiallyConsistent))
        let length = Double(bitPattern: duration.load(ordering: .sequentiallyConsistent))
        let gated = gate.load(ordering: .sequentiallyConsistent)
        guard v == version.load(ordering: .sequentiallyConsistent) else { return }
        voice.version = v
        if length > 0 {
            voice.start = from * sampleRate
            voice.length = length * sampleRate
            voice.gated = gated
            voice.offset = 0
            voice.wet = 0
        }
        voice.held = length > 0
    }
}

struct SlipVoice {
    var version: UInt64 = 0
    var start = 0.0, length = 0.0, offset = 0.0
    var gated = false, held = false
    var wet: Float = 0

    mutating func process(_ track: TrackHeader, step: Double, ramp: Float, l: inout Float, r: inout Float) {
        wet = held ? min(1, wet + ramp) : max(0, wet - ramp)
        // Soften the two edges of every repeat. Stutter closes the gate for its last third.
        let end = gated ? length * 0.67 : length
        let gain = Float(max(0, min(1, min(offset, end - offset) / (track.sampleRate * 0.003))))
        let position = start + offset
        l += (DeckRenderer.sample(track.left, track.frames, position) * gain - l) * wet
        r += (DeckRenderer.sample(track.right, track.frames, position) * gain - r) * wet
        offset += step
        if offset >= length { offset -= length }
    }
}
