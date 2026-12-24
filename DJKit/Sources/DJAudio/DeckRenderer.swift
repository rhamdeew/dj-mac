import Accelerate
import AVFoundation
import Synchronization
import simd

/// Plays one decoded track at a variable rate.
///
/// `render` runs on the audio thread: it must not lock, allocate or retain.
/// Everything shared with it goes through atomics. Track memory is protected by
/// a hazard pointer, so a replaced track is freed only once the audio thread
/// can no longer be reading it.
final class DeckRenderer: @unchecked Sendable {
    private static let noSeek = Double.nan.bitPattern
    private static let rampSeconds = 0.004
    /// How tightly the track follows the hand while scratching, in radians per second.
    private static let scratchStiffness = 90.0
    /// A nudge is absorbed at 1/this seconds, but never bends the speed more than `maxBend`.
    private static let nudgeSpeed = 12.0
    private static let maxBend = 0.5
    /// Key lock plays at original speed and skips or repeats up to twice this much to keep up.
    /// 10 ms finds matching waves down to 50 Hz while keeping beats tight.
    private static let maxDrift = 0.01
    private static let spliceSeconds = 0.01

    private let outputRate: Double

    // Shared with the audio thread.
    private let current = Atomic<UInt>(0)
    private let hazard = Atomic<UInt>(0)
    private let playing = Atomic<Bool>(false)
    private let rateBits = Atomic<UInt64>(1.0.bitPattern)
    private let seekBits = Atomic<UInt64>(DeckRenderer.noSeek)
    private let positionBits = Atomic<UInt64>(0.0.bitPattern)
    private let velocityBits = Atomic<UInt64>(0.0.bitPattern)
    private let renderedAt = Atomic<UInt64>(0)
    /// Odd while the three values above are being written.
    private let publishCount = Atomic<UInt64>(0)
    private let scratching = Atomic<Bool>(false)
    private let keyLock = Atomic<Bool>(false)
    private let slipPad = SlipPadControl()
    private let vocals = AtomicFloat(1), drums = AtomicFloat(1), bass = AtomicFloat(1), other = AtomicFloat(1)
    private var renderGains = SIMD4<Float>(repeating: 1)
    private let stemsDry = Atomic<Bool>(true)
    // Positive values are timed frame counts. Negative values control the manual REV pad.
    private static let startReverse = -1
    private static let stopReverse = -2
    private let reverseRequest = Atomic<Int>(0)
    private let reversing = Atomic<Bool>(false)
    /// Loop in seconds; no loop when the end is not after the start. `loopCount` is odd while they change.
    private let loopStart = Atomic<UInt64>(0.0.bitPattern)
    private let loopEnd = Atomic<UInt64>(0.0.bitPattern)
    private let loopCount = Atomic<UInt64>(0)
    /// Seconds moved by the hand, not yet picked up by the audio thread.
    private let scratchBits = Atomic<UInt64>(0.0.bitPattern)
    private let nudgeBits = Atomic<UInt64>(0.0.bitPattern)
    private let jumpBits = Atomic<UInt64>(0.0.bitPattern)

    // Control thread only.
    private var loaded: LoadedTrack?
    private var retired: [LoadedTrack] = []
    private var releaseWhenDry = false

    // Audio thread only.
    private var renderTrackID: UInt64 = 0
    private var renderPosition = 0.0
    private var reversePosition = 0.0
    private var reverseLeft = 0
    private var reverseLength = 0
    private var slip = SlipVoice()
    private var renderGain: Float = 0
    /// Actual speed: 1 is normal, negative is backwards.
    private var renderVelocity = 0.0
    private var scratchTarget = 0.0
    private var wasScratching = false
    private var isRecovering = false
    private var nudgeLeft = 0.0
    private var jumpLeft = 0.0
    /// Where samples are read. Equals the position, except under key lock where it drifts around it.
    private var renderReadPosition = 0.0
    private var wasLocked = false
    /// The earlier read position, fading out after a splice.
    private var fadingPosition = 0.0
    private var fadeLeft = 0
    private var renderLoop = (start: 0.0, end: 0.0)
    /// True once playback is inside the loop. Playing past a loop without entering it does not jump back.
    private var isInLoop = false

