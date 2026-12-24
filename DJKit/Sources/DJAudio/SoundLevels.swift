import Accelerate

/// How a stretch of a track sounds: loudness by frequency range, and which notes it uses.
public struct SoundLevels: Sendable {
    /// Below 150 Hz, up to 2.5 kHz, and above. Linear.
    public var bass = 0.0, mids = 0.0, highs = 0.0
    /// Strength of the notes C to B. Adds up to 1, or is all zero in silence.
    public var notes = [Double](repeating: 0, count: 12)
}

extension LoadedTrack {
    /// Measures `span` seconds from every start. Slow: call off the main thread.
    public func soundLevels(at starts: [Double], span: Double) throws -> [SoundLevels] {
        let power: vDSP_Length = 13, size = 1 << 13, half = size / 2
        guard let fft = vDSP_create_fftsetup(power, FFTRadix(kFFTRadix2)) else { throw TrackLoadError.outOfMemory }
        defer { vDSP_destroy_fftsetup(fft) }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        var samples = [Float](repeating: 0, count: size), spectrum = [Float](repeating: 0, count: half)
        var real = spectrum, imaginary = spectrum, magnitudes = spectrum
        let left = header.pointee.left, right = header.pointee.right, frames = header.pointee.frames
        let rate = header.pointee.sampleRate, binHz = rate / Double(size)
        func bin(_ hz: Double) -> Int { min(max(Int(hz / binHz), 1), half - 1) }
        let low = bin(150), middle = bin(2500)
        let tonal = bin(200)..<bin(2000)
        let notes = tonal.map { (Int((69 + 12 * log2(Double($0) * binHz / 440)).rounded()) % 12 + 12) % 12 }

        return try starts.map { start in
            try Task.checkCancellation()
            var result = SoundLevels(), windows = 0.0
            let from = max(Int(start * rate), 0), to = min(Int((start + span) * rate), frames)
            for position in stride(from: from, through: to - size, by: size) {
                // Add up the power of both channels, so that opposite phases do not cancel.
                vDSP.fill(&spectrum, with: 0)
                for channel in [left, right] {
                    vDSP.multiply(UnsafeBufferPointer(start: channel + position, count: size), window, result: &samples)
                    real.withUnsafeMutableBufferPointer { re in
                        imaginary.withUnsafeMutableBufferPointer { im in
                            var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                            samples.withUnsafeBytes {
                                vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                            }
                            vDSP_fft_zrip(fft, &split, 1, power, FFTDirection(FFT_FORWARD))
                            vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(half))
                        }
                    }
                    vDSP.add(spectrum, magnitudes, result: &spectrum)
                }
                result.bass += Double(vDSP.sum(spectrum[1..<low]))
                result.mids += Double(vDSP.sum(spectrum[low..<middle]))
                result.highs += Double(vDSP.sum(spectrum[middle...]))
                // The root keeps a single loud note from hiding the others.
                for (index, note) in zip(tonal, notes) { result.notes[note] += Double(spectrum[index].squareRoot()) }
                windows += 1
            }
            guard windows > 0 else { return result }
            let scale = 1 / Double(size)
            result.bass = (result.bass / windows).squareRoot() * scale
            result.mids = (result.mids / windows).squareRoot() * scale
            result.highs = (result.highs / windows).squareRoot() * scale
            let total = result.notes.reduce(0, +)
            if total > 0 { result.notes = result.notes.map { $0 / total } }
            return result
        }
    }
}
