import Accelerate
import AVFoundation

public struct BeatGrid: Sendable, Equatable {
    public var bpm: Double
    /// Seconds to the first beat of a bar. Beats repeat evenly before and after it.
    public var firstBeat: Double

    public init(bpm: Double, firstBeat: Double) {
        self.bpm = bpm
        self.firstBeat = firstBeat
    }
}

/// Estimates one constant tempo for a whole track, and where its beats fall.
///
/// 1. Onset envelope: how much the spectrum brightens, 100 times per second.
/// 2. Autocorrelation over 8 beats picks the tempo.
/// 3. A Fourier sum over the full track refines it to about 0.01 BPM.
/// 4. Folding the track at that tempo shows where in each beat the kick starts.
public enum BPMDetector {
    static let searchRange = 70.0...180.0
    private static let log2Size = 10
    private static let size = 1 << log2Size

    struct Onsets {
        /// Spectral change over all frequencies, and below about 170 Hz.
        var full: [Float] = []
        var key: MusicalKey?
        var low: [Float] = []
        /// Loudness, at `loudnessPerFrame` times the rate.
        var loudness: [Float] = []
        /// Values per second in `full` and `low`.
        var rate: Double
        /// From the start of an analysis frame to the attack it reacts to.
        var delay: Double
    }

    static let loudnessPerFrame = 10

    /// Slow: call off the main thread. Returns nil if no beat is found.
    /// - Parameter knownBPM: skips tempo detection and only locates the beats.
    public static func detect(url: URL, knownBPM: Double? = nil) throws -> BeatGrid? {
        try analyze(url: url, knownBPM: knownBPM).grid
    }

    static func analyze(url: URL, knownBPM: Double?) throws -> (grid: BeatGrid?, key: MusicalKey?, energy: Int?) {
        let onsets = try onsets(url: url)
        guard let bpm = knownBPM ?? tempo(envelope: onsets.full, rate: onsets.rate),
              let firstBeat = firstBeat(onsets, bpm: bpm) else { return (nil, onsets.key, energy(onsets, bpm: knownBPM)) }
        return (BeatGrid(bpm: bpm, firstBeat: firstBeat), onsets.key, energy(onsets, bpm: bpm))
    }

    /// Relative 1–10 estimate from attack density, sustained level and tempo.
    /// Normalize against the track itself so mastering gain has little influence.
    static func energy(_ input: Onsets, bpm: Double?) -> Int? {
        let flux = input.full
        guard flux.count >= Int(input.rate), let peak = input.loudness.max(), peak > 0.001 else { return nil }
        let mean = flux.reduce(0, +) / Float(flux.count)
        var hits = 0, last = -100
        for i in 1..<(flux.count - 1) where i - last >= Int(input.rate * 0.075) {
            if flux[i] > mean * 1.5 && flux[i] > flux[i - 1] && flux[i] >= flux[i + 1] {
                hits += 1
                last = i
            }
        }
        let density = min(1, Double(hits) * input.rate / Double(flux.count) / 7)
        let sustain = min(1, Double(input.loudness.reduce(0, +) / Float(input.loudness.count) / peak) * 3)
        let pace = min(1, max(0, ((bpm ?? 100) - 70) / 80))
        let score = 1 + 4 * density + 3 * sustain + 2 * pace
        return score.isFinite ? Int(score.rounded()) : nil
    }

    // MARK: Onsets

    static func onsets(url: URL) throws -> Onsets {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let hop = Int((format.sampleRate / 100).rounded())
        let rate = format.sampleRate / Double(hop)
        var result = Onsets(rate: rate, delay: 0.75 * Double(size) / format.sampleRate)
        let chunk: AVAudioFrameCount = 65_536
        guard file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk),
              let fft = vDSP_create_fftsetup(vDSP_Length(log2Size), FFTRadix(kFFTRadix2))
        else { return result }
        defer { vDSP_destroy_fftsetup(fft) }

