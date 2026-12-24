import AVFoundation

/// Beat-timed echo and flanger. Runs on the audio thread: no locks, no allocation.
final class EffectsKernel: @unchecked Sendable {
    /// 0 is off.
    let echo = AtomicFloat(0)
    let flanger = AtomicFloat(0)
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

    private let sampleRate: Float
    private let echoL = Line(), echoR = Line(), flangeL = Line(), flangeR = Line()
    private var write = 0
    private var echoSend: Float = 0, echoDelay: Float = 0, echoFeedback: Float = 0.4
    private var dampL: Float = 0, dampR: Float = 0
    private var flangerMix: Float = 0, phase: Float = 0

    init(sampleRate: Double) { self.sampleRate = Float(sampleRate) }

    deinit { [echoL, echoR, flangeL, flangeR].forEach { $0.samples.deallocate() } }

    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, count: Int) {
        let echoTarget = echo.value, flangerTarget = flanger.value
        let beatFrames = beat.value * sampleRate
        let delayTarget = min(max(beatFrames / 2, 64), Float(Line.size - 4))
        if echoDelay == 0 { echoDelay = delayTarget }
        // Switched off, the echo stops taking new sound but what is in it rings out.
        if echoTarget > 0 { echoFeedback = 0.35 + 0.4 * echoTarget }
        let phaseStep = 1 / max(beatFrames * 8, 1) // one sweep every 8 beats
        let mask = Line.size - 1

        for i in 0..<count {
            echoSend += (echoTarget - echoSend) * 0.002
            flangerMix += (flangerTarget - flangerMix) * 0.002
            echoDelay += (delayTarget - echoDelay) * 0.0002
            var x = l[i], y = r[i]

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

            let ex = echoL.read(write, delay: echoDelay), ey = echoR.read(write, delay: echoDelay)
            // Each repeat is a little darker than the last.
            dampL += (ex - dampL) * 0.5
            dampR += (ey - dampR) * 0.5
            echoL.samples[write] = x * echoSend + dampL * echoFeedback
            echoR.samples[write] = y * echoSend + dampR * echoFeedback
            l[i] = x + ex * 0.8
            r[i] = y + ey * 0.8
            write = (write + 1) & mask
        }
    }
}

/// Hosts `EffectsKernel` in the audio engine.
final class EffectsUnit: AUAudioUnit {
    let kernel: EffectsKernel
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!
    private let spare = SpareBuffer()

    /// Used when the host gives no memory to render into. The system fetches the render block before
    /// allocating resources, so the block must look the buffer up on each call.
    private final class SpareBuffer: @unchecked Sendable {
        /// Only replaced in `allocateRenderResources`, while nothing renders.
        var buffer: AVAudioPCMBuffer? {
            didSet { (channels, capacity) = (buffer?.floatChannelData, buffer?.frameCapacity ?? 0) }
        }
        private(set) var channels: UnsafePointer<UnsafeMutablePointer<Float>>?
        private(set) var capacity: AUAudioFrameCount = 0
    }

    private static let component = AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: 0x646A_6678 /* djfx */,
        componentManufacturer: 0x444A_4D63 /* DJMc */, componentFlags: 0, componentFlagsMask: 0)
    private static let register: Void = AUAudioUnit.registerSubclass(
        EffectsUnit.self, as: component, name: "DJMac: Effects", version: 1)

    static func makeNode() -> (node: AVAudioUnitEffect, kernel: EffectsKernel) {
        _ = register
        let node = AVAudioUnitEffect(audioComponentDescription: component)
        return (node, (node.auAudioUnit as! EffectsUnit).kernel)
    }

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: MixEngine.sampleRate, channels: 2)!
        kernel = EffectsKernel(sampleRate: format.sampleRate)
        try super.init(componentDescription: componentDescription, options: options)
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: format)])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: format)])
    }

    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        spare.buffer = AVAudioPCMBuffer(pcmFormat: outputs[0].format, frameCapacity: maximumFramesToRender)
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let kernel = kernel
        let spare = spare
        return { _, timestamp, frames, _, output, _, pullInput in
            guard let pullInput, frames <= spare.capacity, let memory = spare.channels else { return kAudioUnitErr_NoConnection }
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            guard buffers.count == 2 else { return kAudioUnitErr_FormatNotSupported }
            for channel in 0..<2 where buffers[channel].mData == nil {
                buffers[channel].mData = UnsafeMutableRawPointer(memory[channel])
                buffers[channel].mDataByteSize = frames * 4
            }
            var flags = AudioUnitRenderActionFlags()
            let status = pullInput(&flags, timestamp, frames, 0, output)
            guard status == noErr else { return status }
            guard let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return kAudioUnitErr_NoConnection }
            kernel.process(left, right, count: Int(frames))
            return noErr
        }
    }
}
