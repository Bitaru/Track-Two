import AudioToolbox
import CoreAudio
import Foundation
import RealtimeCore

@available(macOS 14.2, *)
final class SystemAudioHAL: MacAudioCaptureHAL {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var running = false
    private var process = AudioObjectID(kAudioObjectUnknown)
    private var tapUID = ""
    private var deviceUID = ""
    private var format: AudioStreamBasicDescription?

    private func status(_ value: OSStatus, _ operation: String) throws {
        guard value == noErr else {
            if value == kAudioDevicePermissionsError { throw MacAudioCaptureError.permission }
            throw MacAudioCaptureError.unavailable(operation, value)
        }
    }

    private func address(_ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private func scalar<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T,
                           scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> T {
        var result = initial
        var size = UInt32(MemoryLayout<T>.size)
        var property = address(selector, scope)
        try withUnsafeMutablePointer(to: &result) { pointer in
            try status(AudioObjectGetPropertyData(id, &property, 0, nil, &size, pointer), "read property")
        }
        guard Int(size) == MemoryLayout<T>.size else { throw MacAudioCaptureError.unavailable("property size", 0) }
        return result
    }

    private func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        var property = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var result: Unmanaged<CFString>?
        try status(AudioObjectGetPropertyData(id, &property, 0, nil, &size, &result), "read UID")
        guard Int(size) == MemoryLayout<Unmanaged<CFString>?>.size, let result else {
            throw MacAudioCaptureError.unavailable("UID", 0)
        }
        return result.takeRetainedValue() as String
    }

    private func selfProcess() throws -> AudioObjectID {
        var pid = getpid()
        var result = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var property = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        let system = AudioObjectID(kAudioObjectSystemObject)
        try status(AudioObjectGetPropertyData(system, &property, UInt32(MemoryLayout<pid_t>.size),
                                              &pid, &size, &result), "resolve process")
        guard Int(size) == MemoryLayout<AudioObjectID>.size, result != kAudioObjectUnknown else {
            throw MacAudioCaptureError.unavailable("resolve process", 0)
        }
        let reportedPID = try scalar(result, kAudioProcessPropertyPID, pid_t(0))
        guard Self.validProcess(result, expectedPID: pid, actualPID: reportedPID) else {
            throw MacAudioCaptureError.unavailable("resolve process", 0)
        }
        return result
    }

    static func validProcess(_ object: AudioObjectID, expectedPID: pid_t, actualPID: pid_t) -> Bool {
        object != kAudioObjectUnknown && expectedPID > 0 && expectedPID == actualPID
    }

