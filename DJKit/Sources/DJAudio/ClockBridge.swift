import Synchronization

/// Carries audio from one device's thread to another's.
///
/// Two devices never run at exactly the same speed. The reader measures how much audio is waiting
/// and plays a tiny bit faster or slower to keep that steady, so it neither runs dry nor falls behind.
/// One writer and one reader; no locks, no allocation.
final class ClockBridge: AudioKernel, @unchecked Sendable {
    private static let size = 1 << 15
    private static let mask = size - 1
    /// Largest speed correction: 0.5%, too small to hear.
    private static let maxCorrection = 0.005

    private let left = UnsafeMutablePointer<Float>.allocate(capacity: size)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: size)
    private let written = Atomic<Int>(0)
    private let largestWrite = Atomic<Int>(512)

    // Reader only.
    private var position = 0.0
    private var isPrimed = false
    private var largestRead = 0.0
    private var averageError = 0.0
    private var gain: Float = 0

    /// Times the reader ran out of audio.
    let dropouts = Atomic<Int>(0)

    init() {
        left.initialize(repeating: 0, count: Self.size)
        right.initialize(repeating: 0, count: Self.size)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    /// Takes the audio and leaves silence, so it is not heard on the writer's own device.
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, count: Int) {
        let start = written.load(ordering: .relaxed)
        for i in 0..<count {
            left[(start + i) & Self.mask] = l[i]
            right[(start + i) & Self.mask] = r[i]
            l[i] = 0
            r[i] = 0
        }
        if count > largestWrite.load(ordering: .relaxed) { largestWrite.store(count, ordering: .relaxed) }
        written.store(start + count, ordering: .releasing)
    }

    /// - Parameter ratio: writer sample rate divided by reader sample rate.
    func read(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, count: Int, ratio: Double) {
        let end = Double(written.load(ordering: .acquiring))
        let need = Double(count) * ratio
        largestRead = max(largestRead, need)
        // Just enough to cover one block from each side arriving at the worst moment.
        let target = Double(largestWrite.load(ordering: .relaxed)) + largestRead + 128

        var waiting = end - position
        if isPrimed, waiting < need * (1 + Self.maxCorrection) + 4 {
            dropouts.wrappingAdd(1, ordering: .relaxed)
            isPrimed = false
        }
        if !isPrimed || waiting > target * 3 + 4096 {
            guard end >= target else { return silence(l, r, count) }
            position = (end - target).rounded(.down)
            waiting = target
            if !isPrimed, end == lastEnd { return silence(l, r, count) } // the writer has stopped
            isPrimed = true
            averageError = 0
            gain = 0
        }
        lastEnd = end

        averageError += (waiting - target - averageError) * min(Double(count) * ratio / 22_050, 1)
        let step = ratio * (1 + min(max(averageError * 1e-5, -Self.maxCorrection), Self.maxCorrection))
        for i in 0..<count {
            let index = Int(position)
            let t = Float(position - Double(index))
            gain = min(gain + 0.002, 1)
            l[i] = sample(left, index, t) * gain
            r[i] = sample(right, index, t) * gain
            position += step
        }
    }

    private var lastEnd = 0.0

    private func silence(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ count: Int) {
        lastEnd = Double(written.load(ordering: .relaxed))
        l.update(repeating: 0, count: count)
        r.update(repeating: 0, count: count)
    }

    @inline(__always)
    private func sample(_ data: UnsafeMutablePointer<Float>, _ index: Int, _ t: Float) -> Float {
        let a = data[(index - 1) & Self.mask], b = data[index & Self.mask]
        let c = data[(index + 1) & Self.mask], d = data[(index + 2) & Self.mask]
        let c1 = 0.5 * (c - a), c2 = a - 2.5 * b + 2 * c - 0.5 * d, c3 = 0.5 * (d - a) + 1.5 * (b - c)
        return ((c3 * t + c2) * t + c1) * t + b
    }
}
