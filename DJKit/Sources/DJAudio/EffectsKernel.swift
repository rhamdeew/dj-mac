import Foundation
import Synchronization

/// Beat-timed effects. Runs on the audio thread: no locks, no allocation.
final class EffectsKernel: AudioKernel, @unchecked Sendable {
    /// 0 is off.
    let echo = AtomicFloat(0)
    let flanger = AtomicFloat(0)
    let phaser = AtomicFloat(0)
    let pingPong = AtomicFloat(0)
    let triggerBrake = Atomic<Bool>(false)
    let braking = Atomic<Bool>(false)
    /// Seconds per beat, as heard.
    let beat = AtomicFloat(0.5)

    private struct Line {
        static let size = 1 << 17 // 2.9 s at 44.1 kHz
        let samples: UnsafeMutablePointer<Float>

        init() {
            samples = .allocate(capacity: Self.size)
            samples.initialize(repeating: 0, count: Self.size)
        }

        /// Linear interpolation is enough for slowly moving delays.
        func read(_ write: Int, delay: Float) -> Float {
            let whole = Int(delay), t = delay - Float(whole), mask = Self.size - 1
            let a = samples[(write - whole) & mask], b = samples[(write - whole - 1) & mask]
            return a + (b - a) * t
        }
    }

    private struct Phaser {
        var a: Float = 0, b: Float = 0, c: Float = 0, d: Float = 0

        mutating func process(_ input: Float, coefficient k: Float) -> Float {
            // Four all-pass stages produce moving notches when mixed with the dry signal.
            let x = k * input + a
            a = input - k * x
            let y = k * x + b
            b = x - k * y
            let z = k * y + c
            c = y - k * z
            let out = k * z + d
            d = z - k * out
            return out
        }
    }

    private let sampleRate: Float
    private var phaseL = Phaser(), phaseR = Phaser()
    private var phaserMix: Float = 0, pingSend: Float = 0
    private let pingL = Line(), pingR = Line(), brakeL = Line(), brakeR = Line()
    private var brakeLength = 0, brakeLeft = 0
    private let echoL = Line(), echoR = Line(), flangeL = Line(), flangeR = Line()
    private var write = 0
    private var echoSend: Float = 0, echoDelay: Float = 0, echoFeedback: Float = 0.4
    private var dampL: Float = 0, dampR: Float = 0
    private var flangerMix: Float = 0, phase: Float = 0

    init(sampleRate: Double) { self.sampleRate = Float(sampleRate) }

    deinit { [echoL, echoR, flangeL, flangeR, pingL, pingR, brakeL, brakeR].forEach { $0.samples.deallocate() } }

    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, count: Int) {
        let echoTarget = echo.value, flangerTarget = flanger.value
        let phaserTarget = phaser.value, pingTarget = pingPong.value
        let beatFrames = beat.value * sampleRate
        let delayTarget = min(max(beatFrames / 2, 64), Float(Line.size - 4))
        if echoDelay == 0 { echoDelay = delayTarget }
        // Switched off, the echo stops taking new sound but what is in it rings out.
        if echoTarget > 0 { echoFeedback = 0.35 + 0.4 * echoTarget }
        let phaseStep = 1 / max(beatFrames * 8, 1) // one sweep every 8 beats
        let mask = Line.size - 1
        if triggerBrake.exchange(false, ordering: .acquiringAndReleasing), brakeLeft == 0 {
            brakeLength = Int(delayTarget * 2)
            brakeLeft = brakeLength
        }

        for i in 0..<count {
            echoSend += (echoTarget - echoSend) * 0.002
            flangerMix += (flangerTarget - flangerMix) * 0.002
            echoDelay += (delayTarget - echoDelay) * 0.0002
            var x = l[i], y = r[i]
            var send = echoSend
            if brakeLeft > 0 {
                // A quadratic delay slows the read head linearly to a stop over one beat.
                brakeL.samples[write] = x
                brakeR.samples[write] = y
                let elapsed = Float(brakeLength - brakeLeft)
                let lag = elapsed * elapsed / (2 * Float(brakeLength))
                let wet = min(1, Float(brakeLeft) / (0.012 * sampleRate))
                let gain = min(1, 4 * Float(brakeLeft) / Float(brakeLength))
                x += (brakeL.read(write, delay: lag) * gain - x) * wet
                y += (brakeR.read(write, delay: lag) * gain - y) * wet
                send = max(send, 0.55 * wet * min(1, elapsed / 200))
                brakeLeft -= 1
            }

            phase += phaseStep
            if phase >= 1 { phase -= 1 }
            let sweep = 1 - abs(2 * phase - 1) // triangle, 0...1
            let delay = (0.0005 + 0.0055 * sweep * sweep) * sampleRate
            let fx = flangeL.read(write, delay: delay), fy = flangeR.read(write, delay: delay)
            flangeL.samples[write] = x + fx * 0.6 * flangerMix
            flangeR.samples[write] = y + fy * 0.6 * flangerMix
            let level = 1 / (1 + 0.6 * flangerMix)
            x = (x + fx * flangerMix) * level
            y = (y + fy * flangerMix) * level

            phaserMix += (phaserTarget * 0.5 - phaserMix) * 0.002
            if phaserMix > 0.00001 {
                let k = -0.98 + 0.42 * sweep * sweep
                x += (phaseL.process(x, coefficient: k) - x) * phaserMix
                y += (phaseR.process(y, coefficient: k) - y) * phaserMix
            }
            pingSend += (pingTarget - pingSend) * 0.002
            let px = pingL.read(write, delay: echoDelay), py = pingR.read(write, delay: echoDelay)
            pingL.samples[write] = (x + y) * 0.5 * pingSend + py * 0.55
            pingR.samples[write] = px * 0.55

            let ex = echoL.read(write, delay: echoDelay), ey = echoR.read(write, delay: echoDelay)
            // Each repeat is a little darker than the last.
            dampL += (ex - dampL) * 0.5
            dampR += (ey - dampR) * 0.5
            echoL.samples[write] = x * send + dampL * echoFeedback
            echoR.samples[write] = y * send + dampR * echoFeedback
            l[i] = x + ex * 0.8 + px * 0.8
            r[i] = y + ey * 0.8 + py * 0.8
            write = (write + 1) & mask
        }
        braking.store(brakeLeft > 0, ordering: .releasing)
    }
}