    static func makeDescription(excluding process: AudioObjectID) -> CATapDescription {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [process])
        description.name = "Intercom Lab Mac Audio"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        return description
    }

    func open(receiver: OpaquePointer) throws -> Double {
        process = try selfProcess()
        let description = Self.makeDescription(excluding: process)
        try status(AudioHardwareCreateProcessTap(description, &tap), "create tap")
        guard tap != kAudioObjectUnknown else { throw MacAudioCaptureError.unavailable("create tap", 0) }
        tapUID = try string(tap, kAudioTapPropertyUID)
        deviceUID = UUID().uuidString
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Intercom Lab Private Mac Audio",
            kAudioAggregateDeviceUIDKey: deviceUID,
            kAudioAggregateDeviceIsPrivateKey: 1,
            // Do not wait for another process to produce audio before starting the private device.
            kAudioAggregateDeviceTapAutoStartKey: 0,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID]]
        ]
        try status(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "create aggregate")
        guard device != kAudioObjectUnknown else { throw MacAudioCaptureError.unavailable("create aggregate", 0) }
        let current = try readFormat()
        try Self.validateFormat(current)
        format = current
        try validateIdentity()
        try status(AudioDeviceCreateIOProcID(device, lab_mac_audio_callback(),
                                             UnsafeMutableRawPointer(receiver), &ioProc), "create IOProc")
        guard let ioProc else { throw MacAudioCaptureError.unavailable("create IOProc", 0) }
        // A failed start may nevertheless have made the IOProc reachable.
        running = true
        try status(AudioDeviceStart(device, ioProc), "start capture")
        return current.mSampleRate
    }

    private func readFormat() throws -> AudioStreamBasicDescription {
        try scalar(device, kAudioDevicePropertyStreamFormat, AudioStreamBasicDescription(),
                   scope: kAudioObjectPropertyScopeInput)
    }

    static func validateFormat(_ value: AudioStreamBasicDescription) throws {
        let planar = value.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        guard value.mFormatID == kAudioFormatLinearPCM,
              value.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              value.mFormatFlags & kAudioFormatFlagIsPacked != 0,
              value.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              value.mBitsPerChannel == 32, value.mChannelsPerFrame == 2,
              value.mFramesPerPacket == 1,
              value.mBytesPerFrame == (planar ? 4 : 8),
              value.mBytesPerPacket == value.mBytesPerFrame,
              value.mSampleRate.isFinite, (8_000...192_000).contains(value.mSampleRate) else {
            throw MacAudioCaptureError.formatChanged
        }
    }

    private func validateIdentity() throws {
        guard try selfProcess() == process,
              try string(tap, kAudioTapPropertyUID) == tapUID,
              try string(device, kAudioDevicePropertyDeviceUID) == deviceUID,
              try scalar(device, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 0 else {
            throw MacAudioCaptureError.unavailable("capture identity", 0)
        }
        try validateTapDescription()
        try validateTapList()
        try validateLayout()
    }

    private func validateTapDescription() throws {
        var property = address(kAudioTapPropertyDescription)
        var size = UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size)
        var value: Unmanaged<CATapDescription>?
        try status(AudioObjectGetPropertyData(tap, &property, 0, nil, &size, &value), "read tap description")
        guard Int(size) == MemoryLayout<Unmanaged<CATapDescription>?>.size, let value else {
            throw MacAudioCaptureError.unavailable("tap description", 0)
        }
        let description = value.takeRetainedValue()
        guard description.isPrivate, description.isExclusive, description.isMixdown, !description.isMono,
              description.muteBehavior == .mutedWhenTapped, description.deviceUID == nil,
              description.processes == [process] else {
            throw MacAudioCaptureError.unavailable("tap policy changed", 0)
        }
    }

    private func stringList(_ selector: AudioObjectPropertySelector) throws -> [String] {
        var property = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFArray>?>.size)
        var value: Unmanaged<CFArray>?
        try status(AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value), "read tap list")
        guard Int(size) == MemoryLayout<Unmanaged<CFArray>?>.size, let value,
              let strings = (value.takeRetainedValue() as NSArray) as? [String] else {
            throw MacAudioCaptureError.unavailable("aggregate list", 0)
        }
        return strings
    }

    private func validateTapList() throws {
        guard try stringList(kAudioAggregateDevicePropertyTapList) == [tapUID],
              try stringList(kAudioAggregateDevicePropertyFullSubDeviceList).isEmpty else {
            throw MacAudioCaptureError.unavailable("aggregate composition changed", 0)
        }
    }

    private func validateLayout() throws {
        var property = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        try status(AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size), "read input layout size")
        let capacity = Int(size)
        guard capacity >= MemoryLayout<AudioBufferList>.size else { throw MacAudioCaptureError.formatChanged }
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: capacity, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { storage.deallocate() }
        try status(AudioObjectGetPropertyData(device, &property, 0, nil, &size, storage), "read input layout")
        guard Int(size) <= capacity else { throw MacAudioCaptureError.formatChanged }
        let list = storage.assumingMemoryBound(to: AudioBufferList.self)
        guard lab_channel_count(list, Int(size)) == 2, let format else { throw MacAudioCaptureError.formatChanged }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        guard planar ? buffers.count == 2 && buffers.allSatisfy({ $0.mNumberChannels == 1 })
            : buffers.count == 1 && buffers[0].mNumberChannels == 2 else {
            throw MacAudioCaptureError.formatChanged
        }
    }

    func check(rate: Double) throws {
        try validateIdentity()
        guard try scalar(device, kAudioDevicePropertyDeviceIsRunning, UInt32(0)) != 0 else {
            throw MacAudioCaptureError.unavailable("capture stopped", 0)
        }
        let current = try readFormat()
        try Self.validateFormat(current)
        guard let format, rate == current.mSampleRate,
              format.mSampleRate == current.mSampleRate, format.mFormatID == current.mFormatID,
              format.mFormatFlags == current.mFormatFlags, format.mBytesPerPacket == current.mBytesPerPacket,
              format.mFramesPerPacket == current.mFramesPerPacket, format.mBytesPerFrame == current.mBytesPerFrame,
              format.mChannelsPerFrame == current.mChannelsPerFrame,
              format.mBitsPerChannel == current.mBitsPerChannel else { throw MacAudioCaptureError.formatChanged }
    }

    func close() -> (safe: Bool, failure: MacAudioCaptureError?) {
        var failure: MacAudioCaptureError?
        var stopped = true
        if running, let ioProc {
            let result = AudioDeviceStop(device, ioProc)
            stopped = result == noErr
            if !stopped { failure = .cleanup("stop capture", result) }
            running = false
        }
        var safe = ioProc == nil
        if let ioProc {
            let result = AudioDeviceDestroyIOProcID(device, ioProc)
            safe = stopped && result == noErr
            if result != noErr, failure == nil { failure = .cleanup("destroy IOProc", result) }
            self.ioProc = nil
        }
        // If quiescence is uncertain, keep the device, tap and receiver alive for process lifetime.
        guard safe else { return (false, failure) }
        if device != kAudioObjectUnknown {
            let result = AudioHardwareDestroyAggregateDevice(device)
            if result != noErr, failure == nil { failure = .cleanup("destroy aggregate", result) }
            device = AudioObjectID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            let result = AudioHardwareDestroyProcessTap(tap)
            if result != noErr, failure == nil { failure = .cleanup("destroy tap", result) }
            tap = AudioObjectID(kAudioObjectUnknown)
        }
        return (true, failure)
    }
}
