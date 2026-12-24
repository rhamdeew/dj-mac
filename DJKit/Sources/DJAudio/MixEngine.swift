import AVFoundation

public enum DeckID: String, CaseIterable, Codable, Sendable {
    case a, b

    public var other: DeckID { self == .a ? .b : .a }
}

public enum EQBand: Int, CaseIterable, Codable, Sendable {
    case low, mid, high
}

public enum Effect: String, CaseIterable, Codable, Sendable {
    case echo, reverb, flanger, phaser, pingPong
}

/// Deck and filter -> EQ -> channel fader -> echo and flanger -> master -> limiter -> output.
/// Reverb runs beside the last step. Effects come after the fader so they ring out when a deck is faded away.
/// Headphones hear chosen decks before their fader, blended with the main mix, on a device of their own.
@MainActor
public final class MixEngine {
    private struct Channel {
        let renderer: DeckRenderer
        let eq: AVAudioUnitEQ
        let fader: AVAudioMixerNode
        let filter: FilterKernel
        let effects: EffectsKernel
        let reverbSend: AVAudioMixerNode
        let cueSend: AVAudioMixerNode
        var volume: Float = 1
    }

    public nonisolated static let sampleRate = 44_100.0

    private let engine = AVAudioEngine()
    private let format = AVAudioFormat(standardFormatWithSampleRate: MixEngine.sampleRate, channels: 2)!
    private var channels: [DeckID: Channel] = [:]
    private var crossfader: Float = 0
    private var configObserver: (any NSObjectProtocol)?
    private let mainSend = AVAudioMixerNode()
    private let bridge = ClockBridge()
    private let recorder = MixRecorder()
    let headphones: HeadphoneOutput
    private var devices: OutputDevices?
    private var cuedDecks: Set<DeckID> = []
    private var headphoneMix: Float = 0.5
    private var mainDevice: OutputDevice?
    private var mainVolume: Float = 1
    private let isOffline: Bool

    /// Chosen devices by id. Nil main follows the system default; nil headphones is off.
    public private(set) var mainChoice: String?
    public private(set) var headphoneChoice: String?

    public struct OutputStatus: Sendable, Equatable {
        public var devices: [OutputDevice] = []
        /// The devices in use right now.
        public var main: String?
        public var headphones: String?
        public var error: String?

        public init(devices: [OutputDevice] = []) { self.devices = devices }
    }

    /// Called when devices come and go, or output fails or recovers.
    public var onOutputChange: ((OutputStatus) -> Void)?