        let half = size / 2
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        var windowed = [Float](repeating: 0, count: size)
        var real = [Float](repeating: 0, count: half)
        var imaginary = [Float](repeating: 0, count: half)
        var spectrum = [Float](repeating: 0, count: half)
        var previous = [Float](repeating: 0, count: half)
        var pending: [Float] = []
        let keys = KeyDetector()

        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: chunk)
            let count = Int(buffer.frameLength)
            guard count > 0, let data = buffer.floatChannelData else { break }
            var mono = Array(UnsafeBufferPointer(start: data[0], count: count))
            if format.channelCount > 1 {
                vDSP.add(mono, UnsafeBufferPointer(start: data[1], count: count), result: &mono)
            }
            keys?.add(mono, rate: format.sampleRate)
            pending += mono

            var start = 0
            while start + size <= pending.count {
                vDSP.multiply(pending[start..<(start + size)], window, result: &windowed)
                real.withUnsafeMutableBufferPointer { re in
                    imaginary.withUnsafeMutableBufferPointer { im in
                        var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                        windowed.withUnsafeBytes {
                            vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                        }
                        vDSP_fft_zrip(fft, &split, 1, vDSP_Length(log2Size), FFTDirection(FFT_FORWARD))
                        vDSP_zvabs(&split, 1, &spectrum, 1, vDSP_Length(half))
                    }
                }
                // Log compression lets quiet hi-hats count next to loud kicks.
                var flux: Float = 0
                var lowFlux: Float = 0
                for bin in 1..<half {
                    let level = log1p(spectrum[bin])
                    let rise = max(level - previous[bin], 0)
                    flux += rise
                    if bin <= 4 { lowFlux += rise }
                    previous[bin] = level
                }
                result.full.append(flux)
                result.low.append(lowFlux)
                for part in 0..<loudnessPerFrame {
                    let from = start + part * hop / loudnessPerFrame
                    let to = start + (part + 1) * hop / loudnessPerFrame
                    result.loudness.append(vDSP.rootMeanSquare(pending[from..<to]))
                }
                start += hop
            }
            pending.removeFirst(start)
        }
        result.key = keys?.key
        return result
    }

    // MARK: Tempo

    static func tempo(envelope: [Float], rate: Double) -> Double? {
        let onsets = flatten(envelope, radius: Int(rate / 2))
        let beats = 8
        let maxLag = Int(Double(beats) * 60 / searchRange.lowerBound * rate) + 2
        // Need clearly more audio than the longest lag compared.
        guard onsets.count > maxLag * 3 / 2 else { return nil }

        let correlation = (0...maxLag).map { lag -> Double in
            let count = onsets.count - lag
            let sum = onsets.withUnsafeBufferPointer { pointer in
                var result: Float = 0
                vDSP_dotpr(pointer.baseAddress!, 1, pointer.baseAddress! + lag, 1, &result, vDSP_Length(count))
                return result
            }
            return Double(sum) / Double(count)
        }
        guard correlation[0] > 1e-6 else { return nil }

        var best = (bpm: 0.0, score: 0.0)
        for bpm in stride(from: searchRange.lowerBound, through: searchRange.upperBound, by: 0.1) {
            let period = 60 / bpm * rate
            var score = 0.0
            for beat in 1...beats {
                let lag = period * Double(beat)
                let index = Int(lag)
                let t = lag - Double(index)
                score += correlation[index] * (1 - t) + correlation[index + 1] * t
            }
            // Half and double tempo score alike; prefer the usual DJ range around 115.
            let octaves = log2(bpm / 115)
            score *= exp(-2 * octaves * octaves)
            if score > best.score { best = (bpm, score) }
        }
        guard best.score / Double(beats) > correlation[0] * 0.03 else { return nil }
        return snap(refine(best.bpm, onsets: onsets, rate: rate))
    }

    /// Subtracts the local average and keeps the peaks, then removes the mean.
    private static func flatten(_ envelope: [Float], radius: Int) -> [Float] {
        guard envelope.count > radius * 2, radius > 0 else { return [] }
        var sums = [0.0]
        sums.reserveCapacity(envelope.count + 1)
        for value in envelope { sums.append(sums.last! + Double(value)) }
        var result = envelope.indices.map { i -> Float in
            let from = max(i - radius, 0), to = min(i + radius + 1, envelope.count)
            return max(envelope[i] - Float((sums[to] - sums[from]) / Double(to - from)), 0)
        }
        let mean = vDSP.mean(result)
        vDSP.add(-mean, result, result: &result)
        return result
    }

    private static func refine(_ bpm: Double, onsets: [Float], rate: Double) -> Double {
        func search(around center: Double, step: Double, count: Int) -> Double {
            var best = (bpm: center, strength: 0.0)
            for index in -count...count {
                let candidate = center + Double(index) * step
                let strength = [1.0, 2, 4].reduce(0) { total, harmonic in
                    total + magnitude(onsets, cyclesPerSample: candidate / 60 * harmonic / rate)
                }
                if strength > best.strength { best = (candidate, strength) }
            }
            return best.bpm
        }
        return search(around: search(around: bpm, step: 0.02, count: 50), step: 0.002, count: 12)
    }

    /// Strength of one frequency in the signal, using a rotating phasor.
    private static func magnitude(_ x: [Float], cyclesPerSample: Double) -> Double {
        let stepCos = cos(2 * .pi * cyclesPerSample), stepSin = sin(2 * .pi * cyclesPerSample)
        var c = 1.0, s = 0.0, re = 0.0, im = 0.0
        x.withUnsafeBufferPointer { samples in
            for sample in samples {
                re += Double(sample) * c
                im += Double(sample) * s
                (c, s) = (c * stepCos - s * stepSin, s * stepCos + c * stepSin)
            }
        }
        return (re * re + im * im).squareRoot()
    }

    /// Produced music nearly always has a whole-number tempo.
    private static func snap(_ bpm: Double) -> Double {
        abs(bpm - bpm.rounded()) <= 0.05 ? bpm.rounded() : (bpm * 1000).rounded() / 1000
    }

    // MARK: Beat position

    static func firstBeat(_ onsets: Onsets, bpm: Double) -> Double? {
        guard let phase = beatPhase(onsets, bpm: bpm) else { return nil }
        // Assume the music starts on the first beat of a bar.
        let threshold = (onsets.loudness.max() ?? 0) * 0.1
        let start = Double(onsets.loudness.firstIndex { $0 > threshold } ?? 0)
            / (onsets.rate * Double(loudnessPerFrame))
        let period = 60 / bpm
        return phase + max(((start - phase - 0.03) / period).rounded(.up), 0) * period
    }

    /// Seconds from the start of the file to the first beat position, less than one beat.
    static func beatPhase(_ onsets: Onsets, bpm: Double) -> Double? {
        let period = 60 / bpm
        let radius = Int(onsets.rate / 2)
        let low = flatten(onsets.low, radius: radius), full = flatten(onsets.full, radius: radius)
        guard !full.isEmpty else { return nil }

        // Coarse: the kick marks the beat. Off-beat hi-hats are often louder overall, so bass counts most.
        let lowProfile = fold(low, period: period * onsets.rate, bins: 64)
        let fullProfile = fold(full, period: period * onsets.rate, bins: 64)
        let lowScale = max(lowProfile.max()!, 1e-9), fullScale = max(fullProfile.max()!, 1e-9)
        let scores = zip(lowProfile, fullProfile).map { $0 / lowScale + 0.3 * $1 / fullScale }
        let coarse = (Double(scores.indices.max { scores[$0] < scores[$1] }!) + 0.5) / 64 * period + onsets.delay

        // Fine: the steepest rise in loudness close to that point.
        let rate = onsets.rate * Double(loudnessPerFrame)
        let rises = zip(onsets.loudness.dropFirst(), onsets.loudness).map { max($0 - $1, 0) }
        let bins = Int(period * rate)
        let profile = fold(rises, period: period * rate, bins: bins)
        func smooth(_ bin: Int) -> Double { (-1...1).reduce(0) { $0 + profile[(bin + $1 + bins) % bins] } }
        let center = Int(coarse / period * Double(bins))
        let window = Int(0.03 * rate)
        let best = (center - window...center + window)
            .map { ($0 % bins + bins) % bins }
            .max { smooth($0) < smooth($1) }!
        return ((Double(best) + 1) / Double(bins) * period).truncatingRemainder(dividingBy: period)
    }

    /// Averages the signal over all beats, giving its typical shape within one beat.
    private static func fold(_ x: [Float], period: Double, bins: Int) -> [Double] {
        var sums = [Double](repeating: 0, count: bins), counts = sums
        for (index, value) in x.enumerated() {
            let beats = Double(index) / period
            let bin = min(Int((beats - beats.rounded(.down)) * Double(bins)), bins - 1)
            sums[bin] += Double(value)
            counts[bin] += 1
        }
        return zip(sums, counts).map { $1 > 0 ? $0 / $1 : 0 }
    }
}
