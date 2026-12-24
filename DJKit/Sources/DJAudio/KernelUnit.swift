import AVFoundation

/// Stereo processing on the audio thread, in place.
protocol AudioKernel: AnyObject, Sendable {
    func process(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, count: Int)
}

/// Hosts an `AudioKernel` in an audio engine.
final class KernelUnit: AUAudioUnit {
    private let slot = KernelSlot()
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

    /// Set once, before the engine starts.
    private final class KernelSlot: @unchecked Sendable {
        var kernel: (any AudioKernel)?
    }

    private static let component = AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: 0x646A_6678 /* djfx */,
        componentManufacturer: 0x444A_4D63 /* DJMc */, componentFlags: 0, componentFlagsMask: 0)
    private static let register: Void = AUAudioUnit.registerSubclass(
        KernelUnit.self, as: component, name: "DJMac: Processor", version: 1)

    static func makeNode(_ kernel: any AudioKernel) -> AVAudioUnitEffect {
        _ = register
        let node = AVAudioUnitEffect(audioComponentDescription: component)
        (node.auAudioUnit as! KernelUnit).slot.kernel = kernel
        return node
    }

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: MixEngine.sampleRate, channels: 2)!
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
        let slot = slot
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
            slot.kernel?.process(left, right, count: Int(frames))
            return noErr
        }
    }
}
