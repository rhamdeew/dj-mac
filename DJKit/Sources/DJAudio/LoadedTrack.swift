import Accelerate
import AVFoundation
import Synchronization

/// Plain data the audio thread reads. Never touches reference counting.
struct TrackHeader {
    var id: UInt64
    var left: UnsafeMutablePointer<Float>
    var right: UnsafeMutablePointer<Float>
    var frames: Int
    var sampleRate: Double
    var stems: UnsafeMutablePointer<Float>?
    var gains = SIMD4<Float>(repeating: 1)

    @inline(__always)
    func sample(rightChannel: Bool, at position: Double) -> Float {
        let dry = DeckRenderer.sample(rightChannel ? right : left, frames, position)
        guard let stems, gains != SIMD4<Float>(repeating: 1) else { return dry }
        let channel = stems + (rightChannel ? frames : 0)
        // Other = original - vocals - drums - bass. Unity gain always plays the original samples.
        var value = dry * gains.w
        if gains.x != gains.w { value += (gains.x - gains.w) * DeckRenderer.sample(channel, frames, position) }
        if gains.y != gains.w { value += (gains.y - gains.w) * DeckRenderer.sample(channel + 2 * frames, frames, position) }
        if gains.z != gains.w { value += (gains.z - gains.w) * DeckRenderer.sample(channel + 4 * frames, frames, position) }
        return value
    }
}

/// Waveform for the zoomed view, at a fixed number of points per second.
public struct WaveformDetail: Sendable, Equatable {
    public static let pointsPerSecond = 200.0
    /// Peak level, 0...1.
    public var peaks: [Float] = []
    /// Stereo RMS of a typical loud passage, excluding quiet intros and gaps.
    public fileprivate(set) var programRMS: Float = 0
    /// Peak level below about 150 Hz: makes kicks visible in loud tracks.
    public var lows: [Float] = []

    public init() {}
}

public enum TrackLoadError: LocalizedError {
    case empty
    case outOfMemory

    public var errorDescription: String? {
        switch self {
        case .empty: "The file contains no audio."
        case .outOfMemory: "Not enough memory to decode this file."
        }
    }
}

/// A fully decoded stereo track. Samples are immutable after `init`.
public final class LoadedTrack: @unchecked Sendable {
    private static let nextID = Atomic<UInt64>(1)

    let header: UnsafeMutablePointer<TrackHeader>
    let original: LoadedTrack?
    private let stemSamples: StemSamples?
    public let url: URL
    /// Peak level per overview bin, 0...1.
    public let overview: [Float]
    public let detail: WaveformDetail

    public var duration: Double { Double(header.pointee.frames) / header.pointee.sampleRate }

