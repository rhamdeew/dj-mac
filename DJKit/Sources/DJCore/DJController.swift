import DJAudio
import DJLibrary
import Foundation
import Observation

public struct DeckState: Sendable, Equatable {
    public var url: URL?
    public var title: String?
    public var artist: String?
    public var duration = 0.0
    public var overview: [Float] = []
    public var waveform = WaveformDetail()
    public var isLoading = false
    public var isPlaying = false
    public var isReversing = false
    public var isBraking = false
    public var slipPad: SlipPad?
    public var isSeparating = false
    public var stemGains: [Stem: Double] = [:]
    public var separationError: String?
    public var tempo = 0.0
    /// Reach of the tempo fader in each direction. Sync widens it when it needs to.
    public var tempoRange = DJController.tempoRanges[0]
    public var isKeyLocked = true
    /// Seconds. Where the Cue button returns to.
    public var cuePoint = 0.0
    public var loopBeats = 4.0
    /// The running loop, in seconds.
    public var loop: ClosedRange<Double>?
    public var volume = 1.0
    public var eq: [EQBand: Double] = [.low: 0, .mid: 0, .high: 0]
    public var filter = 0.0
    public var effects: Set<Effect> = []
    public var effectAmount = 0.5
    public var isCued = false
    public var error: String?

    public var isLoaded: Bool { duration > 0 }
}

/// Owns the app state and turns commands into engine calls.
@MainActor
@Observable
public final class DJController {
    public nonisolated static let loopLengths = [0.125, 0.25, 0.5, 1, 2, 4, 8, 16, 32]
    public nonisolated static let tempoRanges = [0.08, 0.16, 0.5]

    public private(set) var decks: [DeckID: DeckState] = [.a: DeckState(), .b: DeckState()]
    public private(set) var crossfader = 0.0
    public private(set) var isFaderStartOn = false
    public private(set) var outputs = MixEngine.OutputStatus()
    public private(set) var mainOutput: String?
    public private(set) var headphoneOutput: String?
    public private(set) var mainVolume = 1.0
    public private(set) var headphoneMix = 0.5
    public private(set) var headphoneVolume = 0.7
    public private(set) var recordingURL: URL?
    public private(set) var recordedSeconds = 0
    public private(set) var stemsEnabled = false
    public var recordingError: String?

    public func startRecording(to url: URL) {
        guard recordingURL == nil else { return }
        do {
            try engine.startRecording(to: url)
            recordedSeconds = 0
            recordingURL = url
        } catch { recordingError = error.localizedDescription }
    }

    public func stopRecording() {
        guard recordingURL != nil else { return }
        do { try engine.stopRecording() } catch { recordingError = error.localizedDescription }
        recordingURL = nil
    }

    private struct SyncState: Equatable {
        var leader: DeckID
        /// Lowest share of the mix the other deck has had: where the transition started.
        var baseline: Double
        /// 0: both play at the leader's tempo. 1: both play at the other track's own tempo.
        var progress = 0.0
    }

    private static let tick = 0.05
    /// Shortest time for a full tempo change, in seconds.
    private static let fastestBlend = 2.0

    private var sync: SyncState?
    /// The tempo each deck returns to when it leads. 0 is the track's original speed.
    @ObservationIgnored private var homeTempo: [DeckID: Double] = [:]

    public let library: Library

    @ObservationIgnored private let engine: MixEngine
    /// Sync corrections pause until then, while an earlier move settles.
    @ObservationIgnored private var syncResumes = ContinuousClock.now
    /// How far deck B runs ahead of the beat by the user's choice, in seconds.
    @ObservationIgnored private var syncOffset = 0.0
    @ObservationIgnored private var adoptsOffset = false
    /// Crossfader position each deck's next start is measured from.
    @ObservationIgnored private var faderAnchors: [DeckID: Double] = [.a: 0, .b: 0]
    /// Decks playing only while the Cue button is held.
    @ObservationIgnored private var previewing: Set<DeckID> = []
    @ObservationIgnored private var scratching: Set<DeckID> = []
    @ObservationIgnored private var taps: [DeckID: [ContinuousClock.Instant]] = [:]
    @ObservationIgnored private var loads: [DeckID: Task<Void, Never>] = [:]
    @ObservationIgnored private(set) var vocals: [DeckID: VocalActivity] = [:]
    @ObservationIgnored private var checkedStemCache: Set<DeckID> = []
    public private(set) var defaultPlaySeconds = AutoMixer.usualPlayTime
    public private(set) var autoEffects = true
    public private(set) var accentStrength = 1.0
    /// Keeps the display on and the Mac awake while a deck plays.
    public private(set) var keepsScreenAwake = true
    @ObservationIgnored private var wakeActivity: (any NSObjectProtocol)?
    var isHoldingScreenAwake: Bool { wakeActivity != nil }
    public private(set) var stemCache: StemCache
    public private(set) var batchDone = 0
    public private(set) var batchTotal = 0
    public private(set) var batchFailures: [String] = []
    public private(set) var batchTrack: String?
    private var batchID: UUID?
    @ObservationIgnored private var separations: [DeckID: UUID] = [:]
    // Keep cancelled jobs until their subprocess exits and their scratch files are gone.
    private var stemJobs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var ticker: Task<Void, Never>?

