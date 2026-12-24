import CoreMIDI
import DJCore
import Foundation
import Observation

/// Finds the controller, connects it whenever it is plugged in, and keeps its lights up to date.
@MainActor
@Observable
public final class ControllerHub {
    public struct LogEntry: Identifiable, Sendable {
        public let id: Int
        public let message: MIDIMessage
        /// Nil if the app does not use this message.
        public let action: String?
    }

    /// Name of the connected controller.
    public private(set) var connected: String?
    /// Latest messages first, while `isMonitoring`.
    public private(set) var log: [LogEntry] = []
    public private(set) var check = InputCheck()
    public var isMonitoring = false {
        didSet { if !isMonitoring { resetMonitor() } }
    }

    public func resetMonitor() {
        check = InputCheck()
        log = []
    }

    @ObservationIgnored private let mapping: DJ2GO2
    @ObservationIgnored private var client = MIDIClientRef()
    @ObservationIgnored private var input = MIDIPortRef()
    @ObservationIgnored private var output = MIDIPortRef()
    @ObservationIgnored private var source: MIDIEndpointRef?
    @ObservationIgnored private var destination: MIDIEndpointRef?
    @ObservationIgnored private var sentLights: [UInt16: UInt8] = [:]
    @ObservationIgnored private var lightTask: Task<Void, Never>?
    @ObservationIgnored private var nextLogID = 0

    private static let logLength = 12

    private let endpointName: String?

    public convenience init(dj: DJController) { self.init(dj: dj, endpointName: nil) }

    /// Tests use a dedicated virtual pair that production hubs cannot discover.
    init(dj: DJController, endpointName: String?) {
        self.endpointName = endpointName
        mapping = DJ2GO2(dj: dj)
    }

    isolated deinit {
        lightTask?.cancel()
        MIDIClientDispose(client)
    }

    public func start() {
        guard client == 0 else { return }
        Self.createPorts(client: &client, input: &input, output: &output, hub: WeakHub(self))
        connect()
        lightTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.updateLights()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private struct WeakHub: Sendable {
        weak let hub: ControllerHub?
        init(_ hub: ControllerHub) { self.hub = hub }
    }

    /// Nonisolated because CoreMIDI calls the blocks on its own threads.
    private nonisolated static func createPorts(
        client: inout MIDIClientRef, input: inout MIDIPortRef, output: inout MIDIPortRef, hub: WeakHub
    ) {
        MIDIClientCreateWithBlock("DJ Mac" as CFString, &client) { notification in
            guard notification.pointee.messageID == .msgSetupChanged else { return }
            DispatchQueue.main.async { hub.hub?.connect() }
        }
        MIDIInputPortCreateWithProtocol(client, "Input" as CFString, ._1_0, &input) { events, _ in
            var messages: [MIDIMessage] = []
            var saidHello = false
            for packet in events.unsafeSequence() {
                let words = Array(packet.sequence())
                var index = 0
                while index < words.count {
                    let word = words[index]
                    let type = word >> 28
                    if type == 2 { // MIDI 1.0 channel message
                        messages.append(MIDIMessage(
                            UInt8(word >> 16 & 0xFF), UInt8(word >> 8 & 0x7F), UInt8(word & 0x7F)))
                    } else if type == 3, index + 1 < words.count {
                        saidHello = saidHello || isHello(word, words[index + 1])
                    }
                    index += type < 3 ? 1 : type < 5 ? 2 : 4
                }
            }
            guard saidHello || !messages.isEmpty else { return }
            DispatchQueue.main.async { [messages, saidHello] in
                if saidHello { hub.hub?.sentLights = [:] }
                hub.hub?.receive(messages)
            }
        }
        MIDIOutputPortCreate(client, "Output" as CFString, &output)
    }

    /// The phone controller sends `F0 7D 44 4A 02 <version> F7` when it opens and needs every light again.
    private nonisolated static func isHello(_ first: UInt32, _ second: UInt32) -> Bool {
        first & 0xF0FF_FFFF == 0x3005_7D44 && second >> 16 == 0x4A02
    }

    private func connect() {
        let found = (0..<MIDIGetNumberOfSources()).map(MIDIGetSource).first { isController($0) }
        if found != source {
            resetMonitor()
            if let source {
                MIDIPortDisconnectSource(input, source)
                mapping.reset()
            }
            source = found
            if let found { MIDIPortConnectSource(input, found, nil) }
        }
        let target = (0..<MIDIGetNumberOfDestinations()).map(MIDIGetDestination).first { isController($0) }
        if target != destination {
            destination = target
            sentLights = [:]
            send(DJ2GO2.reportPositions)
        }
        connected = source.map(Self.name)
    }

    private func isController(_ endpoint: MIDIEndpointRef) -> Bool {
        let name = Self.name(endpoint)
        if let endpointName { return name == endpointName }
        return name.localizedCaseInsensitiveContains("DJ2GO2")
    }

    private static func name(_ endpoint: MIDIEndpointRef) -> String {
        var name: Unmanaged<CFString>?
        guard MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &name) == noErr else { return "" }
        return name?.takeRetainedValue() as String? ?? ""
    }

    private func receive(_ messages: [MIDIMessage]) {
        for message in messages {
            let action = mapping.handle(message)
            guard isMonitoring else { continue }
            if action != nil { check.record(message) }
            log.insert(LogEntry(id: nextLogID, message: message, action: action), at: 0)
            if log.count > Self.logLength { log.removeLast() }
            nextLogID += 1
        }
    }

    private func updateLights() {
        guard destination != nil else { return }
        for light in mapping.lights() {
            let key = UInt16(light.status) << 8 | UInt16(light.number)
            guard sentLights[key] != light.value else { continue }
            sentLights[key] = light.value
            send([light.status, light.number, light.value])
        }
    }

    private func send(_ bytes: [UInt8]) {
        guard let destination else { return }
        var list = MIDIPacketList()
        let packet = MIDIPacketListInit(&list)
        // All messages here are far below the 256 bytes a single packet holds.
        _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, packet, 0, bytes.count, bytes)
        MIDISend(output, destination, &list)
    }
}
