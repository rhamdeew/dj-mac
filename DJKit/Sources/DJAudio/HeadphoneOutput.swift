import AVFoundation

/// Plays the headphone mix on its own device, separate from the main output.
@MainActor
final class HeadphoneOutput {
    private let bridge: ClockBridge
    private var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?
    private var deviceID: AudioDeviceID?

    var volume: Float = 0.7 {
        didSet { engine?.mainMixerNode.outputVolume = volume }
    }

    init(bridge: ClockBridge) { self.bridge = bridge }

    isolated deinit { stop() }

    var isRunning: Bool { engine?.isRunning ?? false }

    func start(on deviceID: AudioDeviceID) throws {
        if self.deviceID == deviceID, isRunning { return }
        stop()
        let engine = AVAudioEngine()
        try engine.outputNode.auAudioUnit.setDeviceID(deviceID)
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard rate > 0, let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw CocoaError(.featureUnsupported)
        }
        let source = Self.makeSource(bridge, format: format)
        let limiter = MixEngine.makeLimiter()
        engine.attach(source)
        engine.attach(limiter)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: limiter, format: format)
        engine.connect(limiter, to: engine.outputNode, format: format)
        engine.mainMixerNode.outputVolume = volume
        try engine.start()
        self.engine = engine
        self.deviceID = deviceID
        // The device changed its format, for example: build everything again.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let id = self.deviceID, !self.isRunning else { return }
                self.stop()
                try? self.start(on: id)
            }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.stop()
        engine = nil
        deviceID = nil
    }

    private nonisolated static func makeSource(_ bridge: ClockBridge, format: AVAudioFormat) -> AVAudioSourceNode {
        let ratio = MixEngine.sampleRate / format.sampleRate
        return AVAudioSourceNode(format: format) { _, _, frames, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count == 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else { return kAudioUnitErr_FormatNotSupported }
            bridge.read(left, right, count: Int(frames), ratio: ratio)
            return noErr
        }
    }
}