    /// Tracks the audience has heard since the app was opened, oldest first.
    public private(set) var playedTracks: [Track.ID] = []
    /// How much of the track on each deck the audience has heard, in seconds.
    @ObservationIgnored private var heard: [DeckID: (url: URL?, position: Double, seconds: Double)] = [:]
    /// Shorter plays are checks or mistakes.
    private static let countsAsPlayed = 10.0

    /// Selected rows of the library list.
    public var librarySelection: Set<Track.ID> = []
    /// The library list as shown, so that `browse` follows its search and order.
    @ObservationIgnored public var visibleTracks: [Track.ID] = [] {
        didSet {
            if !librarySelection.isEmpty { librarySelection.formIntersection(visibleTracks) }
        }
    }
    @ObservationIgnored private var loopStarts: [DeckID: Double] = [:]
    @ObservationIgnored private let settings: UserDefaults?
    /// Performs mixes planned by an agent.
    @ObservationIgnored public private(set) lazy var autoMixer = AutoMixer(dj: self)

    /// - Parameter settings: where output choices are remembered, if anywhere.
    public init(engine: MixEngine, library: Library, settings: UserDefaults? = nil, stemCache: StemCache = .standard) {
        let limit = settings?.integer(forKey: "stemCacheGiB") ?? 0
        self.stemCache = [1, 2, 4, 8, 16].contains(limit) ? stemCache.limited(to: limit << 30) : stemCache
        self.settings = settings
        self.engine = engine
        if let value = settings?.double(forKey: "defaultPlaySeconds"), (15...3600).contains(value) {
            defaultPlaySeconds = value
        }
        autoEffects = settings?.object(forKey: "autoEffects") as? Bool ?? true
        keepsScreenAwake = settings?.object(forKey: "keepsScreenAwake") as? Bool ?? true
        if let value = settings?.object(forKey: "accentStrength") as? Double, (0.1...1).contains(value) {
            accentStrength = value
        }
        self.library = library
        for deck in DeckID.allCases { engine.setKeyLock(true, on: deck) }
        engine.onOutputChange = { [weak self] in self?.outputs = $0 }
        mainOutput = settings?.string(forKey: "mainOutput")
        headphoneOutput = settings?.string(forKey: "headphoneOutput")
        engine.chooseOutputs(main: mainOutput, headphones: headphoneOutput)
        send(.setMainVolume(settings?.object(forKey: "mainVolume") as? Double ?? 1))
        send(.setHeadphoneMix(settings?.object(forKey: "headphoneMix") as? Double ?? 0.5))
        send(.setHeadphoneVolume(settings?.object(forKey: "headphoneVolume") as? Double ?? 0.7))
    }

    public func setDefaultPlaySeconds(_ value: Double) {
        guard (15...3600).contains(value) else { return }
        defaultPlaySeconds = value
        settings?.set(value, forKey: "defaultPlaySeconds")
    }

    public func setAutoEffects(_ enabled: Bool) {
        autoEffects = enabled
        settings?.set(enabled, forKey: "autoEffects")
    }

    public func setAccentStrength(_ value: Double) {
        guard (0.1...1).contains(value) else { return }
        accentStrength = value
        settings?.set(value, forKey: "accentStrength")
    }

    public func setKeepsScreenAwake(_ enabled: Bool) {
        keepsScreenAwake = enabled
        settings?.set(enabled, forKey: "keepsScreenAwake")
        updateWakeActivity()
    }

