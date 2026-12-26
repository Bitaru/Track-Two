import ConversationCore
import CoreAudio
import Foundation
import RealtimeCore

struct RecoveryReadFailure: Error {
    let status: Int32
    let selector: UInt32
    var deviceID: UInt32?
    var role: String?

    init(status: Int32, selector: UInt32) {
        self.status = status
        self.selector = selector
    }
}

private struct Property {
    let device: AudioObjectID
    let selector: AudioObjectPropertySelector
    let scope: AudioObjectPropertyScope

    init(
        _ device: AudioObjectID, _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) {
        self.device = device
        self.selector = selector
        self.scope = scope
    }

    struct Failure: Error {
        let property: Property
        let status: OSStatus
    }

    func read<T>(_ decode: (UnsafeMutableRawPointer, Int) throws -> T) throws -> T {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
        guard status == noErr else { throw Failure(property: self, status: status) }
        let storage = UnsafeMutableRawPointer.allocate(byteCount: max(1, Int(size)), alignment: 8)
        defer { storage.deallocate() }
        if size > 0 {
            status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, storage)
            guard status == noErr else { throw Failure(property: self, status: status) }
        }
        return try decode(storage, Int(size))
    }

    var malformed: Failure { Failure(property: self, status: kAudioHardwareBadPropertySizeError) }

    func string() throws -> String {
        try read { storage, bytes in
            guard bytes == MemoryLayout<Unmanaged<CFString>>.size else { throw malformed }
            return storage.load(as: Unmanaged<CFString>.self).takeRetainedValue() as String
        }
    }

    func scalar<T>(_ type: T.Type) throws -> T {
        try read { storage, bytes in
            guard bytes == MemoryLayout<T>.size else { throw malformed }
            return storage.load(as: T.self)
        }
    }

    func channels() throws -> Int {
        try read { storage, bytes in
            let count = lab_channel_count(storage.assumingMemoryBound(to: AudioBufferList.self), bytes)
            guard count >= 0 else { throw malformed }
            return Int(count)
        }
    }
}

extension Endpoint {
    var isBluetooth: Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    // Only inspect the selected device. A reconnect invalidates the original object ID.
    func isIdle() throws -> Bool {
        guard try Property(deviceID, kAudioDevicePropertyDeviceUID).string() == uid,
            try Property(deviceID, kAudioDevicePropertyDeviceIsAlive).scalar(UInt32.self) != 0
        else {
            throw RouteIsolation.Blocked.deviceChanged
        }
        return try Property(deviceID, kAudioDevicePropertyDeviceIsRunningSomewhere).scalar(UInt32.self) == 0
    }

    // Read only the selected object; its UID and live properties must still match the binding.
    func silentObservation(input: Bool) throws -> SilentRoutes.Observation {
        let alive = try Property(deviceID, kAudioDevicePropertyDeviceIsAlive).scalar(UInt32.self) != 0
        let uid = try Property(deviceID, kAudioDevicePropertyDeviceUID).string()
        let transport = try Property(deviceID, kAudioDevicePropertyTransportType).scalar(UInt32.self)
        let rate = try Property(deviceID, kAudioDevicePropertyNominalSampleRate).scalar(Double.self)
        let scope = input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput
        let channels = try Property(deviceID, kAudioDevicePropertyStreamConfiguration, scope).channels()
        let busy = try Property(deviceID, kAudioDevicePropertyDeviceIsRunningSomewhere).scalar(UInt32.self) != 0
        return SilentRoutes.Observation(
            uid: uid, alive: alive, transport: transport,
            rate: rate, channels: channels, busy: busy)
    }

    func outputProfile() throws -> RouteIsolation.Output {
        let rate = try Property(deviceID, kAudioDevicePropertyNominalSampleRate).scalar(Double.self)
        let channels = try Property(
            deviceID, kAudioDevicePropertyStreamConfiguration,
            kAudioDevicePropertyScopeOutput
        ).channels()
        guard rate.isFinite, rate > 0, channels > 0 else { throw RouteIsolation.Blocked.deviceChanged }
        return RouteIsolation.Output(rate: rate, channels: channels)
    }
}