    init(outputRate: Double) {
        self.outputRate = outputRate
    }

    // MARK: Control thread

    func setSlipPad(start: Double, duration: Double, gated: Bool) {
        guard let loaded, start >= 0, duration >= 0, start + duration <= loaded.duration else { return }
        slipPad.set(start: start, duration: duration, gated: gated)
    }

    var isReversing: Bool { reversing.load(ordering: .relaxed) }

    func setReverse(_ on: Bool) {
        guard !on || isPlaying else { return }
        reverseRequest.store(on ? Self.startReverse : Self.stopReverse, ordering: .releasing)
    }

    func slipReverse(seconds: Double) {
        guard isPlaying, !isReversing, seconds.isFinite, seconds > 0 else { return }
        reverseRequest.store(Int(min(seconds, 2) * outputRate), ordering: .releasing)
    }

    var isPlaying: Bool {
        get { playing.load(ordering: .acquiring) }
        set { playing.store(newValue, ordering: .releasing) }
    }

    var rate: Double {
        get { Double(bitPattern: rateBits.load(ordering: .relaxed)) }
        set { rateBits.store(newValue.bitPattern, ordering: .relaxed) }
    }

    /// Keeps the original pitch at any speed.
    var isKeyLocked: Bool {
        get { keyLock.load(ordering: .relaxed) }
        set { keyLock.store(newValue, ordering: .relaxed) }
    }

    /// Repeats a range, in seconds. Nil plays on.
    func setLoop(_ range: ClosedRange<Double>?) {
        loopCount.wrappingAdd(1, ordering: .sequentiallyConsistent)
        loopStart.store((range?.lowerBound ?? 0).bitPattern, ordering: .sequentiallyConsistent)
        loopEnd.store((range?.upperBound ?? 0).bitPattern, ordering: .sequentiallyConsistent)
        loopCount.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }

    /// Seconds into the track. A seek not yet picked up counts as done.
    var position: Double {
        let pending = Double(bitPattern: seekBits.load(ordering: .acquiring))
        return pending.isNaN ? Double(bitPattern: positionBits.load(ordering: .acquiring)) : pending
    }

    /// Position estimated for this instant, for smooth drawing. `position` only moves once per audio buffer.
    var displayPosition: Double { position(at: mach_absolute_time()) }

    /// Position estimated for a host time. Compare two decks at the same one, or a pause between the reads looks like drift.
    func position(at now: UInt64) -> Double {
        guard Double(bitPattern: seekBits.load(ordering: .acquiring)).isNaN else { return position }
        for _ in 0..<8 {
            let before = publishCount.load(ordering: .sequentiallyConsistent)
            let position = Double(bitPattern: positionBits.load(ordering: .sequentiallyConsistent))
            let velocity = Double(bitPattern: velocityBits.load(ordering: .sequentiallyConsistent))
            let time = renderedAt.load(ordering: .sequentiallyConsistent)
            guard before % 2 == 0, before == publishCount.load(ordering: .sequentiallyConsistent) else { continue }
            // The deck may have rendered again since `now`: then look back.
            let elapsed = now > time ? AVAudioTime.seconds(forHostTime: now - time) : -AVAudioTime.seconds(forHostTime: time - now)
            return max(position + velocity * min(elapsed, 0.05), 0)
        }
        return position
    }

    /// While on, the track moves only through `scratch(by:)`, like a hand on a record.
    var isScratching: Bool {
        get { scratching.load(ordering: .acquiring) }
        set {
            if newValue { scratchBits.store(0.0.bitPattern, ordering: .releasing) }
            scratching.store(newValue, ordering: .releasing)
        }
    }

