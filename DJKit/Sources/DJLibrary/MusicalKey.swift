import Accelerate
import Foundation

/// Pitch classes run from C (0) to B (11), followed by the same roots in minor.
public struct MusicalKey: RawRepresentable, Equatable, Sendable {
    public let rawValue: Int

    public init?(rawValue: Int) {
        guard (0..<24).contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    private var minor: Bool { rawValue >= 12 }
    private var number: Int { (7 + 7 * (rawValue + (minor ? 3 : 0))) % 12 + 1 }
    var wheelOrder: Int { number * 2 + (minor ? 0 : 1) }
    public var wheel: String { "\(number)\(minor ? "A" : "B")" }
    public var name: String {
        let names = ["C", "D♭", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
        return names[rawValue % 12] + (minor ? "m" : "")
    }

    public func matches(_ other: MusicalKey) -> Bool {
        let distance = abs(number - other.number)
        return distance == 0 || (minor == other.minor && (distance == 1 || distance == 11))
    }
}

/// Accumulate pitch classes from spectral peaks during the existing background decode.
final class KeyDetector {
    private static let power: vDSP_Length = 14
    private static let size = 1 << power
    private let fft: FFTSetup
    private let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                                     count: size, isHalfWindow: false)
    private var samples = [Float](repeating: 0, count: size)
    private var real = [Float](repeating: 0, count: size / 2)
    private var imaginary = [Float](repeating: 0, count: size / 2)
    private var spectrum = [Float](repeating: 0, count: size / 2)
    private var chroma = [Double](repeating: 0, count: 12)

    init?() {
        guard let setup = vDSP_create_fftsetup(Self.power, FFTRadix(kFFTRadix2)) else { return nil }
        fft = setup
    }

    deinit { vDSP_destroy_fftsetup(fft) }

    func add(_ mono: [Float], rate: Double) {
        let half = vDSP_Length(Self.size / 2)
        let binHz = rate / Double(Self.size)
        let first = max(1, Int(70 / binHz)), last = min(spectrum.count - 2, Int(1600 / binHz))
        guard first < last else { return }
        for start in stride(from: 0, through: mono.count - Self.size, by: Self.size) {
            vDSP.multiply(mono[start..<(start + Self.size)], window, result: &samples)
            real.withUnsafeMutableBufferPointer { re in
                imaginary.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    samples.withUnsafeBytes {
                        vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, half)
                    }
                    vDSP_fft_zrip(fft, &split, 1, Self.power, FFTDirection(FFT_FORWARD))
                    vDSP_zvabs(&split, 1, &spectrum, 1, half)
                }
            }
            let peak = spectrum[first...last].max() ?? 0
            guard peak > 1 else { continue }
            for i in first...last {
                let a = spectrum[i - 1], b = spectrum[i], c = spectrum[i + 1]
                guard b > a, b > c, b > peak * 0.1 else { continue }
                // Refine the peak between FFT bins before rounding to a semitone.
                let offset = 0.5 * Double(c - a) / Double((b - a) + (b - c))
                let hz = (Double(i) + offset) * binHz
                let note = 69 + 12 * log2(hz / 440)
                guard note.isFinite, note > 0 else { continue }
                chroma[Int(note.rounded()) % 12] += sqrt(Double(b / peak))
            }
        }
    }

    var key: MusicalKey? { Self.estimate(chroma) }

    static func estimate(_ chroma: [Double]) -> MusicalKey? {
        guard chroma.count == 12, let peak = chroma.max(), peak > 0,
              chroma.filter({ $0 > peak * 0.15 }).count >= 3 else { return nil }
        let mean = chroma.reduce(0, +) / 12
        let centered = chroma.map { $0 - mean }
        let norm = sqrt(centered.reduce(0) { $0 + $1 * $1 })
        guard norm > 0.12 * peak else { return nil }
        // Favor the tonic, third and fifth, with smaller weights for other scale tones.
        let major = [5.0, 0, 2, 0, 3.5, 2, 0, 4, 0, 1.5, 0, 1]
        let minor = [5.0, 0, 2, 3.5, 0, 2, 0, 4, 1.5, 0, 1, 0]
        var best = 0.0, runnerUp = 0.0, winner = 0
        for key in 0..<24 {
            let weights = key < 12 ? major : minor
            let average = weights.reduce(0, +) / 12
            var dot = 0.0, energy = 0.0
            for i in 0..<12 {
                let w = weights[i] - average
                dot += centered[(i + key) % 12] * w
                energy += w * w
            }
            let score = dot / (norm * sqrt(energy))
            if score > best {
                runnerUp = best
                best = score
                winner = key
            } else { runnerUp = max(runnerUp, score) }
        }
        guard best > 0.65, best - runnerUp > 0.055 else { return nil }
        return MusicalKey(rawValue: winner)
    }
}