@available(macOS 14.2, *)
func listeningOutputProcesses() throws -> [ListeningRelease.ProcessObservation] {
    let list = Property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
    let objects: [AudioObjectID] = try list.read { storage, bytes in
        let stride = MemoryLayout<AudioObjectID>.stride
        guard bytes.isMultiple(of: stride) else { throw list.malformed }
        return Array(UnsafeBufferPointer(
            start: storage.assumingMemoryBound(to: AudioObjectID.self), count: bytes / stride))
    }
    return try objects.map { object in
        let pid = try Property(object, kAudioProcessPropertyPID).scalar(pid_t.self)
        let running = try Property(object, kAudioProcessPropertyIsRunningOutput).scalar(UInt32.self) != 0
        let devices: [AudioObjectID]
        if running {
            let property = Property(object, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput)
            devices = try property.read { storage, bytes in
                let stride = MemoryLayout<AudioObjectID>.stride
                guard bytes.isMultiple(of: stride) else { throw property.malformed }
                return Array(UnsafeBufferPointer(
                    start: storage.assumingMemoryBound(to: AudioObjectID.self), count: bytes / stride))
            }
        } else {
            devices = []
        }
        return ListeningRelease.ProcessObservation(pid: pid, runningOutput: running, devices: devices)
    }
}

// These readers are confined to route observation and do not change device state.
func routeTranslateUID(_ uid: String) throws -> UInt32? {
    let property = Property(
        AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyTranslateUIDToDevice)
    var address = AudioObjectPropertyAddress(
        mSelector: property.selector, mScope: property.scope,
        mElement: kAudioObjectPropertyElementMain)
    var qualifier = uid as CFString
    var result = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = withUnsafePointer(to: &qualifier) { pointer in
        AudioObjectGetPropertyData(
            property.device, &address, UInt32(MemoryLayout<CFString>.size), pointer,
            &size, &result)
    }
    guard status == noErr else { throw Property.Failure(property: property, status: status) }
    guard size == UInt32(MemoryLayout<AudioObjectID>.size) else { throw property.malformed }
    return result == kAudioObjectUnknown ? nil : result
}

func routeUID(_ id: UInt32) throws -> String {
    try Property(id, kAudioDevicePropertyDeviceUID).string()
}

func routeHidden(_ id: UInt32) throws -> Bool {
    try Property(id, kAudioDevicePropertyIsHidden).scalar(UInt32.self) != 0
}

private func builtInOutputEligible(_ id: UInt32) throws -> Bool {
    guard id > 1,
        try Property(id, kAudioDevicePropertyDeviceIsAlive).scalar(UInt32.self) != 0,
        try Property(id, kAudioDevicePropertyTransportType).scalar(UInt32.self)
            == kAudioDeviceTransportTypeBuiltIn
    else { return false }
    return try Property(
        id, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput
    ).channels() > 0
}

func routeIsBuiltInOutput(_ id: UInt32) -> Bool {
    (try? builtInOutputEligible(id)) ?? false
}

func verifyRecoveryAlert(_ id: UInt32, expectedUID: String) throws {
    do {
        try recoveryRead {
            guard try builtInOutputEligible(id) else { throw RecoveryRouteFault.alertIneligible }
            let uid = try routeUID(id)
            guard !uid.isEmpty, !expectedUID.isEmpty else { throw RecoveryRouteFault.alertUnverified }
            guard uid == expectedUID else { throw RecoveryRouteFault.alertIdentity }
            guard let translated = try routeTranslateUID(uid) else { throw RecoveryRouteFault.alertUnverified }
            guard translated == id, try routeUID(id) == uid else { throw RecoveryRouteFault.alertIdentity }
        }
    } catch let failure as RecoveryReadFailure {
        throw RecoveryRouteFault.alertRead(selector: failure.selector, status: failure.status)
    }
}

