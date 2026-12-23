import CoreAudio
import Foundation
import RealtimeCore

/// Owns only the private aggregate devices created by this instance.
final class LiveAggregateHardware: AggregateHardware {
    private var ownedDevices: Set<AudioObjectID> = []

    private struct Failure: Error, CustomStringConvertible {
        let operation: String
        let status: OSStatus

        var description: String { "\(operation) (OSStatus \(status))" }
    }

    private struct Property {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope
        let operation: String

        init(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
             _ operation: String, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
            self.object = object
            self.selector = selector
            self.scope = scope
            self.operation = operation
        }

        var malformed: Failure {
            Failure(operation: operation, status: kAudioHardwareBadPropertySizeError)
        }

        func read<T>(_ decode: (UnsafeMutableRawPointer, Int) throws -> T) throws -> T {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                     mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            var status = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size)
            guard status == noErr else { throw Failure(operation: operation, status: status) }
            let capacity = Int(size)
            let storage = UnsafeMutableRawPointer.allocate(byteCount: max(1, capacity), alignment: 8)
            defer { storage.deallocate() }
            if size > 0 {
                status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, storage)
                guard status == noErr else { throw Failure(operation: operation, status: status) }
            }
            guard Int(size) <= capacity else { throw malformed }
            return try decode(storage, Int(size))
        }

        func scalar<T>(_ type: T.Type) throws -> T {
            try read { storage, bytes in
                guard bytes == MemoryLayout<T>.size else { throw malformed }
                return storage.load(as: T.self)
            }
        }

        func ids() throws -> [AudioObjectID] {
            try read { storage, bytes in
                guard bytes.isMultiple(of: MemoryLayout<AudioObjectID>.stride) else { throw malformed }
                return Array(UnsafeBufferPointer(start: storage.assumingMemoryBound(to: AudioObjectID.self),
                                                 count: bytes / MemoryLayout<AudioObjectID>.stride))
            }
        }

        func string() throws -> String {
            try read { storage, bytes in
                guard bytes == MemoryLayout<Unmanaged<CFString>?>.size,
                      let value = storage.load(as: Unmanaged<CFString>?.self) else { throw malformed }
                return value.takeRetainedValue() as String
            }
        }

        func strings() throws -> [String] {
            try read { storage, bytes in
                guard bytes == MemoryLayout<Unmanaged<CFArray>?>.size,
                      let value = storage.load(as: Unmanaged<CFArray>?.self) else { throw malformed }
                let array = value.takeRetainedValue() as NSArray
                guard let strings = array as? [String] else { throw malformed }
                return strings
            }
        }

        func composition() throws -> [[String: Any]] {
            try read { storage, bytes in
                guard bytes == MemoryLayout<Unmanaged<CFDictionary>?>.size,
                      let value = storage.load(as: Unmanaged<CFDictionary>?.self) else { throw malformed }
                let dictionary = value.takeRetainedValue() as NSDictionary
                guard let entries = dictionary[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]] else {
                    throw malformed
                }
                return entries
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

    private var system: AudioObjectID { AudioObjectID(kAudioObjectSystemObject) }

    private func devices() throws -> [(uid: String, id: AudioObjectID)] {
        let ids = try Property(system, kAudioHardwarePropertyDevices, "read devices").ids()
        return try ids.map { id in
            (try Property(id, kAudioDevicePropertyDeviceUID, "read device UID").string(), id)
        }
    }

    func environment() throws -> AggregateEnvironment {
        let uids = try devices().map(\.uid).sorted()
        return try AggregateEnvironment(
            deviceUIDs: uids,
            defaultInput: Property(system, kAudioHardwarePropertyDefaultInputDevice,
                                   "read default input").scalar(AudioObjectID.self),
            defaultOutput: Property(system, kAudioHardwarePropertyDefaultOutputDevice,
                                    "read default output").scalar(AudioObjectID.self),
            systemOutput: Property(system, kAudioHardwarePropertyDefaultSystemOutputDevice,
                                   "read system output").scalar(AudioObjectID.self)
        )
    }

    func create(uid: String, first: Endpoint, second: Endpoint) throws -> UInt32 {
        guard first.uid != second.uid, first.inputChannels == 1, second.inputChannels == 1 else {
            throw Failure(operation: "validate aggregate inputs", status: kAudioHardwareIllegalOperationError)
        }
        let description: [String: Any] = [
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceNameKey: "Intercom Lab Private Input",
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceMainSubDeviceKey: second.uid,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: second.uid, kAudioSubDeviceInputChannelsKey: 1,
                 kAudioSubDeviceOutputChannelsKey: 0, kAudioSubDeviceDriftCompensationKey: 0] as [String: Any],
                [kAudioSubDeviceUIDKey: first.uid, kAudioSubDeviceInputChannelsKey: 1,
                 kAudioSubDeviceOutputChannelsKey: 0, kAudioSubDeviceDriftCompensationKey: 1] as [String: Any]
            ]
        ]
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &deviceID)
        guard status == noErr else { throw Failure(operation: "create aggregate", status: status) }
        ownedDevices.insert(deviceID)
        return deviceID
    }

    func layout(deviceID: UInt32) throws -> AggregateLayout {
        let full = try Property(deviceID, kAudioAggregateDevicePropertyFullSubDeviceList,
                                "read ordered subdevices").strings()
        let active = try Property(deviceID, kAudioAggregateDevicePropertyActiveSubDeviceList,
                                  "read active subdevices").ids()
        let activeUIDs = try active.map { id in
            try Property(id, kAudioDevicePropertyDeviceUID, "read active subdevice UID").string()
        }
        guard full.count == 2, Set(full).count == 2, activeUIDs.count == 2, Set(activeUIDs) == Set(full) else {
            throw Failure(operation: "match active subdevices", status: kAudioHardwareIllegalOperationError)
        }
        let hardware = try devices()
        // Active device IDs can be physical devices, not AudioSubDevice objects supporting 'drft'.
        let entries = try Property(deviceID, kAudioAggregateDevicePropertyComposition,
                                   "read aggregate composition").composition()
        let drift = try Self.driftSettings(entries, order: full)
        var channels: [Int] = []
        var rates: [Double] = []
        for uid in full {
            var matches = hardware.lazy.filter { $0.uid == uid }.makeIterator()
            guard let physical = matches.next(), matches.next() == nil else {
                throw Failure(operation: "resolve subdevice", status: kAudioHardwareBadObjectError)
            }
            channels.append(try Property(physical.id, kAudioDevicePropertyStreamConfiguration,
                                         "read input channels", scope: kAudioDevicePropertyScopeInput).channels())
            rates.append(try Property(physical.id, kAudioDevicePropertyNominalSampleRate,
                                      "read input nominal rate").scalar(Float64.self))
        }
        let aggregateChannels = try Property(deviceID, kAudioDevicePropertyStreamConfiguration,
                                             "read aggregate input channels",
                                             scope: kAudioDevicePropertyScopeInput).channels()
        guard channels == [1, 1], aggregateChannels == 2 else {
            throw Failure(operation: "validate aggregate input channels", status: kAudioHardwareIllegalOperationError)
        }
        return try AggregateLayout(
            deviceID: deviceID, activeUIDs: full,
            mainUID: Property(deviceID, kAudioAggregateDevicePropertyMainSubDevice,
                              "read aggregate main subdevice").string(),
            driftCompensation: drift, inputChannels: channels, inputRates: rates,
            nominalRate: Property(deviceID, kAudioDevicePropertyNominalSampleRate,
                                  "read aggregate nominal rate").scalar(Float64.self)
        )
    }

    static func driftSettings(_ entries: [[String: Any]], order: [String]) throws -> [Bool?] {
        let uids = entries.compactMap { $0[kAudioSubDeviceUIDKey] as? String }
        guard entries.count == order.count, Set(uids) == Set(order) else {
            throw AggregateIssue("Aggregate composition differs from the active devices")
        }
        return try order.map { uid in
            guard let index = uids.firstIndex(of: uid) else { throw AggregateIssue("Missing subdevice") }
            guard let setting = entries[index][kAudioSubDeviceDriftCompensationKey] else { return nil }
            guard let value = setting as? NSNumber else { throw AggregateIssue("Invalid drift setting") }
            return value.boolValue
        }
    }

    func destroy(deviceID: UInt32) throws {
        guard ownedDevices.contains(deviceID) else {
            throw Failure(operation: "destroy unowned aggregate", status: kAudioHardwareIllegalOperationError)
        }
        let status = AudioHardwareDestroyAggregateDevice(deviceID)
        guard status == noErr else { throw Failure(operation: "destroy aggregate", status: status) }
        ownedDevices.remove(deviceID)
    }
}
