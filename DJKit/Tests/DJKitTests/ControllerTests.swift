import CoreMIDI
import Foundation
import Synchronization
import Testing
@testable import DJAudio
@testable import DJCore
@testable import DJLibrary
@testable import DJMIDI

@MainActor
struct ControllerTests {
    let engine: MixEngine
    let library: Library
    let dj: DJController
    let mapping: DJ2GO2
    private static let sound = URL(filePath: "/System/Library/Sounds/Funk.aiff")

    init() async throws {
        engine = try MixEngine(offline: true)
        library = try Library(path: ":memory:")
        dj = DJController(engine: engine, library: library)
        mapping = DJ2GO2(dj: dj)
        await library.importFiles([Self.sound, URL(filePath: "/System/Library/Sounds/Glass.aiff")])
        await library.waitForAnalysis()
        for deck in DeckID.allCases {
            dj.send(.load(deck, Self.sound))
            await dj.waitForLoad(deck)
        }
        let id = library.track(at: Self.sound)!.id
        library.setBPM(240, for: id)
        library.setFirstBeat(0, for: id)
    }

    private func press(_ status: UInt8, _ note: UInt8) {
        mapping.handle(MIDIMessage(0x90 | status, note, 127))
        mapping.handle(MIDIMessage(0x80 | status, note, 0))
    }

    private func turn(_ channel: UInt8, _ number: UInt8, _ value: UInt8) {
        mapping.handle(MIDIMessage(0xB0 | channel, number, value))
    }

    @Test func buttonsReachTheirDeck() {
        press(1, 0x00)
        #expect(dj.deck(.b).isPlaying && !dj.deck(.a).isPlaying)
        press(0, 0x1B)
        #expect(dj.deck(.a).isCued && !dj.deck(.b).isCued)
        press(0, 0x02)
        #expect(dj.syncLeader == .b)
        press(1, 0x02)
        #expect(dj.syncLeader == nil)
    }

    @Test func screenStaysOnOnlyWhilePlaying() throws {
        #expect(!dj.isHoldingScreenAwake)
        press(1, 0x00)
        dj.refresh()
        #expect(dj.isHoldingScreenAwake)
        dj.setKeepsScreenAwake(false)
        #expect(!dj.isHoldingScreenAwake)
        dj.setKeepsScreenAwake(true)
        #expect(dj.isHoldingScreenAwake)
        press(1, 0x00)
        dj.refresh()
        #expect(!dj.isHoldingScreenAwake)

        let suite = "djmac-test-\(UUID().uuidString)"
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        DJController(engine: engine, library: library, settings: settings).setKeepsScreenAwake(false)
        #expect(!DJController(engine: engine, library: library, settings: settings).keepsScreenAwake)
    }

    @Test func padsFollowThePadMode() throws {
        press(4, 0x02)
        #expect(dj.track(on: .a)?.hotCues == [1: 0])
        press(4, 0x0A)
        #expect(dj.track(on: .a)?.hotCues == [:])
        press(5, 0x11)
        #expect(dj.deck(.b).loop == 0...0.25)
        press(5, 0x12)
        #expect(dj.deck(.b).loop == 0...0.5) // resized, not switched off
        press(5, 0x12)
        #expect(dj.deck(.b).loop == nil)
        press(5, 0x11)
        for beats in [0.5, 0.25, 0.125, 0.125] {
            press(5, 0x24)
            #expect(dj.deck(.b).loop == 0...(beats / 4))
        }
        press(4, 0x31)
        #expect(dj.deck(.a).effects == [.echo])
        press(4, 0x34)
        #expect(!dj.deck(.a).isKeyLocked)

        press(4, 0x21) // manual loop
        dj.send(.seek(.a, 0.76))
        press(4, 0x22)
        #expect(dj.deck(.a).loop == 0...0.75)
    }