func recoveryBuiltInUID(_ id: UInt32, input: Bool) -> String? {
    guard id > 1 else { return nil }
    do {
        if input {
            guard try Property(id, kAudioDevicePropertyDeviceIsAlive).scalar(UInt32.self) != 0,
                try Property(id, kAudioDevicePropertyTransportType).scalar(UInt32.self)
                    == kAudioDeviceTransportTypeBuiltIn,
                try Property(id, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput)
                    .channels() > 0
            else { return nil }
        } else if !routeIsBuiltInOutput(id) {
            return nil
        }
        let uid = try routeUID(id)
        guard !uid.isEmpty, try routeTranslateUID(uid) == id, try routeUID(id) == uid else { return nil }
        return uid
    } catch {
        return nil
    }
}

func routeProfile(_ id: UInt32) throws -> UInt32 {
    // Build 26C62: audioaccessoryd's local audio profile selector.
    try Property(id, 0x61766370).scalar(UInt32.self)
}

func directRouteDevice(_ id: UInt32) throws -> DirectRouteProbe.Device {
    let alive = try Property(id, kAudioDevicePropertyDeviceIsAlive).scalar(UInt32.self) != 0
    let transport = try Property(id, kAudioDevicePropertyTransportType).scalar(UInt32.self)
    let input = try Property(id, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput).channels()
    let output = try Property(id, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput).channels()
    let idle = try Property(id, kAudioDevicePropertyDeviceIsRunningSomewhere).scalar(UInt32.self) == 0
    return DirectRouteProbe.Device(
        alive: alive, bluetooth: transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE,
        inputChannels: input, outputChannels: output, idle: idle)
}

