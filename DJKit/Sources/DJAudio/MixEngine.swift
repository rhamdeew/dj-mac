import AVFoundation

public enum DeckID: String, CaseIterable, Codable, Sendable {
    case a, b

    public var other: DeckID { self == .a ? .b : .a }
}

public enum EQBand: Int, CaseIterable, Codable, Sendable {
    case low, mid, high
}

public enum Effect: String, CaseIterable, Codable, Sendable {
    case echo, reverb, flanger
}

/// Deck and filter -> EQ -> channel fader -> echo and flanger -> master -> limiter -> output.
/// Reverb runs beside the last step. Effects come after the fader so they ring out when a deck is faded away.
@MainActor
public final class MixEngine {
    private struct Channel {
        let renderer: DeckRenderer
        let eq: AVAudioUnitEQ
        let fader: AVAudioMixerNode
        let filter: FilterKernel
        let effects: EffectsKernel
        let reverbSend: AVAudioMixerNode
        var volume: Float = 1
    }

    public nonisolated static let sampleRate = 44_100.0

    private let engine = AVAudioEngine()
    private let format = AVAudioFormat(standardFormatWithSampleRate: MixEngine.sampleRate, channels: 2)!
    private var channels: [DeckID: Channel] = [:]
    private var crossfader: Float = 0
    private var configObserver: (any NSObjectProtocol)?
    private let isOffline: Bool

    /// Called when audio output fails to (re)start, with nil once it works again.
    public var onOutputError: ((String?) -> Void)?

    /// - Parameter offline: render on demand with `renderOffline` instead of to a device.
    public init(offline: Bool = false) throws {
        isOffline = offline
        if offline {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        }

        let master = AVAudioMixerNode()
        let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0))
        engine.attach(master)
        engine.attach(limiter)
        for deck in DeckID.allCases {
            let renderer = DeckRenderer(outputRate: Self.sampleRate)
            let filter = FilterKernel(sampleRate: Self.sampleRate)
            let source = Self.makeSource(renderer, filter: filter, format: format)
            let eq = Self.makeEQ()
            let fader = AVAudioMixerNode()
            let (effectsNode, effects) = EffectsUnit.makeNode()
            let reverbSend = AVAudioMixerNode()
            let reverb = AVAudioUnitReverb()
            reverb.loadFactoryPreset(.largeHall)
            reverb.wetDryMix = 100
            [source, eq, fader, effectsNode, reverbSend, reverb].forEach(engine.attach)
            engine.connect(source, to: eq, format: format)
            engine.connect(eq, to: fader, format: format)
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
                renderer: renderer, eq: eq, fader: fader, filter: filter, effects: effects, reverbSend: reverbSend)
        }
        engine.connect(master, to: limiter, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, format: format)
        applyGains()

        // The engine stops itself when the output device changes.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.start() }
        }
    }

    isolated deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine.stop()
    }

    public func start() {
        do {
            if !engine.isRunning { try engine.start() }
            onOutputError?(nil)
        } catch {
            onOutputError?("Audio output failed: \(error.localizedDescription)")
        }
    }

    // MARK: Decks

    public func setTrack(_ track: LoadedTrack, on deck: DeckID) {
        channels[deck]!.renderer.setTrack(track)
    }

    public func setPlaying(_ playing: Bool, on deck: DeckID) {
        channels[deck]!.renderer.isPlaying = playing
    }

    public func isPlaying(_ deck: DeckID) -> Bool { channels[deck]!.renderer.isPlaying }

    public func position(_ deck: DeckID) -> Double { channels[deck]!.renderer.position }

    /// Position estimated for this instant. Use for drawing.
    public func displayPosition(_ deck: DeckID) -> Double { channels[deck]!.renderer.displayPosition }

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
        }
    }

    /// Seconds per beat as heard. Times the echo and flanger.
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