    /// Decodes the whole file. Slow: call off the main thread.
    public init(url: URL, overviewBins: Int = 1000) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let chunk: AVAudioFrameCount = 65_536
        guard file.length > 0 else { throw TrackLoadError.empty }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw TrackLoadError.outOfMemory
        }

        let capacity = Int(file.length)
        let left = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        var frames = 0
        do {
            while frames < capacity, file.framePosition < file.length {
                try Task.checkCancellation()
                try file.read(into: buffer, frameCount: chunk)
                let count = min(Int(buffer.frameLength), capacity - frames)
                guard count > 0, let data = buffer.floatChannelData else { break }
                (left + frames).update(from: data[0], count: count)
                (right + frames).update(from: data[format.channelCount > 1 ? 1 : 0], count: count)
                frames += count
            }
            guard frames > 0 else { throw TrackLoadError.empty }
        } catch {
            left.deallocate()
            right.deallocate()
            throw error
        }

        original = nil
        stemSamples = nil
        self.url = url
        overview = Self.makeOverview(left: left, right: right, frames: frames, bins: overviewBins)
        detail = Self.makeDetail(left: left, right: right, frames: frames, sampleRate: format.sampleRate)
        header = .allocate(capacity: 1)
        header.initialize(to: TrackHeader(
            id: Self.nextID.wrappingAdd(1, ordering: .relaxed).oldValue,
            left: left, right: right, frames: frames, sampleRate: format.sampleRate
        ))
    }

    /// Publish a new immutable header with the same transport identity and PCM lifetime.
    init(original: LoadedTrack, stems: StemSamples) {
        self.original = original
        stemSamples = stems
        url = original.url
        overview = original.overview
        detail = original.detail
        header = .allocate(capacity: 1)
        header.initialize(to: original.header.pointee)
        header.pointee.stems = stems.data
    }

    deinit {
        if original == nil {
            header.pointee.left.deallocate()
            header.pointee.right.deallocate()
        }
        header.deinitialize(count: 1)
        header.deallocate()
    }

    private static func makeOverview(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, bins: Int
    ) -> [Float] {
        let count = min(bins, frames)
        return (0..<count).map { bin in
            let from = bin * frames / count
            return peak(left, right, from: from, count: (bin + 1) * frames / count - from)
        }
    }

    private static func peak(
        _ left: UnsafeMutablePointer<Float>, _ right: UnsafeMutablePointer<Float>, from: Int, count: Int
    ) -> Float {
        var l: Float = 0, r: Float = 0
        vDSP_maxmgv(left + from, 1, &l, vDSP_Length(count))
        vDSP_maxmgv(right + from, 1, &r, vDSP_Length(count))
        return min(max(l, r), 1)
    }

    private static func makeDetail(
        left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double
    ) -> WaveformDetail {
        // Second-order Butterworth low-pass.
        let k = tan(.pi * 150 / sampleRate), norm = 1 / (1 + 2.0.squareRoot() * k + k * k)
        let coefficients = [
            k * k * norm, 2 * k * k * norm, k * k * norm,
            2 * (k * k - 1) * norm, (1 - 2.0.squareRoot() * k + k * k) * norm,
        ].map(Float.init)

        let step = sampleRate / WaveformDetail.pointsPerSecond
        let points = Int(Double(frames) / step)
        let longest = Int(step) + 1
        // Two leading values carry the filter state from one block to the next.
        var input = [Float](repeating: 0, count: longest + 2), output = input
        var detail = WaveformDetail()
        // Measure both channels independently so out-of-phase stereo cannot cancel.
        let block = max(1, Int(sampleRate * 0.4))
        var levels: [Float] = []
        for start in stride(from: 0, to: frames, by: block) {
            let count = min(block, frames - start)
            let l = vDSP.rootMeanSquare(UnsafeBufferPointer(start: left + start, count: count))
            let r = vDSP.rootMeanSquare(UnsafeBufferPointer(start: right + start, count: count))
            let rms = sqrt((l * l + r * r) / 2)
            if rms.isFinite && rms > 0.003 { levels.append(rms) }
        }
        levels.sort()
        if !levels.isEmpty { detail.programRMS = levels[levels.count * 3 / 4] }
        detail.peaks.reserveCapacity(points)
        detail.lows.reserveCapacity(points)
        for point in 0..<points {
            let from = Int(Double(point) * step)
            let count = Int(Double(point + 1) * step) - from
            detail.peaks.append(peak(left, right, from: from, count: count))

            var low: Float = 0
            input.withUnsafeMutableBufferPointer { x in
                output.withUnsafeMutableBufferPointer { y in
                    var half: Float = 0.5
                    vDSP_vasm(left + from, 1, right + from, 1, &half, x.baseAddress! + 2, 1, vDSP_Length(count))
                    vDSP_deq22(x.baseAddress!, 1, coefficients, y.baseAddress!, 1, vDSP_Length(count))
                    vDSP_maxmgv(y.baseAddress! + 2, 1, &low, vDSP_Length(count))
                    (x[0], x[1], y[0], y[1]) = (x[count], x[count + 1], y[count], y[count + 1])
                }
            }
            detail.lows.append(min(low, 1))
        }
        return detail
    }
}