func directRouteFormat(_ id: UInt32) throws -> DirectOutputFormat? {
    let streams = Property(id, kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
    let ids: [AudioStreamID] = try streams.read { storage, bytes in
        let stride = MemoryLayout<AudioStreamID>.stride
        guard bytes.isMultiple(of: stride) else { throw streams.malformed }
        return Array(UnsafeBufferPointer(
            start: storage.assumingMemoryBound(to: AudioStreamID.self), count: bytes / stride))
    }
    let rate = try Property(id, kAudioDevicePropertyNominalSampleRate).scalar(Double.self)
    let channels = try Property(
        id, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput).channels()
    guard rate.isFinite, rate > 0, channels > 0 else { return nil }
    for stream in ids {
        let format = try Property(stream, kAudioStreamPropertyVirtualFormat).scalar(AudioStreamBasicDescription.self)
        if directRouteUsableStream(format) { return DirectOutputFormat(rate: rate, channels: channels) }
    }
    return nil
}

func directRouteUsableStream(_ format: AudioStreamBasicDescription) -> Bool {
    format.mFormatID == kAudioFormatLinearPCM && format.mSampleRate.isFinite && format.mSampleRate > 0
        && format.mChannelsPerFrame > 0 && format.mBitsPerChannel > 0 && format.mBytesPerFrame > 0
        && format.mFramesPerPacket > 0 && format.mBytesPerPacket > 0
}

func directRouteProfile(_ id: UInt32) throws -> UInt32? {
    var address = AudioObjectPropertyAddress(
        mSelector: 0x61766370, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectHasProperty(id, &address) else { return nil }
    return try routeProfile(id)
}

func routeDefaultOutput() throws -> UInt32 {
    try Property(
        AudioObjectID(kAudioObjectSystemObject),
        kAudioHardwarePropertyDefaultOutputDevice
    ).scalar(UInt32.self)
}

struct AudioDefaults: Equatable {
    let input: AudioObjectID
    let output: AudioObjectID
    let systemOutput: AudioObjectID
}

func audioDefaults() throws -> AudioDefaults {
    let system = AudioObjectID(kAudioObjectSystemObject)
    return try AudioDefaults(
        input: Property(system, kAudioHardwarePropertyDefaultInputDevice).scalar(AudioObjectID.self),
        output: Property(system, kAudioHardwarePropertyDefaultOutputDevice).scalar(AudioObjectID.self),
        systemOutput: Property(system, kAudioHardwarePropertyDefaultSystemOutputDevice).scalar(AudioObjectID.self)
    )
}

func recoveryRead<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let failure as Property.Failure {
        var result = RecoveryReadFailure(status: failure.status, selector: failure.property.selector)
        result.deviceID = failure.property.device
        throw result
    }
}

func recoveryInventory(selected: [Endpoint]) throws -> [Endpoint] {
    try recoveryRead {
        let devices = Property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
        return try devices.read { storage, bytes in
            let stride = MemoryLayout<AudioDeviceID>.stride
            guard bytes.isMultiple(of: stride) else { throw devices.malformed }
            let ids = UnsafeBufferPointer(
                start: storage.assumingMemoryBound(to: AudioDeviceID.self),
                count: bytes / stride)
            var result: [Endpoint] = []
            for id in ids {
                let uid = try Property(id, kAudioDevicePropertyDeviceUID).string()
                guard let index = selected.firstIndex(where: { $0.uid == uid }) else { continue }
                // A second entry can resolve to a different UID and disappear from the filtered inventory.
                guard ids.firstIndex(of: id) == ids.lastIndex(of: id) else { throw devices.malformed }
                let streams = kAudioDevicePropertyStreamConfiguration
                do {
                    let endpoint = try recoveryRead {
                        try Endpoint(
                            uid: uid, deviceID: id, name: "",
                            transport: Property(id, kAudioDevicePropertyTransportType).scalar(UInt32.self),
                            inputChannels: Property(id, streams, kAudioDevicePropertyScopeInput).channels(),
                            outputChannels: Property(id, streams, kAudioDevicePropertyScopeOutput).channels())
                    }
                    result.append(endpoint)
                } catch var failure as RecoveryReadFailure {
                    failure.role = ["aInput", "bInput", "aOutput", "bOutput"][index]
                    throw failure
                }
            }
            return result
        }
    }
}

extension HeadsetFamily {
    init?(modelUID: String) {
        // Core Audio Bluetooth model UIDs are hexadecimal product then vendor, not the user-editable name.
        let fields = modelUID.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard fields.count == 2, let product = UInt16(fields[0], radix: 16),
              let vendor = UInt16(fields[1], radix: 16) else { return nil }
        self.init(bluetoothVendor: vendor, product: product)
    }
}

public func inventory() throws -> [Endpoint] {
    let devices = Property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
    return try devices.read { storage, bytes in
        let stride = MemoryLayout<AudioDeviceID>.stride
        guard bytes.isMultiple(of: stride) else { throw devices.malformed }
        let ids = UnsafeBufferPointer(
            start: storage.assumingMemoryBound(to: AudioDeviceID.self),
            count: bytes / stride)
        return try ids.map { id in
            let transport = Property(id, kAudioDevicePropertyTransportType)
            let streams = kAudioDevicePropertyStreamConfiguration
            var endpoint = try Endpoint(
                uid: Property(id, kAudioDevicePropertyDeviceUID).string(), deviceID: id,
                name: Property(id, kAudioObjectPropertyName).string(),
                transport: transport.scalar(UInt32.self),
                inputChannels: Property(id, streams, kAudioDevicePropertyScopeInput).channels(),
                outputChannels: Property(id, streams, kAudioDevicePropertyScopeOutput).channels()
            )
            if endpoint.isBluetooth, endpoint.outputChannels > 0,
               let model = try? Property(id, kAudioDevicePropertyModelUID).string() {
                endpoint.headsetFamily = HeadsetFamily(modelUID: model)
            }
            return endpoint
        }.sorted { $0.uid < $1.uid }
    }
}