    func scratch(by seconds: Double) { Self.add(seconds, to: scratchBits) }

    /// Shifts the track by briefly speeding it up or slowing it down.
    func nudge(by seconds: Double) { Self.add(seconds, to: nudgeBits) }

    /// Skips by some seconds without losing time: playback keeps running until the skip happens.
    func jump(by seconds: Double) { Self.add(seconds, to: jumpBits) }

    private static func add(_ value: Double, to bits: borrowing Atomic<UInt64>) {
        var old = bits.load(ordering: .relaxed)
        while true {
            let new = (Double(bitPattern: old) + value).bitPattern
            let result = bits.compareExchange(expected: old, desired: new, ordering: .acquiringAndReleasing)
            if result.exchanged { return }
            old = result.original
        }
    }

    func seek(to seconds: Double) {
        seekBits.store(seconds.bitPattern, ordering: .releasing)
    }

    var source: LoadedTrack? { loaded?.original ?? loaded }

    func setStem(_ stem: Stem, gain: Float) {
        guard gain.isFinite else { return }
        let level = min(max(gain, 0), 1)
        switch stem {
        case .vocals: vocals.value = level
        case .drums: drums.value = level
        case .bass: bass.value = level
        case .other: other.value = level
        }
    }

    func installStems(_ track: LoadedTrack) -> Bool {
        guard let loaded, loaded.header.pointee.id == track.header.pointee.id,
              track.header.pointee.stems != nil else { return false }
        releaseWhenDry = false
        retired.append(loaded)
        self.loaded = track
        current.store(UInt(bitPattern: track.header), ordering: .sequentiallyConsistent)
        collectRetired()
        return true
    }

    func releaseStems() {
        guard loaded?.original != nil else { return }
        for stem in Stem.allCases { setStem(stem, gain: 1) }
        releaseWhenDry = true
        collectRetired()
    }

    func setTrack(_ track: LoadedTrack) {
        releaseWhenDry = false
        for stem in Stem.allCases { setStem(stem, gain: 1) }
        isPlaying = false
        slipPad.set(start: 0, duration: 0, gated: false)
        reverseRequest.store(0, ordering: .releasing)
        isScratching = false
        setLoop(nil)
        nudgeBits.store(0.0.bitPattern, ordering: .releasing)
        jumpBits.store(0.0.bitPattern, ordering: .releasing)
        if let loaded { retired.append(loaded) }
        loaded = track
        current.store(UInt(bitPattern: track.header), ordering: .sequentiallyConsistent)
        seek(to: 0)
        collectRetired()
    }

    func collectRetired() {
        // Let the gain ramp finish before retiring the wet audio on the control thread.
        if releaseWhenDry, !isPlaying || stemsDry.load(ordering: .acquiring),
           let wet = loaded, let dry = wet.original {
            releaseWhenDry = false
            retired.append(wet)
            loaded = dry
            current.store(UInt(bitPattern: dry.header), ordering: .sequentiallyConsistent)
        }
        guard !retired.isEmpty else { return }
        let inUse = hazard.load(ordering: .sequentiallyConsistent)
        retired.removeAll { UInt(bitPattern: $0.header) != inUse }
    }

    // MARK: Audio thread