    @Test func jogScratchesWhenTouchedAndNudgesOtherwise() throws {
        _ = try engine.renderOffline(frames: 512) // settles the load
        mapping.handle(MIDIMessage(0x90, 0x06, 127))
        for _ in 0..<59 { turn(0, 0x06, 1) } // a quarter turn
        _ = try engine.renderOffline(frames: 22_050)
        #expect(abs(dj.position(.a) - 0.45) < 0.01)
        for _ in 0..<59 { turn(0, 0x06, 127) }
        _ = try engine.renderOffline(frames: 22_050)
        #expect(dj.position(.a) < 0.01)
        mapping.handle(MIDIMessage(0x80, 0x06, 0))
        _ = try engine.renderOffline(frames: 512)

        press(0, 0x00)
        _ = try engine.renderOffline(frames: 4410)
        for _ in 0..<10 { turn(0, 0x06, 1) }
        _ = try engine.renderOffline(frames: 22_050)
        #expect(abs(dj.position(.a) - 0.615) < 0.003)
    }

    @Test func unpluggingEndsHeldCuePreviews() throws {
        _ = try engine.renderOffline(frames: 512)
        for channel: UInt8 in [0, 1] {
            mapping.handle(MIDIMessage(0x90 | channel, 0x01, 127))
        }
        _ = try engine.renderOffline(frames: 4410)
        for deck in DeckID.allCases { #expect(dj.position(deck) > 0.05) }
        mapping.reset()
        _ = try engine.renderOffline(frames: 512)
        for deck in DeckID.allCases {
            #expect(!dj.deck(deck).isPlaying)
            #expect(dj.position(deck) < 0.005)
        }
    }

    @Test func unpluggingKeepsLatchedPlayback() {
        mapping.handle(MIDIMessage(0x90, 0x01, 127))
        press(0, 0x00)
        mapping.reset()
        #expect(dj.deck(.a).isPlaying)
    }

    @Test func padAndTransportLightsFollowBothDecks() {
        func lit(_ status: UInt8, _ number: UInt8) -> Bool {
            mapping.lights().contains(MIDIMessage(status, number, 127))
        }
        for channel: UInt8 in [0, 1] {
            let buttons = 0x90 + channel, pads = 0x94 + channel
            #expect(lit(buttons, 1))
            press(channel, 0)
            #expect(lit(buttons, 0))
            #expect(!lit(buttons, 1))
            press(channel, 0)
            press(channel, 0x1B)
            #expect(lit(buttons, 0x1B))
            for slot: UInt8 in 1...4 {
                press(channel + 4, slot)
                #expect(lit(pads, slot))
                press(channel + 4, 8 + slot)
                #expect(!lit(pads, slot))
                press(channel + 4, 0x10 + slot)
                #expect(lit(pads, 0x10 + slot))
                #expect(lit(pads, 0x23))
                press(channel + 4, 0x23)
                #expect(!lit(pads, 0x23))
                let wasLit = lit(pads, 0x30 + slot)
                press(channel + 4, 0x30 + slot)
                #expect(lit(pads, 0x30 + slot) != wasLit)
            }
        }
    }

    @Test func unpluggingReleasesTheJog() throws {
        press(0, 0x00)
        mapping.handle(MIDIMessage(0x90, 0x06, 127))
        _ = try engine.renderOffline(frames: 4410)
        let held = dj.position(.a)
        mapping.reset()
        _ = try engine.renderOffline(frames: 22_050)
        #expect(dj.position(.a) > held + 0.3)
    }

    @Test func fadersCoverTheirRange() {
        for (value, crossfader) in [(UInt8(0), -1.0), (64, 0), (127, 1)] {
            for step in stride(from: 0, through: value, by: 1) { turn(15, 0x08, step) }
            #expect(dj.crossfader == crossfader)
            for step in stride(from: 127, through: 0, by: -1) { turn(15, 0x08, UInt8(step)) }
        }
        turn(0, 0x09, 127)
        #expect(dj.deck(.a).tempo == 0.08)
    }

    @Test func knobsWaitForPickupInsteadOfJumping() {
        press(0, 0x00)
        dj.send(.setVolume(.a, 0.5))
        turn(0, 0x16, 120)
        #expect(dj.deck(.a).volume == 0.5) // far away while playing: ignored
        turn(0, 0x16, 100)
        #expect(dj.deck(.a).volume == 0.5)
        turn(0, 0x16, 60) // passed it
        #expect(abs(dj.deck(.a).volume - 60.0 / 127) < 1e-9)
        turn(0, 0x16, 20) // now in control, even in big steps
        #expect(abs(dj.deck(.a).volume - 20.0 / 127) < 1e-9)
    }

    @Test func effectAmountFollowsAndReportsBothDecks() {
        #expect(mapping.lights().contains(MIDIMessage(0xB0, 0x5B, 64)))
        press(1, 0x00) // no pickup, even while playing
        turn(1, 0x5B, 127)
        #expect(dj.deck(.b).effectAmount == 1 && dj.deck(.a).effectAmount == 0.5)
        turn(0, 0x5B, 0)
        #expect(dj.deck(.a).effectAmount == 0)
        #expect(mapping.lights().contains(MIDIMessage(0xB1, 0x5B, 127)))
        #expect(mapping.lights().contains(MIDIMessage(0xB0, 0x5B, 0)))
    }

    @Test func filteringClearsOnlyHiddenSelections() {
        let ids = library.tracks.map(\.id)
        dj.visibleTracks = ids
        dj.librarySelection = Set(ids)
        dj.visibleTracks = [ids[1]]
        #expect(dj.librarySelection == [ids[1]])
        dj.visibleTracks = []
        #expect(dj.librarySelection.isEmpty)
    }

    @Test func encoderBrowsesAndLoads() async throws {
        let ids = library.tracks.map(\.id)
        dj.visibleTracks = ids
        turn(15, 0x00, 1)
        #expect(dj.librarySelection == [ids[0]])
        turn(15, 0x00, 1)
        turn(15, 0x00, 1)
        #expect(dj.librarySelection == [ids[1]])
        turn(15, 0x00, 127)
        turn(15, 0x00, 1)
        mapping.handle(MIDIMessage(0x9F, 0x03, 127))
        await dj.waitForLoad(.b)
        #expect(dj.track(on: .b)?.id == ids[1])

        press(1, 0x00)
        dj.librarySelection = [ids[0]]
        mapping.handle(MIDIMessage(0x9F, 0x03, 127)) // never replaces a playing track
        await dj.waitForLoad(.b)
        #expect(dj.track(on: .b)?.id == ids[1])
    }

    @Test func everyListedInputHasAMapping() {
        var check = InputCheck()
        func send(_ status: UInt8, _ number: UInt8, _ value: UInt8) {
            let message = MIDIMessage(status, number, value)
            if mapping.handle(message) != nil { check.record(message) }
        }
        for channel: UInt8 in [0, 1, 15] {
            for number: UInt8 in [0, 1, 2, 3, 6, 0x1B] {
                send(0x90 | channel, number, 127)
                send(0x80 | channel, number, 0)
            }
            for number: UInt8 in [0, 6, 8, 9, 10, 12, 0x16] {
                send(0xB0 | channel, number, 1)
                send(0xB0 | channel, number, 127)
            }
        }
        for channel: UInt8 in [4, 5] {
            for base: UInt8 in [0, 8, 16, 32, 48] {
                for pad: UInt8 in 1...4 { send(0x90 | channel, base + pad, 127) }
            }
        }
        #expect(check.count == InputCheck.total)
        for group in InputCheck.groups {
            for i in group.controls.indices { #expect(check.received(group, at: i)) }
        }
    }

    @Test func inputCheckRequiresGesturesAndSeparatesDecks() {
        var check = InputCheck()
        for message in [MIDIMessage(0x80, 1, 0), MIDIMessage(0x90, 1, 100), MIDIMessage(0x81, 1, 0),
                        MIDIMessage(0xB0, 6, 1), MIDIMessage(0xB1, 6, 127), MIDIMessage(0xBF, 8, 63),
                        MIDIMessage(0xBF, 8, 64), MIDIMessage(0x94, 1, 0), MIDIMessage(0x90, 0x7F, 127)] {
            check.record(message)
        }
        #expect(check.count == 0)
        for message in [MIDIMessage(0x90, 1, 0), MIDIMessage(0xB0, 6, 127), MIDIMessage(0xBF, 8, 69),
                        MIDIMessage(0x94, 1, 127), MIDIMessage(0x94, 1, 127), MIDIMessage(0x95, 1, 127)] {
            check.record(message)
        }
        #expect(check.count == 5)
        #expect(InputCheck.total == 63)
    }

    /// The whole path through CoreMIDI, with a virtual controller standing in for the hardware.
    @Test func connectsToAVirtualController() async throws {
        final class Received: Sendable { let bytes = Mutex<[[UInt8]]>([]) }
        let received = Received()
        var client = MIDIClientRef(), source = MIDIEndpointRef(), destination = MIDIEndpointRef()
        #expect(MIDIClientCreate("DJMac test" as CFString, nil, nil, &client) == noErr)
        defer { MIDIClientDispose(client) }
        let name = "DJMac Fixture " + UUID().uuidString
        makeVirtualDestination(client, &destination, name: name) { bytes in received.bytes.withLock { $0.append(bytes) } }
        #expect(MIDISourceCreate(client, name as CFString, &source) == noErr)

        let hub = ControllerHub(dj: dj, endpointName: name)
        hub.isMonitoring = true
        hub.start()
        await wait { hub.connected == name }

        var list = MIDIPacketList()
        let packet = MIDIPacketListInit(&list)
        _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, packet, 0, 3, [0x90, 0x00, 0x7F])
        MIDIReceived(source, &list)
        await wait { dj.deck(.a).isPlaying }
        #expect(hub.log.first?.action == "Play a")
        #expect(hub.check.count == 1)
        hub.resetMonitor()
        #expect(hub.log.isEmpty && hub.check.count == 0)
        MIDIReceived(source, &list)
        await wait { hub.check.count == 1 }
        MIDIReceived(source, &list)
        await wait { dj.deck(.a).isPlaying }
        // CoreMIDI may join messages into one packet.
        func sent(_ bytes: [UInt8]) -> Bool { received.bytes.withLock { $0.contains { $0.contains(bytes) } } }
        await wait { sent(DJ2GO2.reportPositions) }
        await wait { sent([0x90, 0x00, 0x7F]) } // play light

        // The phone app opens late and asks for everything again.
        received.bytes.withLock { $0 = [] }
        let hello: [UInt8] = [0xF0, 0x7D, 0x44, 0x4A, 0x02, 0x01, 0xF7]
        let greeting = MIDIPacketListInit(&list)
        _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, greeting, 0, hello.count, hello)
        MIDIReceived(source, &list)
        await wait { sent([0x90, 0x00, 0x7F]) }

        MIDIEndpointDispose(source)
        await wait { hub.connected == nil }
        #expect(hub.check.count == 0 && hub.log.isEmpty)
    }

    /// Waits up to 10 seconds, since other tests share the main thread.
    private func wait(_ line: SourceLocation = #_sourceLocation, until condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(condition(), sourceLocation: line)
    }
}

private func makeVirtualDestination(
    _ client: MIDIClientRef, _ endpoint: inout MIDIEndpointRef, name: String, onBytes: @escaping @Sendable ([UInt8]) -> Void
) {
    MIDIDestinationCreateWithBlock(client, name as CFString, &endpoint) { list, _ in
        for packet in list.unsafeSequence() { onBytes(Array(packet.bytes())) }
    }
}
