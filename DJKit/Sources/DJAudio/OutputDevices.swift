import AudioToolbox
import CoreAudio
import Foundation

public struct OutputDevice: Identifiable, Sendable, Equatable {
    let deviceID: AudioDeviceID
    /// First of the two channels used. DJ controllers have the main mix on 1-2 and headphones on 3-4.
    let firstChannel: Int
    let channelCount: Int
    /// Stays the same across restarts and reconnects.
    public let id: String
    public let name: String
}

extension AUAudioUnit {
    /// Sends stereo to the device's chosen channel pair. Call while stopped.
    func use(_ device: OutputDevice) throws {
        if deviceID != device.deviceID { try setDeviceID(device.deviceID) }
        guard device.channelCount > 2 else { return channelMap = nil }
        channelMap = (0..<device.channelCount).map { channel in
            let index = channel - device.firstChannel
            return NSNumber(value: (0..<2).contains(index) ? index : -1)
        }
    }
}

/// Lists output devices and reports when they, or the system default, change.
@MainActor
final class OutputDevices {
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let watched = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice]

    private let listener: AudioObjectPropertyListenerBlock

    init(onChange: @escaping @MainActor () -> Void) {
        listener = Self.makeListener(onChange)
        for selector in Self.watched {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(Self.system, &address, .main, listener)
        }
    }

    isolated deinit {
        for selector in Self.watched {
            var address = Self.address(selector)
            AudioObjectRemovePropertyListenerBlock(Self.system, &address, .main, listener)
        }
    }

    private nonisolated static func makeListener(
        _ onChange: @escaping @MainActor () -> Void
    ) -> AudioObjectPropertyListenerBlock {
        { _, _ in MainActor.assumeIsolated { onChange() } } // registered on the main queue
    }

    static func all() -> [OutputDevice] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.flatMap { id -> [OutputDevice] in
            let channels = outputChannels(id)
            guard channels > 0, let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName),
                  // Made by the audio engine for its own use.
                  !uid.hasPrefix("CADefaultDeviceAggregate") else { return [] }
            guard channels >= 4 else {
                return [OutputDevice(deviceID: id, firstChannel: 0, channelCount: channels, id: uid, name: name)]
            }
            return stride(from: 0, to: channels - 1, by: 2).map { first in
                OutputDevice(
                    deviceID: id, firstChannel: first, channelCount: channels,
                    id: first == 0 ? uid : "\(uid)#\(first + 1)", name: "\(name) (\(first + 1)–\(first + 2))")
            }
        }
    }

    static func systemDefault() -> AudioDeviceID? {
        var address = address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func outputChannels(_ id: AudioDeviceID) -> Int {
        var address = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { memory.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, memory) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(memory.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