    func render(frameCount: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        var address = current.load(ordering: .sequentiallyConsistent)
        while true {
            hazard.store(address, ordering: .sequentiallyConsistent)
            let latest = current.load(ordering: .sequentiallyConsistent)
            if latest == address { break }
            address = latest
        }
        defer { hazard.store(0, ordering: .sequentiallyConsistent) }

        guard let header = UnsafePointer<TrackHeader>(bitPattern: address) else {
            left.update(repeating: 0, count: frameCount)
            right.update(repeating: 0, count: frameCount)
            return
        }
        var track = header.pointee
        let targetGains = track.stems == nil ? SIMD4<Float>(repeating: 1)
            : SIMD4<Float>(vocals.value, drums.value, bass.value, other.value)
        var position = renderPosition
        var gain = renderGain
        if track.id != renderTrackID {
            renderGains = SIMD4<Float>(repeating: 1)
            slip = SlipVoice()
            reverseLeft = 0
            renderTrackID = track.id
            position = 0
            gain = 0
            renderVelocity = 0
            wasScratching = false
            isRecovering = false
            nudgeLeft = 0
            jumpLeft = 0
            renderReadPosition = 0
            fadeLeft = 0
            isInLoop = false
        }

        var isPlaying = playing.load(ordering: .acquiring)
        let seek = seekBits.load(ordering: .acquiring)
        let seekSeconds = Double(bitPattern: seek)
        var seekPending = !seekSeconds.isNaN
        let rate = Double(bitPattern: rateBits.load(ordering: .relaxed))
        let framesPerStep = track.sampleRate / outputRate
        let dt = 1 / outputRate
        var velocity = renderVelocity
        var nudge = nudgeLeft + Double(bitPattern: nudgeBits.exchange(0.0.bitPattern, ordering: .acquiringAndReleasing))
        var jump = jumpLeft + Double(bitPattern: jumpBits.exchange(0.0.bitPattern, ordering: .acquiringAndReleasing))
        var recovering = isRecovering

        let isScratching = scratching.load(ordering: .acquiring)
        var target = scratchTarget
        if isScratching {
            if !wasScratching {
                target = position / track.sampleRate
                isInLoop = false
                if !isPlaying { velocity = 0 }
            }
            target += Double(bitPattern: scratchBits.exchange(0.0.bitPattern, ordering: .acquiringAndReleasing))
            target = min(max(target, 0), Double(track.frames) / track.sampleRate)
            nudge = 0
            jump = 0
            recovering = false
        } else if wasScratching {
            recovering = isPlaying
        }
        wasScratching = isScratching
        let locked = keyLock.load(ordering: .relaxed) && !isScratching
        var readPosition = renderReadPosition
        let fadeLength = Int(Self.spliceSeconds * outputRate)
        slipPad.update(&slip, sampleRate: track.sampleRate)
        if !isPlaying || isScratching || seekPending { slip.held = false }
        // A second read head runs backwards while transport, sync and key lock continue forward.
        let requested = reverseRequest.exchange(0, ordering: .acquiringAndReleasing)
        let reverseStep = framesPerStep * (locked ? 1 : rate)
        if requested > 0, reverseLeft == 0, readPosition >= Double(requested) * reverseStep {
            reversePosition = readPosition
            reverseLength = requested
            reverseLeft = requested
        }
        if requested == Self.startReverse, reverseStep > 0 {
            if reverseLeft == 0 { reversePosition = readPosition }
            let available = Int(max(0, reversePosition) / reverseStep)
            reverseLength = available + (reverseLeft > 0 ? fadeLength : 0)
            reverseLeft = available
        }
        if requested == Self.stopReverse || !isPlaying || seekPending || isScratching || jump != 0 {
            reverseLeft = min(reverseLeft, fadeLength)
        }
        let maxDrift = Self.maxDrift * track.sampleRate

        // If the loop is being changed right now, keep the last one for this block.
        let loopVersion = loopCount.load(ordering: .sequentiallyConsistent)
        let newLoop = (start: Double(bitPattern: loopStart.load(ordering: .sequentiallyConsistent)) * track.sampleRate,
                       end: Double(bitPattern: loopEnd.load(ordering: .sequentiallyConsistent)) * track.sampleRate)
        if loopVersion % 2 == 0, loopVersion == loopCount.load(ordering: .sequentiallyConsistent) { renderLoop = newLoop }
        let loop = renderLoop
        let loopLength = loop.end - loop.start
        if loopLength <= 0 { isInLoop = false }

        let ramp = Float(1 / (Self.rampSeconds * outputRate))
        let end = Double(track.frames)

        for i in 0..<frameCount {
            // Fade out before jumping, so seeking while playing does not click.
            if seekPending, gain <= 0 {
                position = min(max(seekSeconds * track.sampleRate, 0), end)
                seekPending = false
                target = position / track.sampleRate
                // Fails if a newer seek arrived; the next block handles that one.
                _ = seekBits.compareExchange(
                    expected: seek, desired: Self.noSeek, ordering: .acquiringAndReleasing)
            }
            if jump != 0, gain <= 0 {
                position = min(max(position + jump * track.sampleRate, 0), end)
                jump = 0
            }
            if isPlaying, !isScratching, !seekPending, position >= end {
                isPlaying = false
                gain = 0
                playing.store(false, ordering: .releasing)
            }
            gain = (isPlaying || isScratching) && !seekPending && jump == 0 ? min(gain + ramp, 1) : max(gain - ramp, 0)

            var level = gain
            if isScratching {
                // Critically damped spring: smooths the coarse steps of mouse and MIDI movement.
                let w = Self.scratchStiffness
                velocity += ((target - position / track.sampleRate) * w * w - 2 * w * velocity) * dt
                // A record held still is silent.
                level *= Float(min(abs(velocity) * 10, 1))
            } else if gain > 0 {
                if recovering {
                    velocity += (rate - velocity) * 40 * dt
                    if abs(velocity - rate) < 0.0001 { recovering = false }
                    level *= Float(min(abs(velocity) * 10, 1))
                } else if isPlaying {
                    velocity = rate
                }
                if nudge != 0 {
                    let bend = min(max(nudge * Self.nudgeSpeed, -Self.maxBend), Self.maxBend)
                    position += bend * dt * track.sampleRate
                    nudge = abs(nudge) < 1e-6 ? 0 : nudge - bend * dt
                }
            } else {
                velocity = 0
                // Nothing is playing, so move at once.
                position += nudge * track.sampleRate
                nudge = 0
            }

            position = min(max(position, 0), end)
            let useLock = locked && !recovering
            if gain <= 0 {
                readPosition = position
                fadeLeft = 0
            } else if useLock != wasLocked {
                // Blend over the small distance between the two read positions.
                fadingPosition = readPosition
                fadeLeft = fadeLength
                readPosition = position
            } else if !useLock {
                readPosition = position
            }
            wasLocked = useLock

            if level > 0 {
                if track.stems != nil {
                    if renderGains != targetGains {
                        renderGains += simd_clamp(targetGains - renderGains, SIMD4(repeating: -ramp), SIMD4(repeating: ramp))
                    }
                    track.gains = renderGains
                }
                var l = track.sample(rightChannel: false, at: readPosition)
                var r = track.sample(rightChannel: true, at: readPosition)
                if fadeLeft > 0 {
                    let old = Float(fadeLeft) / Float(fadeLength)
                    l += (track.sample(rightChannel: false, at: fadingPosition) - l) * old
                    r += (track.sample(rightChannel: true, at: fadingPosition) - r) * old
                    fadingPosition += framesPerStep
                    fadeLeft -= 1
                }
                if reverseLeft > 0 {
                    let edge = min(reverseLength - reverseLeft, reverseLeft)
                    let wet = Float(min(edge, fadeLength)) / Float(fadeLength)
                    l += (track.sample(rightChannel: false, at: reversePosition) - l) * wet
                    r += (track.sample(rightChannel: true, at: reversePosition) - r) * wet
                    reversePosition -= reverseStep
                    reverseLeft -= 1
                }
                if slip.held || slip.wet > 0 {
                    slip.process(track, step: framesPerStep * rate, ramp: ramp, l: &l, r: &r)
                }
                left[i] = l * level
                right[i] = r * level
            } else {
                reverseLeft = 0
                left[i] = 0
                right[i] = 0
            }
            position = min(max(position + velocity * framesPerStep, 0), end)
            if loopLength > 0, !isScratching {
                if position >= loop.start, position < loop.end {
                    isInLoop = true
                } else if isInLoop, position >= loop.end {
                    // Exact to the sample, so loops stay in time however long they run.
                    let back = ((position - loop.start) / loopLength).rounded(.down) * loopLength
                    position -= back
                    fadingPosition = readPosition + (useLock ? framesPerStep : velocity * framesPerStep)
                    fadeLeft = fadeLength
                    readPosition -= back
                }
            }
            if useLock, gain > 0 {
                readPosition += framesPerStep
                let drift = position - readPosition
                // Near original speed, close the gap by an inaudible speed change instead of splicing.
                let creep = abs(velocity - 1) < 0.001 ? min(max(drift / maxDrift * 0.01, -0.0015), 0.0015) : 0
                // Once caught up, read whole samples again for an exact copy of the original.
                readPosition = creep != 0 && abs(drift) < 0.01 ? position : readPosition + framesPerStep * creep
                if abs(drift) > maxDrift, fadeLeft == 0 {
                    fadingPosition = readPosition
                    fadeLeft = fadeLength
                    readPosition = Self.splice(
                        track, from: readPosition, to: position, reach: drift > 0 ? maxDrift : -maxDrift,
                        length: Int(Double(fadeLength) * framesPerStep))
                }
            }
        }

        if track.stems != nil { stemsDry.store(renderGains == SIMD4<Float>(repeating: 1), ordering: .releasing) }
        reversing.store(reverseLeft > 0, ordering: .relaxed)
        renderPosition = position
        renderGain = gain
        renderVelocity = velocity
        renderReadPosition = readPosition
        scratchTarget = target
        isRecovering = recovering
        nudgeLeft = nudge
        jumpLeft = jump

        publishCount.wrappingAdd(1, ordering: .sequentiallyConsistent)
        positionBits.store((position / track.sampleRate).bitPattern, ordering: .sequentiallyConsistent)
        velocityBits.store(velocity.bitPattern, ordering: .sequentiallyConsistent)
        renderedAt.store(mach_absolute_time(), ordering: .sequentiallyConsistent)
        publishCount.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }

