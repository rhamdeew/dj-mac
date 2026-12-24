import Foundation

/// One-knob DJ filter: low-pass below 0, high-pass above 0, untouched at 0.
/// Runs on the audio thread: no locks, no allocation.
final class FilterKernel: @unchecked Sendable {
    /// -1...1
    let amount = AtomicFloat(0)

    /// State-variable filter stage, stable while its cutoff moves.
    private struct Stage {
        var ic1: Float = 0, ic2: Float = 0

        mutating func run(_ x: Float, g: Float, k: Float, highPass: Bool) -> Float {
            let a1 = 1 / (1 + g * (g + k))
            let v3 = x - ic2
            let v1 = a1 * ic1 + g * a1 * v3
            let v2 = ic2 + g * v1
            ic1 = 2 * v1 - ic1
            ic2 = 2 * v2 - ic2
            return highPass ? x - k * v1 - v2 : v2
        }
    }

    private let sampleRate: Float
    private var current: Float = 0
    private var left = (Stage(), Stage()), right = (Stage(), Stage())

    init(sampleRate: Double) { self.sampleRate = Float(sampleRate) }

    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, count: Int) {
        let target = amount.value
        if current == 0, target == 0 { return }
        var g: Float = 0, mix: Float = 0
        for i in 0..<count {
            if i % 16 == 0 {
                let previous = current
                current += min(max((target - current) * 0.02, -0.005), 0.005)
                if abs(target - current) < 0.0005 { current = target }
                // Passing the centre switches filter type; the old type's memory would thump.
                if (previous < 0) != (current < 0) {
                    left = (Stage(), Stage())
                    right = (Stage(), Stage())
                }
                let depth = abs(current)
                // Low-pass 20 kHz down to 80 Hz, high-pass 20 Hz up to 8 kHz.
                let cutoff = current < 0 ? 20_000 * pow(80 / 20_000, depth) : 20 * pow(8000 / 20, depth)
                g = tan(.pi * min(cutoff / sampleRate, 0.48))
                mix = min(depth / 0.04, 1)
            }
            let high = current > 0
            let wetL = left.1.run(left.0.run(l[i], g: g, k: 1.7, highPass: high), g: g, k: 0.65, highPass: high)
            let wetR = right.1.run(right.0.run(r[i], g: g, k: 1.7, highPass: high), g: g, k: 0.65, highPass: high)
            l[i] += (wetL - l[i]) * mix
            r[i] += (wetR - r[i]) * mix
        }
        if current == 0 {
            left = (Stage(), Stage())
            right = (Stage(), Stage())
        }
    }
}