    /// - Parameter offline: render on demand with `renderOffline` instead of to a device.
    public init(offline: Bool = false) throws {
        isOffline = offline
        headphones = HeadphoneOutput(bridge: bridge)
        if offline {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        }

        let master = AVAudioMixerNode()
        let limiter = Self.makeLimiter()
        let headphoneBus = AVAudioMixerNode()
        let bridgeNode = KernelUnit.makeNode(bridge)
        let recordingNode = KernelUnit.makeNode(recorder)
        [mainSend, headphoneBus, bridgeNode, recordingNode].forEach(engine.attach)
        engine.attach(master)
        engine.attach(limiter)
        for deck in DeckID.allCases {
            let renderer = DeckRenderer(outputRate: Self.sampleRate)
            let filter = FilterKernel(sampleRate: Self.sampleRate)
            let source = Self.makeSource(renderer, filter: filter, format: format)
            let eq = Self.makeEQ()
            let fader = AVAudioMixerNode()
            let effects = EffectsKernel(sampleRate: Self.sampleRate)
            let effectsNode = KernelUnit.makeNode(effects)
            let cueSend = AVAudioMixerNode()
            let reverbSend = AVAudioMixerNode()
            let reverb = AVAudioUnitReverb()
            reverb.loadFactoryPreset(.largeHall)
            reverb.wetDryMix = 100
            [source, eq, fader, effectsNode, reverbSend, reverb, cueSend].forEach(engine.attach)
            engine.connect(source, to: eq, format: format)
            engine.connect(eq, to: [
                AVAudioConnectionPoint(node: fader, bus: 0), AVAudioConnectionPoint(node: cueSend, bus: 0),
            ], fromBus: 0, format: format)
            engine.connect(cueSend, to: headphoneBus, fromBus: 0, toBus: headphoneBus.nextAvailableInputBus, format: format)
            engine.connect(fader, to: effectsNode, format: format)
            engine.connect(effectsNode, to: [
                AVAudioConnectionPoint(node: master, bus: master.nextAvailableInputBus),
                AVAudioConnectionPoint(node: reverbSend, bus: 0),
            ], fromBus: 0, format: format)
            engine.connect(reverbSend, to: reverb, format: format)
            engine.connect(reverb, to: master, fromBus: 0, toBus: master.nextAvailableInputBus, format: format)
            // Mixer volumes set before connecting are lost.
            reverbSend.outputVolume = 0
            channels[deck] = Channel(
                renderer: renderer, eq: eq, fader: fader, filter: filter, effects: effects,
                reverbSend: reverbSend, cueSend: cueSend)
        }
        engine.connect(master, to: limiter, format: format)
        engine.connect(limiter, to: recordingNode, format: format)
        engine.connect(recordingNode, to: [
            AVAudioConnectionPoint(node: engine.mainMixerNode, bus: 0), AVAudioConnectionPoint(node: mainSend, bus: 0),
        ], fromBus: 0, format: format)
        engine.connect(mainSend, to: headphoneBus, fromBus: 0, toBus: headphoneBus.nextAvailableInputBus, format: format)
        engine.connect(headphoneBus, to: bridgeNode, format: format)
        // Silent, but it must reach the output or the engine would not run it.
        engine.connect(bridgeNode, to: engine.mainMixerNode, fromBus: 0, toBus: 1, format: format)
        applyGains()
        applyHeadphoneGains()

        // The engine stops itself when the output device changes.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateOutputs() }
        }
    }

    isolated deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine.stop()
        try? recorder.stop()
    }

    public var isRecording: Bool { recorder.isCapturing }
    public var recordedSeconds: Int { recorder.seconds }
    public func startRecording(to url: URL) throws { try recorder.start(url: url) }
    public func stopRecording() throws { try recorder.stop() }

    /// Starts output and keeps it running as devices come and go.
    public func start() {
        if devices == nil { devices = OutputDevices { [weak self] in self?.updateOutputs() } }
        updateOutputs()
    }

    // MARK: Outputs

    public func chooseOutputs(main: String?, headphones: String?) {
        mainChoice = main
        headphoneChoice = headphones == main ? nil : headphones
        if devices != nil { updateOutputs() }
    }

    private func updateOutputs() {
        var status = OutputStatus(devices: OutputDevices.all())
        let headphone = status.devices.first { $0.id == headphoneChoice }
        // macOS often makes headphones the default when they are plugged in. Keep the main mix off them.
        let others = status.devices.filter { $0 != headphone }
        let systemDefault = OutputDevices.systemDefault()
        let main = others.first { $0.id == mainChoice }
            ?? others.first { $0.deviceID == systemDefault } ?? others.first

        do {
            guard let main else { throw OutputError.noDevice }
            try startMain(on: main)
            status.main = main.id
        } catch {
            status.error = "Audio output failed: \(error.localizedDescription)"
        }
        if let headphone {
            do {
                try headphones.start(on: headphone)
                status.headphones = headphone.id
            } catch {
                status.error = status.error ?? "Headphones failed: \(error.localizedDescription)"
            }
        } else {
            headphones.stop()
        }
        onOutputChange?(status)
    }

    private enum OutputError: LocalizedError {
        case noDevice
        var errorDescription: String? { "no output device found." }
    }

    private func startMain(on device: OutputDevice) throws {
        if engine.isRunning, mainDevice == device { return }
        engine.stop()
        try engine.outputNode.auAudioUnit.use(device)
        // The new device may run at another sample rate.
        let hardware = engine.outputNode.outputFormat(forBus: 0)
        engine.disconnectNodeOutput(engine.mainMixerNode)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: AVAudioFormat(
            standardFormatWithSampleRate: hardware.sampleRate > 0 ? hardware.sampleRate : Self.sampleRate, channels: 2))
        engine.mainMixerNode.outputVolume = mainVolume
        try engine.start()
        mainDevice = device
    }

    /// Volume of the main output only. The headphones have their own.
    /// - Parameter value: 0...1
    public func setMainVolume(_ value: Float) {
        mainVolume = value * value
        engine.mainMixerNode.outputVolume = mainVolume
    }

    /// Lets the headphones hear a deck regardless of its volume and the crossfader.
    public func setHeadphoneCue(_ on: Bool, on deck: DeckID) {
        if on { cuedDecks.insert(deck) } else { cuedDecks.remove(deck) }
        applyHeadphoneGains()
    }

    /// - Parameter value: 0 (only cued decks) ... 0.5 (both) ... 1 (only the main mix)
    public func setHeadphoneMix(_ value: Float) {
        headphoneMix = value
        applyHeadphoneGains()
    }

    /// - Parameter value: 0...1
    public func setHeadphoneVolume(_ value: Float) { headphones.volume = value * value }

    private func applyHeadphoneGains() {
        for (deck, channel) in channels {
            channel.cueSend.outputVolume = cuedDecks.contains(deck) ? min(2 - 2 * headphoneMix, 1) : 0
        }
        mainSend.outputVolume = min(2 * headphoneMix, 1)
    }

    /// Reads the headphone mix without a device, for tests.
    func readHeadphonesOffline(frames: Int) -> [Float] {
        let left = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer {
            left.deallocate()
            right.deallocate()
        }
        bridge.read(left, right, count: frames, ratio: 1)
        return Array(UnsafeBufferPointer(start: left, count: frames))
    }

    var headphoneDropouts: Int { bridge.dropouts.load(ordering: .relaxed) }

    // MARK: Decks

    public func source(on deck: DeckID) -> LoadedTrack? { channels[deck]!.renderer.source }
    public func releaseStems(on deck: DeckID) { channels[deck]!.renderer.releaseStems() }

    public func installStems(_ track: LoadedTrack, on deck: DeckID) -> Bool {
        channels[deck]!.renderer.installStems(track)
    }

    public func setStem(_ stem: Stem, gain: Float, on deck: DeckID) {
        channels[deck]!.renderer.setStem(stem, gain: gain)
    }

    public func setTrack(_ track: LoadedTrack, on deck: DeckID) {
        channels[deck]!.renderer.setTrack(track)
    }

    public func setPlaying(_ playing: Bool, on deck: DeckID) {
        channels[deck]!.renderer.isPlaying = playing
    }

    public func isPlaying(_ deck: DeckID) -> Bool { channels[deck]!.renderer.isPlaying }
    public func isReversing(_ deck: DeckID) -> Bool { channels[deck]!.renderer.isReversing }
    public func setReverse(_ on: Bool, on deck: DeckID) { channels[deck]!.renderer.setReverse(on) }
    public func setSlipPad(_ deck: DeckID, start: Double, duration: Double, gated: Bool) {
        channels[deck]!.renderer.setSlipPad(start: start, duration: duration, gated: gated)
    }
    public func slipReverse(_ deck: DeckID, seconds: Double) { channels[deck]!.renderer.slipReverse(seconds: seconds) }

    public func position(_ deck: DeckID) -> Double { channels[deck]!.renderer.position }

    /// Position estimated for this instant. Use for drawing.
    public func displayPosition(_ deck: DeckID) -> Double { channels[deck]!.renderer.displayPosition }

    /// Both positions at one instant, to compare the decks.
    public func positionsTogether() -> [DeckID: Double] {
        let now = mach_absolute_time()
        // Offline, nothing renders in between and the clock says nothing about the music.
        return channels.mapValues { isOffline ? $0.renderer.position : $0.renderer.position(at: now) }
    }

    public func setScratching(_ on: Bool, on deck: DeckID) { channels[deck]!.renderer.isScratching = on }

    public func scratch(_ deck: DeckID, by seconds: Double) { channels[deck]!.renderer.scratch(by: seconds) }

    public func nudge(_ deck: DeckID, by seconds: Double) { channels[deck]!.renderer.nudge(by: seconds) }

    /// Skips by some seconds, keeping time with the other deck.
    public func jump(_ deck: DeckID, by seconds: Double) { channels[deck]!.renderer.jump(by: seconds) }

    public func seek(_ deck: DeckID, to seconds: Double) { channels[deck]!.renderer.seek(to: seconds) }

    /// 1 is original speed.
    public func setRate(_ rate: Double, on deck: DeckID) { channels[deck]!.renderer.rate = rate }

    /// Keeps the original pitch at any speed.
    public func setKeyLock(_ on: Bool, on deck: DeckID) { channels[deck]!.renderer.isKeyLocked = on }

    /// Repeats a range, in seconds. Nil plays on.
    public func setLoop(_ range: ClosedRange<Double>?, on deck: DeckID) { channels[deck]!.renderer.setLoop(range) }

    /// Frees replaced tracks. Call regularly.
    public func collectGarbage() {
        channels.values.forEach { $0.renderer.collectRetired() }
    }

    // MARK: Mixer

    /// - Parameter value: -1 (cut) ... 0 (flat) ... 1 (boost)
    public func setEQ(_ band: EQBand, _ value: Float, on deck: DeckID) {
        channels[deck]!.eq.bands[band.rawValue].gain = value < 0 ? value * 40 : value * 6
    }

    /// - Parameter value: 0...1
    public func setVolume(_ value: Float, on deck: DeckID) {
        channels[deck]!.volume = value
        applyGains()
    }

    /// - Parameter value: -1 (deck A only) ... 1 (deck B only)
    public func setCrossfader(_ value: Float) {
        crossfader = value
        applyGains()
    }

    /// - Parameter value: -1 (only bass) ... 0 (off) ... 1 (only treble)
    public func setFilter(_ value: Float, on deck: DeckID) { channels[deck]!.filter.amount.value = value }

    /// - Parameter amount: 0 (off) ... 1
    public func setEffect(_ effect: Effect, amount: Float, on deck: DeckID) {
        let channel = channels[deck]!
        switch effect {
        case .echo: channel.effects.echo.value = amount
        case .flanger: channel.effects.flanger.value = amount
        case .reverb: channel.reverbSend.outputVolume = amount
        case .phaser: channel.effects.phaser.value = amount
        case .pingPong: channel.effects.pingPong.value = amount
        }
    }

    public func brakeEcho(_ deck: DeckID) {
        channels[deck]!.effects.triggerBrake.store(true, ordering: .releasing)
    }

    public func isBraking(_ deck: DeckID) -> Bool {
        channels[deck]!.effects.braking.load(ordering: .acquiring)
    }

    /// Seconds per beat as heard.
    public func setBeatLength(_ seconds: Double, on deck: DeckID) {
        channels[deck]!.effects.beat.value = Float(seconds)
    }

    private func applyGains() {
        // Equal power: constant loudness across the fade.
        let angle = (crossfader + 1) * .pi / 4
        for (deck, channel) in channels {
            let side = max(deck == .a ? cos(angle) : sin(angle), 0)
            channel.fader.outputVolume = channel.volume * channel.volume * side
        }
    }

    // MARK: Offline rendering

    /// Renders the next `frames` frames and returns the left channel.
    public func renderOffline(frames: Int) throws -> [Float] {
        precondition(isOffline)
        if !engine.isRunning { try engine.start() }
        let buffer = AVAudioPCMBuffer(
            pcmFormat: engine.manualRenderingFormat, frameCapacity: engine.manualRenderingMaximumFrameCount)!
        var output: [Float] = []
        while output.count < frames {
            let count = min(frames - output.count, Int(buffer.frameCapacity))
            guard try engine.renderOffline(AVAudioFrameCount(count), to: buffer) == .success else { break }
            output.append(contentsOf: UnsafeBufferPointer(
                start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        }
        return output
    }

    // MARK: Nodes

    /// Nonisolated so the render block is not tied to the main actor.
    private nonisolated static func makeSource(
        _ renderer: DeckRenderer, filter: FilterKernel, format: AVAudioFormat
    ) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { _, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count == 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else { return kAudioUnitErr_FormatNotSupported }
            renderer.render(frameCount: Int(frameCount), left: left, right: right)
            filter.process(left, right, count: Int(frameCount))
            return noErr
        }
    }

    static func makeLimiter() -> AVAudioUnitEffect {
        AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    }

    private static func makeEQ() -> AVAudioUnitEQ {
        let eq = AVAudioUnitEQ(numberOfBands: 3)
        let setup: [(AVAudioUnitEQFilterType, Float)] = [(.lowShelf, 220), (.parametric, 1000), (.highShelf, 4000)]
        for (band, (type, frequency)) in zip(eq.bands, setup) {
            band.filterType = type
            band.frequency = frequency
            band.bandwidth = 2
            band.gain = 0
            band.bypass = false
        }
        return eq
    }
}