    /// Finds the point between `target` and `target + reach` where the waveform best continues `from`,
    /// so switching there is hard to hear.
    private static func splice(
        _ track: TrackHeader, from: Double, to target: Double, reach: Double, length: Int
    ) -> Double {
        let start = Int(from)
        let low = Int(min(target, target + reach)), high = Int(max(target, target + reach))
        guard start >= 0, low >= 0, max(start, high) + length < track.frames else { return target }
        var best = Int(target), bestScore = -Float.infinity
        let count = vDSP_Length(length)
        for candidate in low...high {
            var match: Float = 0, energy: Float = 1e-9
            func add(_ channel: UnsafeMutablePointer<Float>) {
                var value: Float = 0
                vDSP_dotpr(channel + start, 1, channel + candidate, 1, &value, count)
                match += value
                vDSP_svesq(channel + candidate, 1, &value, count)
                energy += value
            }
            add(track.left)
            add(track.right)
            let score = match / energy.squareRoot()
            if score > bestScore { (best, bestScore) = (candidate, score) }
        }
        return Double(best) + from - Double(start)
    }

    /// Four-point cubic (Hermite) interpolation. Exact at whole-frame positions.
    @inline(__always)
    static func sample(_ data: UnsafeMutablePointer<Float>, _ frames: Int, _ position: Double) -> Float {
        let index = Int(position)
        let t = Float(position - Double(index))
        func at(_ i: Int) -> Float { i >= 0 && i < frames ? data[i] : 0 }
        let b = at(index)
        if t == 0 { return b }
        let a = at(index - 1), c = at(index + 1), d = at(index + 2)
        let c1 = 0.5 * (c - a)
        let c2 = a - 2.5 * b + 2 * c - 0.5 * d
        let c3 = 0.5 * (d - a) + 1.5 * (b - c)
        return ((c3 * t + c2) * t + c1) * t + b
    }
}