    private func updateWakeActivity() {
        let needed = keepsScreenAwake && DeckID.allCases.contains { engine.isPlaying($0) }
        if needed, wakeActivity == nil {
            wakeActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled], reason: "Playing music")
        } else if !needed, let activity = wakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            wakeActivity = nil
        }
    }

    public func setStemCacheLimit(_ gib: Int) {
        guard [1, 2, 4, 8, 16].contains(gib), !hasPendingStemJobs else { return }
        stemCache = stemCache.limited(to: gib << 30)
        settings?.set(gib, forKey: "stemCacheGiB")
    }

    /// Starts audio output and state polling.
    public func start() {
        guard ticker == nil else { return }
        engine.start()
        library.analyzeMissing()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(Self.tick))
            }
        }
    }

    public func deck(_ id: DeckID) -> DeckState { decks[id]! }

    /// BPM of the loaded track at original speed.
    public func trackBPM(_ id: DeckID) -> Double? { deck(id).url.flatMap(library.track(at:))?.bpm }

    /// BPM as heard, including the tempo fader.
    public func currentBPM(_ id: DeckID) -> Double? { trackBPM(id).map { $0 * (1 + deck(id).tempo) } }

    /// Best deck for a new track without interrupting playback: empty first, then stopped.
    public var freeDeck: DeckID? {
        let idle = DeckID.allCases.filter { !deck($0).isPlaying && !deck($0).isLoading }
        return idle.first { !deck($0).isLoaded } ?? idle.first
    }

    /// The library entry of the loaded track.
    public func track(on id: DeckID) -> Track? { deck(id).url.flatMap(library.track(at:)) }

    public func beatGrid(_ id: DeckID) -> BeatGrid? { track(on: id)?.beatGrid }

    /// Position in seconds, as of the last audio buffer. Not observable.
    public func position(_ id: DeckID) -> Double { engine.position(id) }

    /// Position estimated for this instant. Read it once per display frame.
    public func displayPosition(_ id: DeckID) -> Double {
        min(engine.displayPosition(id), deck(id).duration)
    }

    /// Does what the user asked for. If an agent is mixing, touching the mix takes it over.
    public func send(_ command: DJCommand) {
        if command.touchesTheMix { autoMixer.takeOver() }
        if case .setStemGain(let deck, .vocals, _) = command { autoMixer.forgetVocalMove(on: deck) }
        perform(command)
    }

    func perform(_ command: DJCommand) {
        switch command {
        case let .load(deck, url):
            load(url, on: deck)
        case let .play(deck):
            setPlaying(true, deck)
        case let .slipReverse(deck, beats):
            engine.slipReverse(deck, seconds: beats * 60 / (currentBPM(deck) ?? 120))
        case let .setReverse(deck, on):
            if on { setSlipPad(nil, on: deck) }
            engine.setReverse(on, on: deck)
            decks[deck]!.isReversing = on && engine.isPlaying(deck)
        case let .brakeEcho(deck):
            if engine.isPlaying(deck) { engine.brakeEcho(deck) }
        case let .setSlipPad(deck, pad):
            setSlipPad(pad, on: deck)
        case let .setStemGain(deck, stem, value):
            guard value.isFinite, decks[deck]!.stemGains[stem] != nil else { return }
            let gain = value.clamped(to: 0...1)
            decks[deck]!.stemGains[stem] = gain
            engine.setStem(stem, gain: Float(gain), on: deck)
        case let .pause(deck):
            setPlaying(false, deck)
        case let .togglePlay(deck):
            // Play during a cue preview keeps the track running.
            setPlaying(!engine.isPlaying(deck) || previewing.contains(deck), deck)
        case let .seek(deck, seconds):
            guard decks[deck]!.isLoaded, seconds.isFinite else { return }
            jump(deck, to: seconds)
        case let .cueDown(deck):
            cueDown(deck)
        case let .cueUp(deck):
            cueUp(deck)
        case let .hotCue(deck, slot):
            hotCue(slot, on: deck)
        case let .clearHotCue(deck, slot):
            if let track = track(on: deck) { library.setHotCue(slot, nil, for: track.id) }
        case let .toggleLoop(deck):
            toggleLoop(deck)
        case let .loopIn(deck):
            loopStarts[deck] = nearestBeat(deck, to: engine.position(deck))
        case let .loopOut(deck):
            guard let start = loopStarts[deck], let end = nearestBeat(deck, to: engine.position(deck)),
                  end > start, end < decks[deck]!.duration else { return }
            setLoop(start...end, on: deck)
        case let .browse(rows):
            browse(rows)
        case let .loadSelected(deck):
            guard !engine.isPlaying(deck),
                  let track = visibleTracks.first(where: librarySelection.contains).flatMap(library.track) else { return }
            load(track.url, on: deck)
        case let .setLoopBeats(deck, beats):
            setLoopBeats(beats, on: deck)
        case let .nudge(deck, seconds):
            guard decks[deck]!.isLoaded, seconds.isFinite else { return }
            engine.nudge(deck, by: seconds)
            // Keep what the user dialled in by ear instead of correcting it away.
            adoptsOffset = true
            syncResumes = .now + .milliseconds(500)
        case let .scratchBegin(deck):
            guard decks[deck]!.isLoaded else { return }
            setSlipPad(nil, on: deck)
            scratching.insert(deck)
            engine.setScratching(true, on: deck)
        case let .scratchMove(deck, seconds):
            guard seconds.isFinite else { return }
            engine.scratch(deck, by: seconds)
        case let .scratchEnd(deck):
            scratching.remove(deck)
            engine.setScratching(false, on: deck)
            syncResumes = .now + .milliseconds(200)
        case let .setTempo(deck, value):
            guard value.isFinite else { return }
            let range = decks[deck]!.tempoRange
            setSharedTempo(value.clamped(to: -range...range), from: deck)
        case let .setSync(deck, on):
            setSync(on, deck)
        case let .setKeyLock(deck, on):
            decks[deck]!.isKeyLocked = on
            engine.setKeyLock(on, on: deck)
        case let .setVolume(deck, value):
            guard value.isFinite else { return }
            let volume = value.clamped(to: 0...1)
            decks[deck]!.volume = volume
            engine.setVolume(Float(volume), on: deck)
        case let .setEQ(deck, band, value):
            guard value.isFinite else { return }
            let gain = value.clamped(to: -1...1)
            decks[deck]!.eq[band] = gain
            engine.setEQ(band, Float(gain), on: deck)
        case let .setFilter(deck, value):
            guard value.isFinite else { return }
            decks[deck]!.filter = value.clamped(to: -1...1)
            engine.setFilter(Float(decks[deck]!.filter), on: deck)
        case let .setEffect(deck, effect, on):
            if on { decks[deck]!.effects.insert(effect) } else { decks[deck]!.effects.remove(effect) }
            applyEffects(deck)
        case let .setEffectAmount(deck, value):
            guard value.isFinite else { return }
            decks[deck]!.effectAmount = value.clamped(to: 0...1)
            applyEffects(deck)
        case let .setMainVolume(value):
            guard value.isFinite else { return }
            mainVolume = value.clamped(to: 0...1)
            engine.setMainVolume(Float(mainVolume))
            settings?.set(mainVolume, forKey: "mainVolume")
        case let .setHeadphoneCue(deck, on):
            decks[deck]!.isCued = on
            engine.setHeadphoneCue(on, on: deck)
        case let .setHeadphoneMix(value):
            guard value.isFinite else { return }
            headphoneMix = value.clamped(to: 0...1)
            engine.setHeadphoneMix(Float(headphoneMix))
            settings?.set(headphoneMix, forKey: "headphoneMix")
        case let .setHeadphoneVolume(value):
            guard value.isFinite else { return }
            headphoneVolume = value.clamped(to: 0...1)
            engine.setHeadphoneVolume(Float(headphoneVolume))
            settings?.set(headphoneVolume, forKey: "headphoneVolume")
        case let .setMainOutput(id):
            chooseOutputs(main: id, headphones: headphoneOutput == id ? nil : headphoneOutput)
        case let .setHeadphoneOutput(id):
            chooseOutputs(main: id != nil && mainOutput == id ? nil : mainOutput, headphones: id)
        case let .setCrossfader(value):
            guard value.isFinite else { return }
            crossfader = value.clamped(to: -1...1)
            engine.setCrossfader(Float(crossfader))
            startByFader()
        case let .setFaderStart(on):
            isFaderStartOn = on
            faderAnchors = [.a: crossfader, .b: crossfader]
        case let .tapBPM(deck):
            tap(deck, at: .now)
        case let .setFirstBeat(deck):
            guard let track = decks[deck]!.url.flatMap(library.track(at:)) else { return }
            library.setFirstBeat(engine.position(deck), for: track.id)
        case let .importFiles(urls):
            Task { await library.importFiles(urls) }
        case let .removeTracks(ids):
            library.remove(Set(ids))
        case let .setBPM(id, bpm):
            library.setBPM(bpm, for: id)
        case let .redetectBPM(ids):
            library.redetectBPM(Set(ids))
        }
    }

    /// Waits for a load in progress, if any.
    public func waitForLoad(_ deck: DeckID) async { await loads[deck]?.value }

    func markPlayed(_ id: Track.ID) {
        if !playedTracks.contains(id) { playedTracks.append(id) }
    }

    /// Lets tracks count as new again, for the user and for agents.
    public func forgetPlayed(_ ids: Set<Track.ID>) { playedTracks.removeAll(where: ids.contains) }

    private func noticePlayedTracks() {
        for deck in DeckID.allCases {
            let url = decks[deck]!.url, now = engine.position(deck)
            guard let last = heard[deck], last.url == url else {
                heard[deck] = (url, now, 0)
                continue
            }
            // Seeks are not listening. Neither is a deck that is faded out, for example while cued in the headphones.
            let step = now - last.position
            let isHeard = decks[deck]!.isPlaying && gain(deck) > 0.1 && (0..<1).contains(step)
            let seconds = last.seconds + (isHeard ? step : 0)
            heard[deck] = (url, now, seconds)
            // Once per load, so that a mark the user removed stays away.
            if last.seconds < Self.countsAsPlayed, seconds >= Self.countsAsPlayed, let track = track(on: deck) { markPlayed(track.id) }
        }
    }

    /// Picks up changes made by the audio thread, such as reaching the end of a track.
    func refresh() {
        engine.collectGarbage()
        if recordingURL != nil {
            if recordedSeconds != engine.recordedSeconds { recordedSeconds = engine.recordedSeconds }
            if !engine.isRecording { stopRecording() }
        }
        for deck in DeckID.allCases {
            engine.setBeatLength(60 / (currentBPM(deck) ?? 120), on: deck)
            let playing = engine.isPlaying(deck)
            if !playing { setSlipPad(nil, on: deck) }
            let braking = engine.isBraking(deck)
            if decks[deck]!.isBraking != braking { decks[deck]!.isBraking = braking }
            let reversing = engine.isReversing(deck)
            if decks[deck]!.isReversing != reversing { decks[deck]!.isReversing = reversing }
            if decks[deck]!.isPlaying != playing { decks[deck]!.isPlaying = playing }
        }
        autoMixer.tick()
        noticePlayedTracks()
        advanceBlend()
        followTempo()
        keepBeatsAligned()
        updateWakeActivity()
    }

    private func chooseOutputs(main: String?, headphones: String?) {
        mainOutput = main
        headphoneOutput = headphones
        settings?.set(main, forKey: "mainOutput")
        settings?.set(headphones, forKey: "headphoneOutput")
        engine.chooseOutputs(main: main, headphones: headphones)
    }

    private func browse(_ rows: Int) {
        guard !visibleTracks.isEmpty else { return }
        let current = visibleTracks.firstIndex(where: librarySelection.contains)
        let next = current.map { $0 + rows } ?? (rows > 0 ? 0 : visibleTracks.count - 1)
        librarySelection = [visibleTracks[next.clamped(to: 0...visibleTracks.count - 1)]]
    }

    private func applyEffects(_ deck: DeckID) {
        for effect in Effect.allCases {
            let amount = decks[deck]!.effects.contains(effect) ? decks[deck]!.effectAmount : 0
            engine.setEffect(effect, amount: Float(amount), on: deck)
        }
    }

    private func startByFader() {
        for deck in DeckID.allCases {
            let direction = deck == .a ? -1.0 : 1.0
            let moved = (crossfader - faderAnchors[deck]!) * direction
            // Ignore tiny movements, which hardware faders send on their own.
            if moved < 0 || moved > 0.04 { faderAnchors[deck] = crossfader }
            guard moved > 0.04, isFaderStartOn, !scratching.contains(deck),
                  !engine.isPlaying(deck), engine.isPlaying(deck.other),
                  // A track that has ended should not start over.
                  engine.position(deck) < decks[deck]!.duration - 0.05 else { continue }
            setPlaying(true, deck)
        }
    }

    // MARK: Cues and loops

    private func setSlipPad(_ pad: SlipPad?, on deck: DeckID) {
        guard let pad else {
            guard decks[deck]!.slipPad != nil else { return }
            decks[deck]!.slipPad = nil
            engine.setSlipPad(deck, start: 0, duration: 0, gated: false)
            return
        }
        guard engine.isPlaying(deck), !scratching.contains(deck) else { return }
        let period = 60 / (trackBPM(deck) ?? 120)
        let now = position(deck)
        let start: Double, length: Double
        switch pad {
        case let .roll(beats):
            guard [0.125, 0.25, 0.5, 1].contains(beats) else { return }
            start = now
            length = beats * period
        case .stutter:
            start = now
            length = period / 8
        case let .slice(index):
            guard (0..<8).contains(index), let grid = beatGrid(deck) else { return }
            let group = floor((now - grid.firstBeat) / (8 * period))
            start = grid.firstBeat + (group * 8 + Double(index)) * period
            length = period
        }
        guard start >= 0, start + length <= decks[deck]!.duration else { return }
        engine.setReverse(false, on: deck)
        engine.setSlipPad(deck, start: start, duration: length, gated: pad == .stutter)
        decks[deck]!.slipPad = pad
    }

    private func jump(_ deck: DeckID, to seconds: Double) {
        setSlipPad(nil, on: deck)
        let target = seconds.clamped(to: 0...decks[deck]!.duration)
        if let loop = decks[deck]!.loop, !loop.contains(target) { setLoop(nil, on: deck) }
        engine.seek(deck, to: target)
    }

    private func nearestBeat(_ deck: DeckID, to seconds: Double, spacing: Double = 1) -> Double? {
        guard let grid = beatGrid(deck) else { return nil }
        let period = spacing * 60 / grid.bpm
        let beat = grid.firstBeat + ((seconds - grid.firstBeat) / period).rounded() * period
        return beat < 0 ? beat + period : beat
    }

    private func cueDown(_ deck: DeckID) {
        guard decks[deck]!.isLoaded else { return }
        let cue = decks[deck]!.cuePoint
        if engine.isPlaying(deck) {
            setPlaying(false, deck)
            jump(deck, to: cue)
        } else if abs(engine.position(deck) - cue) < 0.005 {
            setPlaying(true, deck)
            previewing.insert(deck)
        } else {
            decks[deck]!.cuePoint = engine.position(deck)
        }
    }

    private func cueUp(_ deck: DeckID) {
        guard previewing.contains(deck) else { return }
        setPlaying(false, deck)
        jump(deck, to: decks[deck]!.cuePoint)
    }

    private func hotCue(_ slot: Int, on deck: DeckID) {
        guard let track = track(on: deck) else { return }
        setSlipPad(nil, on: deck)
        let position = engine.position(deck)
        guard let cue = track.hotCues[slot] else {
            // Nobody hits the beat exactly while the track runs, so snap to it.
            let point = engine.isPlaying(deck) ? nearestBeat(deck, to: position) ?? position : position
            return library.setHotCue(slot, point, for: track.id)
        }
        if let loop = decks[deck]!.loop, !loop.contains(cue) { setLoop(nil, on: deck) }
        if sync != nil, engine.isPlaying(deck), engine.isPlaying(deck.other),
           let error = beatError(deck, position: cue, otherPosition: engine.position(deck.other)) {
            // Land beside the cue by less than half a beat, so the decks stay in time.
            engine.jump(deck, by: cue + error + (deck == .b ? syncOffset : -syncOffset) - position)
            syncResumes = .now + .milliseconds(150)
        } else {
            engine.seek(deck, to: cue)
        }
    }

    private func setLoop(_ range: ClosedRange<Double>?, on deck: DeckID) {
        decks[deck]!.loop = range
        engine.setLoop(range, on: deck)
    }

    private func toggleLoop(_ deck: DeckID) {
        guard decks[deck]!.loop == nil else { return setLoop(nil, on: deck) }
        // A short loop snapped to a whole beat can already be over when enabled.
        let spacing = min(1, 2 * decks[deck]!.loopBeats)
        guard let start = nearestBeat(deck, to: engine.position(deck), spacing: spacing) else { return }
        startLoop(at: start, on: deck)
    }

    private func setLoopBeats(_ beats: Double, on deck: DeckID) {
        guard Self.loopLengths.contains(beats) else { return }
        decks[deck]!.loopBeats = beats
        if let loop = decks[deck]!.loop { startLoop(at: loop.lowerBound, on: deck) }
    }

    private func startLoop(at start: Double, on deck: DeckID) {
        guard let grid = beatGrid(deck) else { return }
        let end = start + decks[deck]!.loopBeats * 60 / grid.bpm
        // A loop reaching past the end of the track would stop instead of repeating.
        guard end < decks[deck]!.duration else { return setLoop(nil, on: deck) }
        setLoop(start...end, on: deck)
    }

    // MARK: Sync

    /// Sync needs the beats of both tracks.
    public func canSync(_ deck: DeckID) -> Bool { beatGrid(deck) != nil && beatGrid(deck.other) != nil }

    /// The deck setting the tempo, while sync is on.
    public var syncLeader: DeckID? { sync?.leader }

    /// The deck the audience hears leads, whichever Sync button was pressed.
    private func setSync(_ on: Bool, _ deck: DeckID) {
        guard on else { return sync = nil }
        guard sync == nil, canSync(deck) else { return }
        func level(_ id: DeckID) -> Double { engine.isPlaying(id) ? gain(id) : gain(id) * 0.001 }
        let own = level(deck), other = level(deck.other)
        let leader = own > other * 1.2 ? deck : deck.other
        sync = SyncState(leader: leader, baseline: share(of: leader.other))
        homeTempo = [leader: decks[leader]!.tempo, leader.other: 0]
        syncOffset = 0
        adoptsOffset = false
        followTempo()
        if engine.isPlaying(leader), engine.isPlaying(leader.other) { align(leader.other) }
    }

    /// Loudness of a deck in the mix from its volume and the crossfader, as in `MixEngine`.
    func gain(_ deck: DeckID) -> Double {
        let angle = (crossfader + 1) * .pi / 4
        let volume = decks[deck]!.volume
        return volume * volume * max(deck == .a ? cos(angle) : sin(angle), 0)
    }

    /// 0 when only the other deck is heard, 1 when only this one is.
    private func share(of deck: DeckID) -> Double {
        let own = gain(deck), total = own + gain(deck.other)
        return total > 0.0001 ? own / total : 0
    }

    /// Moves the shared tempo from the leader's to the other track's own tempo as the mix moves over.
    /// Once the transition is complete the other deck leads.
    private func advanceBlend() {
        guard var state = sync else { return }
        let next = state.leader.other
        let leaderPlays = engine.isPlaying(state.leader), nextPlays = engine.isPlaying(next)
        guard leaderPlays || nextPlays else { return }

        let share = share(of: next)
        let isOver = nextPlays && (!leaderPlays || share > 0.99)
        var target = 0.0
        if isOver {
            target = 1
        } else if nextPlays {
            // Measured from where the faders stood, so nothing changes until they move.
            state.baseline = min(state.baseline, share)
            target = (share - state.baseline) / (1 - state.baseline)
        } else {
            state.baseline = share
        }
        // Limited speed: a fast cut still glides, and quick fader tricks do not wobble the tempo.
        let step = Self.tick / Self.fastestBlend
        state.progress += (target - state.progress).clamped(to: -step...step)
        if isOver, state.progress > 0.9999 {
            state = SyncState(leader: next, baseline: self.share(of: next.other))
        }
        if state != sync { sync = state }
    }

    /// Leader beats per beat of the other deck: 2 when a 140 track leads a 70 one.
    func beatRatio(_ deck: BeatGrid, _ leader: BeatGrid) -> Double {
        [0.5, 1, 2].min { abs(log2(leader.bpm / $0 / deck.bpm)) < abs(log2(leader.bpm / $1 / deck.bpm)) }!
    }

    private func applyTempo(_ tempo: Double, _ deck: DeckID) {
        if abs(tempo) > decks[deck]!.tempoRange { fitTempoRange(deck, to: tempo) }
        guard decks[deck]!.tempo != tempo else { return }
        decks[deck]!.tempo = tempo
        engine.setRate(1 + tempo, on: deck)
    }

    /// BPM scale of each deck and its own tempo, both counted in leader beats.
    private func syncTempos(_ state: SyncState) -> (leaderBPM: Double, nextBPM: Double, from: Double, to: Double)? {
        let next = state.leader.other
        guard let lead = beatGrid(state.leader), let other = beatGrid(next) else { return nil }
        let nextBPM = other.bpm * beatRatio(other, lead)
        return (lead.bpm, nextBPM, lead.bpm * (1 + homeTempo[state.leader, default: 0]),
                nextBPM * (1 + homeTempo[next, default: 0]))
    }

    /// Sets both decks to the shared tempo.
    private func followTempo() {
        guard let state = sync, let tempos = syncTempos(state) else { return }
        let shared = tempos.from + (tempos.to - tempos.from) * state.progress
        let limit = Self.tempoRanges.last!
        applyTempo((shared / tempos.leaderBPM - 1).clamped(to: -limit...limit), state.leader)
        applyTempo((shared / tempos.nextBPM - 1).clamped(to: -limit...limit), state.leader.other)
    }

    /// The user moved a tempo fader during sync: both decks take the new tempo.
    private func setSharedTempo(_ tempo: Double, from deck: DeckID) {
        guard let state = sync, let tempos = syncTempos(state) else { return applyTempo(tempo, deck) }
        let isLeader = deck == state.leader, p = state.progress
        let shared = (isLeader ? tempos.leaderBPM : tempos.nextBPM) * (1 + tempo)
        // Adjust the track that dominates the blend, so the other keeps its own tempo as the goal.
        if p < 0.5 {
            homeTempo[state.leader] = (shared - tempos.to * p) / (1 - p) / tempos.leaderBPM - 1
        } else {
            homeTempo[state.leader.other] = (shared - tempos.from * (1 - p)) / p / tempos.nextBPM - 1
        }
        followTempo()
    }

    /// Moves the leader, and with it both decks, from its tempo `start` towards the other track's own tempo.
    func rideTempo(_ leader: DeckID, from start: Double, share: Double) {
        guard let state = sync, state.leader == leader, let tempos = syncTempos(state) else { return }
        homeTempo[leader] = start + (tempos.to / tempos.leaderBPM - 1 - start) * share
        followTempo()
    }

    private func fitTempoRange(_ deck: DeckID, to tempo: Double) {
        decks[deck]!.tempoRange = Self.tempoRanges.first { abs(tempo) <= $0 } ?? Self.tempoRanges.last!
    }

    /// Called when a new track lands on `deck`.
    private func syncDidLoad(_ deck: DeckID) {
        homeTempo[deck] = 0
        // The deck that keeps playing must not follow the new track: it takes the lead at its current tempo.
        if sync?.leader == deck, engine.isPlaying(deck.other) {
            homeTempo[deck.other] = decks[deck.other]!.tempo
            sync = SyncState(leader: deck.other, baseline: share(of: deck))
        }
        followTempo()
    }

    /// How far `deck` must move, in seconds of its own track, for its beats to meet the other deck's.
    func beatError(_ deck: DeckID, position: Double, otherPosition: Double) -> Double? {
        guard let own = beatGrid(deck), let other = beatGrid(deck.other) else { return nil }
        let ownBeat = (position - own.firstBeat) * own.bpm / 60
        let otherBeat = (otherPosition - other.firstBeat) * other.bpm / 60 / beatRatio(own, other)
        let difference = otherBeat - ownBeat
        return (difference - difference.rounded()) * 60 / own.bpm
    }

    /// Moves `deck` onto the beat of the other one, keeping the user's offset.
    private func align(_ deck: DeckID) {
        let position = engine.position(deck)
        guard let grid = beatGrid(deck),
              var error = beatError(deck, position: position, otherPosition: engine.position(deck.other))
        else { return }
        error += deck == .b ? syncOffset : -syncOffset
        // At the very start there is nothing earlier to jump to: take the next beat.
        if position + error < 0 { error += 60 / grid.bpm }
        engine.jump(deck, by: error)
        syncResumes = .now + .milliseconds(150)
    }

    /// Restores beat alignment after seeks, scratches, tempo changes or beat grid edits.
    private func keepBeatsAligned() {
        guard let leader = sync?.leader, scratching.isEmpty, ContinuousClock.now >= syncResumes,
              engine.isPlaying(.a), engine.isPlaying(.b),
              // Loops shorter than a beat are off the grid on purpose.
              !decks.values.contains(where: { $0.loop != nil && $0.loopBeats < 1 }) else { return }
        // Correct the deck that is heard less.
        let deck = share(of: leader) > 0.5 - 0.01 ? leader.other : leader
        let positions = engine.positionsTogether()
        guard let error = beatError(deck, position: positions[deck]!, otherPosition: positions[deck.other]!)
        else { return }
        if adoptsOffset {
            adoptsOffset = false
            syncOffset = deck == .b ? -error : error
            return
        }
        let period = 60 / beatGrid(deck)!.bpm
        let correction = remainder(error + (deck == .b ? syncOffset : -syncOffset), period)
        if abs(correction) > 0.03 {
            engine.jump(deck, by: correction)
            syncResumes = .now + .milliseconds(150)
        } else if abs(correction) > 0.003 {
            engine.nudge(deck, by: correction)
            syncResumes = .now + .milliseconds(500)
        }
    }

    func tap(_ deck: DeckID, at time: ContinuousClock.Instant) {
        guard let track = decks[deck]!.url.flatMap(library.track(at:)) else { return }
        var times = taps[deck] ?? []
        if let last = times.last, time - last > .seconds(2) { times = [] }
        times = (times + [time]).suffix(16)
        taps[deck] = times
        guard times.count >= 4 else { return }
        let heard = 60 * Double(times.count - 1) / ((times.last! - times.first!) / .seconds(1))
        library.setBPM((heard / (1 + decks[deck]!.tempo) * 10).rounded() / 10, for: track.id)
    }

    private func setPlaying(_ playing: Bool, _ deck: DeckID) {
        if !playing { setSlipPad(nil, on: deck) }
        let state = decks[deck]!
        guard state.isLoaded else { return }
        previewing.remove(deck)
        if playing, engine.position(deck) >= state.duration - 0.001 { engine.seek(deck, to: 0) }
        // A deck joining a synced pair starts on the beat.
        if playing, !engine.isPlaying(deck), engine.isPlaying(deck.other), sync != nil { align(deck) }
        engine.setPlaying(playing, on: deck)
        decks[deck]!.isPlaying = playing
    }

    /// Session only. Enabling the controls never launches a separation job.
    public func setStemsEnabled(_ enabled: Bool) {
        guard enabled != stemsEnabled else { return }
        stemsEnabled = enabled
        guard !enabled else { return }
        cancelBatch()
        checkedStemCache.removeAll()
        vocals.removeAll()
        for deck in DeckID.allCases {
            cancelSeparation(deck)
            decks[deck]!.separationError = nil
            decks[deck]!.stemGains = [:]
            autoMixer.forgetVocalMove(on: deck)
            engine.releaseStems(on: deck)
        }
    }

    /// One background worker per batch, independent of deck loading and transport.
    public func prepareBatch(_ ids: Set<Track.ID>) {
        guard stemsEnabled, batchID == nil else { return }
        let tracks = library.tracks.filter { ids.contains($0.id) }
        guard !tracks.isEmpty else { return }
        batchDone = 0
        batchFailures = []
        batchTotal = tracks.count
        let id = UUID()
        batchID = id
        batchTrack = tracks[0].title
        stemJobs[id] = Task { [stemCache] in
            defer {
                batchTrack = nil
                batchID = nil
                stemJobs[id] = nil
            }
            for track in tracks {
                guard !Task.isCancelled else { break }
                batchTrack = track.title
                let work = Task.detached(priority: .utility) {
                    let source = try LoadedTrack(url: track.url)
                    try Task.checkCancellation()
                    _ = try await source.separatingStems(cache: stemCache, requireCache: true)
                }
                let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
                guard !Task.isCancelled else { break }
                if case .failure(let error) = result {
                    batchFailures.append("\(track.title) — \(error.localizedDescription)")
                } else {
                    for deck in DeckID.allCases where self.track(on: deck)?.id == track.id {
                        checkedStemCache.remove(deck)
                    }
                }
                batchDone += 1
            }
        }
    }

    public func cancelBatch() {
        if let batchID { stemJobs[batchID]?.cancel() }
    }

    func waitForBatch() async {
        if let batchID { await stemJobs[batchID]?.value }
    }

    /// Preparation alone does not change the sound or take over an agent mix.
    public func separateStems(_ deck: DeckID) {
        prepareStems(deck, cacheOnly: false)
    }

    func useCachedStems(_ deck: DeckID) {
        guard !checkedStemCache.contains(deck) else { return }
        prepareStems(deck, cacheOnly: true)
    }

    private func prepareStems(_ deck: DeckID, cacheOnly: Bool) {
        let state = self.deck(deck)
        guard stemsEnabled, !state.isLoading, !state.isSeparating, state.stemGains.isEmpty,
              let source = engine.source(on: deck) else { return }
        checkedStemCache.insert(deck)
        decks[deck]!.isSeparating = true
        decks[deck]!.separationError = nil
        let id = UUID()
        separations[deck] = id
        let work = Task.detached(priority: .utility) { [stemCache] () throws -> (LoadedTrack, VocalActivity)? in
            let result: LoadedTrack?
            if cacheOnly { result = try source.cachedStems(in: stemCache) }
            else { result = try await source.separatingStems(cache: stemCache) }
            guard let result else { return nil }
            return (result, try VocalActivity(track: result))
        }
        stemJobs[id] = Task { [weak self] in
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard let self else { return }
            self.stemJobs[id] = nil
            guard !Task.isCancelled, self.separations[deck] == id else { return }
            self.separations[deck] = nil
            self.decks[deck]!.isSeparating = false
            switch result {
            case .success(let track):
                if let (samples, activity) = track, self.engine.installStems(samples, on: deck) {
                    self.vocals[deck] = activity
                    self.decks[deck]!.stemGains = Dictionary(uniqueKeysWithValues: Stem.allCases.map { ($0, 1) })
                }
            case .failure(let error):
                if !cacheOnly { self.decks[deck]!.separationError = error.localizedDescription }
            }
        }
    }

    public func cancelSeparation(_ deck: DeckID) {
        if let id = separations.removeValue(forKey: deck) { stemJobs[id]?.cancel() }
        decks[deck]!.isSeparating = false
    }

    func waitForSeparation(_ deck: DeckID) async {
        if let id = separations[deck] { await stemJobs[id]?.value }
    }

    public var hasPendingStemJobs: Bool { !stemJobs.isEmpty }

    public func shutdownStems() async {
        setStemsEnabled(false)
        for job in stemJobs.values { await job.value }
    }

    private func load(_ url: URL, on deck: DeckID) {
        cancelSeparation(deck)
        decks[deck]!.separationError = nil
        loads[deck]?.cancel()
        decks[deck]!.isLoading = true
        decks[deck]!.error = nil
        loads[deck] = Task {
            do {
                async let tags = TrackTags.read(url)
                let track = try await Self.decode(url)
                let details = await tags
                try Task.checkCancellation()
                // Let the old track fade out before it is swapped.
                if engine.isPlaying(deck) {
                    setPlaying(false, deck)
                    try await Task.sleep(for: .milliseconds(40))
                }
                engine.setTrack(track, on: deck)
                autoMixer.forgetStemMoves(on: deck)
                vocals[deck] = nil
                checkedStemCache.remove(deck)
                decks[deck]!.stemGains = [:]
                taps[deck] = nil
                previewing.remove(deck)
                decks[deck]!.cuePoint = 0
                decks[deck]!.slipPad = nil
                loopStarts[deck] = nil
                decks[deck]!.loop = nil
                scratching.remove(deck)
                fitTempoRange(deck, to: decks[deck]!.tempo)
                decks[deck]!.url = url
                decks[deck]!.title = details.title ?? url.deletingPathExtension().lastPathComponent
                decks[deck]!.artist = details.artist
                decks[deck]!.duration = track.duration
                decks[deck]!.overview = track.overview
                decks[deck]!.waveform = track.detail
                decks[deck]!.isPlaying = false
                decks[deck]!.isLoading = false
                syncDidLoad(deck)
                // Files loaded straight onto a deck join the library, which gives them a BPM.
                if library.track(at: url) == nil { send(.importFiles([url])) }
            } catch {
                // A cancelled load was replaced by a newer one, which owns the state now.
                guard !Task.isCancelled else { return }
                decks[deck]!.isLoading = false
                decks[deck]!.error = "Can't load \(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
    }

    private nonisolated static func decode(_ url: URL) async throws -> LoadedTrack {
        let work = Task.detached(priority: .userInitiated) { try LoadedTrack(url: url) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
