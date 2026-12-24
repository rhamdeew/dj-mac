import AVFoundation
import Synchronization

/// One render thread feeds a preallocated stereo ring. Only the serial writer touches the file.
final class MixRecorder: AudioKernel, @unchecked Sendable {
    private static let capacity = 1 << 18
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let enabled = Atomic<Bool>(false)
    private let copying = Atomic<Bool>(false)
    private let overflow = Atomic<Bool>(false)
    private let written = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)

    private let writer = DispatchQueue(label: "DJMac.recording", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var file: AVAudioFile?
    private var buffer: AVAudioPCMBuffer?
    private var failure: Error?

    init() {
        left.initialize(repeating: 0, count: Self.capacity)
        right.initialize(repeating: 0, count: Self.capacity)
    }

    deinit {
        timer?.cancel()
        left.deallocate()
        right.deallocate()
    }

    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, count: Int) {
        guard enabled.load(ordering: .relaxed) else { return }
        copying.store(true, ordering: .sequentiallyConsistent)
        defer { copying.store(false, ordering: .sequentiallyConsistent) }
        guard enabled.load(ordering: .sequentiallyConsistent) else { return }
        let start = written.load(ordering: .relaxed)
        if start + count - consumed.load(ordering: .acquiring) > Self.capacity {
            overflow.store(true, ordering: .releasing)
            enabled.store(false, ordering: .sequentiallyConsistent)
            return
        }
        let offset = start % Self.capacity
        let first = min(count, Self.capacity - offset)
        (left + offset).update(from: l, count: first)
        (right + offset).update(from: r, count: first)
        if first < count {
            left.update(from: l + first, count: count - first)
            right.update(from: r + first, count: count - first)
        }
        written.store(start + count, ordering: .releasing)
    }

    enum Problem: LocalizedError {
        case busy, tooSlow, full
        var errorDescription: String? {
            switch self {
            case .busy: "A recording is already in progress."
            case .tooSlow: "Recording stopped because the disk could not keep up. The file contains the mix up to that point."
            case .full: "Recording stopped at the WAV size limit. Start a new recording to continue."
            }
        }
    }

    var seconds: Int { written.load(ordering: .acquiring) / Int(MixEngine.sampleRate) }
    var isCapturing: Bool { enabled.load(ordering: .acquiring) }

    func start(url: URL) throws {
        try writer.sync {
            guard timer == nil else { throw Problem.busy }
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: MixEngine.sampleRate,
                AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
            ]
            let output = try AVAudioFile(forWriting: url, settings: settings)
            guard let block = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 8192)
            else { throw TrackLoadError.outOfMemory }
            buffer = block
            file = output
            failure = nil
            written.store(0, ordering: .relaxed)
            consumed.store(0, ordering: .relaxed)
            overflow.store(false, ordering: .relaxed)
            let source = DispatchSource.makeTimerSource(queue: writer)
            source.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
            source.setEventHandler { [weak self] in self?.drain() }
            timer = source
            source.resume()
            enabled.store(true, ordering: .sequentiallyConsistent)
        }
    }

    func stop() throws {
        enabled.store(false, ordering: .sequentiallyConsistent)
        try writer.sync {
            guard let timer else { return }
            timer.cancel()
            self.timer = nil
            // Only the writer waits for the last in-flight copy, never the audio thread.
            while copying.load(ordering: .sequentiallyConsistent) { Thread.sleep(forTimeInterval: 0.0001) }
            drain()
            file?.close()
            file = nil
            buffer = nil
            if let failure { throw failure }
            if overflow.load(ordering: .acquiring) { throw Problem.tooSlow }
        }
    }

    private func drain() {
        guard failure == nil, let file, let buffer, let channels = buffer.floatChannelData else { return }
        var start = consumed.load(ordering: .relaxed)
        let end = written.load(ordering: .acquiring)
        do {
            while start < end {
                let offset = start % Self.capacity
                let count = min(end - start, Self.capacity - offset, Int(buffer.frameCapacity))
                // Stereo 24-bit PCM needs six bytes per frame. Reserve space for WAV headers.
                guard (start + count) * 6 < Int(UInt32.max) - 65_536 else { throw Problem.full }
                buffer.frameLength = AVAudioFrameCount(count)
                channels[0].update(from: left + offset, count: count)
                channels[1].update(from: right + offset, count: count)
                try file.write(from: buffer)
                start += count
                consumed.store(start, ordering: .releasing)
            }
        } catch {
            failure = error
            enabled.store(false, ordering: .sequentiallyConsistent)
        }
    }
}
