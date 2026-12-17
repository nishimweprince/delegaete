import AudioToolbox
import CoreAudio
import Domain
import Foundation

public struct MicrophoneDevice: Identifiable, Sendable {
    public let id: AudioDeviceID
    public let name: String

    public static func list() -> [MicrophoneDevice] {
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        let result = ids.withUnsafeMutableBytes { pointer in
            guard let address = pointer.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(system, &property, 0, nil, &size, address)
        }
        guard result == noErr else { return [] }
        return ids.compactMap { id in
            var input = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                   mScope: kAudioObjectPropertyScopeInput,
                                                   mElement: kAudioObjectPropertyElementMain)
            var count: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &input, 0, nil, &count) == noErr, count > 0 else { return nil }
            var nameProperty = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                          mScope: kAudioObjectPropertyScopeGlobal,
                                                          mElement: kAudioObjectPropertyElementMain)
            var name: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let state = AudioObjectGetPropertyData(id, &nameProperty, 0, nil, &nameSize, &name)
            guard state == noErr, let name else { return nil }
            return MicrophoneDevice(id: id, name: name.takeRetainedValue() as String)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func apply(_ device: AudioDeviceID, to unit: AudioUnit) throws {
        var device = device
        let result = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                          0, &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard result == noErr else { throw ServiceError("microphone_unavailable", "Reselect a connected microphone.", retryable: true) }
    }
}
