import Accelerate

/// Coarse vocal presence computed off the audio thread from separated stereo samples.
public struct VocalActivity: Sendable {
    private var active: [Bool] = []
    private let binsPerSecond: Double

    public init(track: LoadedTrack) throws {
        let h = track.header.pointee
        let block = max(1, Int(h.sampleRate / 10))
        binsPerSecond = h.sampleRate / Double(block)
        guard let voice = h.stems else { return }
        for start in stride(from: 0, to: h.frames, by: block) {
            try Task.checkCancellation()
            let count = vDSP_Length(min(block, h.frames - start))
            func power(_ samples: UnsafeMutablePointer<Float>) -> Float {
                var result: Float = 0
                vDSP_measqv(samples + start, 1, &result, count)
                return result
            }
            let vocal = power(voice) + power(voice + h.frames)
            let mix = power(h.left) + power(h.right)
            // Ignore quiet bleed below -40 dBFS or 16 dB below the local mix.
            active.append(vocal > max(0.0002, mix * 0.025))
        }
    }

    /// Share of the time with vocals, 0...1.
    public func share(from start: Double, to end: Double) -> Double {
        let part = active[min(max(Int(start * binsPerSecond), 0), active.count)...].prefix(max(Int((end - start) * binsPerSecond), 0))
        return part.isEmpty ? 0 : Double(part.count(where: { $0 })) / Double(part.count)
    }

    /// Look ahead for attacks and bridge short gaps between syllables.
    public func near(_ seconds: Double) -> Bool {
        let index = Int(seconds * binsPerSecond)
        guard active.indices.contains(index) else { return false }
        return active[max(0, index - 4)..<min(active.count, index + 4)].contains(true)
    }
}
