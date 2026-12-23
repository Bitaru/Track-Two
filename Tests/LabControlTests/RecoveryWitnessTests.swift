import AppKit
import CoreAudio
import Foundation
import Testing

@testable import LabControl

@Test func t40PhysicalPowerOrderingAndUnrelatedNotifications() {
    let center = NotificationCenter()
    let power = RecoveryPower(center: center)
    center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    #expect(power.state == .awake)
    center.post(name: NSWorkspace.willSleepNotification, object: nil)
    #expect(power.state == .sleeping)
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(power.state == .woke)
    center.post(name: NSWorkspace.willSleepNotification, object: nil)
    #expect(power.state == .invalid)
}

@Test func t40PhysicalPowerRejectsOutOfOrderAndDuplicateEvents() {
    for name in [NSWorkspace.didWakeNotification, NSWorkspace.willSleepNotification] {
        let center = NotificationCenter()
        let power = RecoveryPower(center: center)
        center.post(name: name, object: nil)
        if name == NSWorkspace.willSleepNotification { center.post(name: name, object: nil) }
        #expect(power.state == .invalid)
    }
}

@Test func t40PhysicalPowerCloseAndDeinitRemoveObservers() {
    let center = NotificationCenter()
    var power: RecoveryPower? = RecoveryPower(center: center)
    weak let weakPower = power
    power?.close()
    power?.close()
    center.post(name: NSWorkspace.willSleepNotification, object: nil)
    #expect(power?.state == .awake)
    power = nil
    #expect(weakPower == nil)
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
}

final class RecoveryRouteFixture {
    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    var devices: [Endpoint]
    var defaults = AudioDefaults(input: 90, output: 91, systemOutput: 92)
    var rate = 24_000.0
    var observations = 0
    var staleAt: Int?
    var busy = false
    var failInventory = false

    init() {
        devices = (0..<4).map { index in
            Endpoint(
                uid: "uid\(index)", deviceID: UInt32(index + 10), name: "device",
                transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
        }
    }

    var endpoints: [String: Endpoint] { Dictionary(uniqueKeysWithValues: zip(roles, devices)) }

    func make() throws -> RecoveryRoutes {
        try RecoveryRoutes(
            endpoints: endpoints,
            inventory: {
                if self.failInventory { throw SilentRoutes.Blocked.deviceChanged }
                return self.devices
            }, defaults: { self.defaults },
            observe: { endpoint, input in
                self.observations += 1
                return SilentRoutes.Observation(
                    uid: self.observations == self.staleAt ? "stale" : endpoint.uid, alive: true,
                    transport: endpoint.transport, rate: self.rate, channels: input ? 1 : 2, busy: self.busy)
            })
    }
}
@Test func t40PhysicalInitialApprovalIsRequired() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.approveFirst = false
    let result = try fixture.run()
    #expect(result.finding == .notReady)
    #expect(!result.armed)
    #expect(fixture.generations == 0)
}
@Test func t40PhysicalRoutesClassifyMissingAndFailures() throws {
    let fixture = RecoveryRouteFixture()
    let routes = try fixture.make()
    let original = fixture.devices
    fixture.devices = [original[1], original[3]]
    #expect(try routes.sample() == .missingA)
    fixture.busy = true
    #expect(try routes.sample() == .missingA)
    fixture.devices = original
    #expect(try routes.sample() == .busy)
    fixture.busy = false
    fixture.devices = [original[1], original[2], original[3]]
    #expect(try routes.sample() == .partial)
    fixture.devices = [original[0], original[2], original[3]]
    #expect(try routes.sample() == .missingOther)
    fixture.failInventory = true
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample() }
    fixture.failInventory = false
    fixture.devices = original + [original[0]]
    #expect(throws: SilentRoutes.Blocked.selection) { try routes.sample() }
    fixture.devices = original
    fixture.defaults = AudioDefaults(input: 99, output: 91, systemOutput: 92)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.sample() }
}
@Test func t40PhysicalLossProviderNeverReadsDefaults() throws {
    let fixture = RecoveryRouteFixture()
    let original = fixture.devices
    var failDefaults = false
    var reads = 0
    var invalidB = false
    let routes = try RecoveryRoutes(
        endpoints: fixture.endpoints, inventory: { fixture.devices },
        defaults: {
            reads += 1
            if failDefaults { throw SilentRoutes.Blocked.defaultsChanged }
            return fixture.defaults
        },
        observe: { endpoint, input in
            SilentRoutes.Observation(
                uid: invalidB ? "wrong" : endpoint.uid, alive: true, transport: endpoint.transport,
                rate: 24_000, channels: input ? 1 : 2, busy: true)
        })
    failDefaults = true
    fixture.devices = [original[1], original[3]]
    #expect(try routes.sample(.loss) == .missingA)
    #expect(reads == 1)
    invalidB = true
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample(.loss) }
    invalidB = false
    fixture.devices = [original[1], original[2], original[3]]
    #expect(try routes.sample(.loss) == .partial)
    fixture.devices = [original[1]]
    #expect(try routes.sample(.loss) == .missingOther)
    fixture.devices = original
    #expect(try routes.sample(.loss) == .busy)
    #expect(reads == 1)
}
@Test func t40PhysicalDefaultsAloneNeverProveLoss() throws {
    let fixture = RecoveryRouteFixture()
    let routes = try fixture.make()
    fixture.defaults = AudioDefaults(input: 0, output: 99, systemOutput: 0)
    guard case .idle = try routes.sample(.loss) else {
        Issue.record("Expected A and B to remain present")
        return
    }
    #expect(throws: RecoveryDefaultsError.self) { try routes.sample() }
}
@Test func t40PhysicalLossProviderRejectsHardReadErrors() throws {
    let fixture = RecoveryRouteFixture()
    let original = fixture.devices
    let routes = try RecoveryRoutes(
        endpoints: fixture.endpoints,
        inventory: {
            if fixture.failInventory { throw SilentRoutes.Blocked.deviceChanged }
            return fixture.devices
        }, defaults: { fixture.defaults },
        observe: { _, _ in throw RecoveryReadFailure(status: -99, selector: 123) })
    fixture.devices = [original[1], original[3]]
    #expect(throws: RecoveryReadFailure.self) { try routes.sample(.loss) }
    fixture.failInventory = true
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample(.loss) }
}
@Test func t40PhysicalRoutesCheckDefaultsAndBWhenAIsMissing() throws {
    let fixture = RecoveryRouteFixture()
    let original = fixture.devices
    var changeDefaults = false
    var invalidB = false
    var deadB = false
    var busyB = false
    let routes = try RecoveryRoutes(
        endpoints: fixture.endpoints,
        inventory: {
            if changeDefaults {
                fixture.defaults = AudioDefaults(input: 99, output: 91, systemOutput: 92)
            }
            return fixture.devices
        },
        defaults: { fixture.defaults },
        observe: { endpoint, input in
            SilentRoutes.Observation(
                uid: invalidB ? "wrong" : endpoint.uid, alive: !deadB || input,
                transport: endpoint.transport, rate: 24_000, channels: input ? 1 : 2, busy: busyB)
        })
    fixture.devices = [original[1], original[3]]
    invalidB = true
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample() }
    invalidB = false
    deadB = true
    busyB = true
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample() }
    deadB = false
    busyB = false
    changeDefaults = true
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.sample() }
}
@Test func t40PhysicalRoutesMapFreshReadFailuresToRoles() throws {
    let fixture = RecoveryRouteFixture()
    let routes = try RecoveryRoutes(
        endpoints: fixture.endpoints, inventory: { fixture.devices }, defaults: { fixture.defaults },
        observe: { endpoint, _ in
            var failure = RecoveryReadFailure(status: kAudioHardwareBadObjectError, selector: 123)
            failure.deviceID = endpoint.deviceID
            throw failure
        })
    let original = fixture.devices
    fixture.devices[1] = Endpoint(
        uid: original[1].uid, deviceID: 100, name: original[1].name, transport: original[1].transport,
        inputChannels: original[1].inputChannels, outputChannels: original[1].outputChannels)
    fixture.devices.removeAll { $0.uid == original[0].uid || $0.uid == original[2].uid }
    do {
        _ = try routes.sample()
        Issue.record("Expected read failure")
    } catch let failure as RecoveryReadFailure {
        #expect(failure.role == "bInput")
        #expect(failure.selector == 123)
    }
}
func t40PhysicalDefaults(slot: Int, value: UInt32) -> AudioDefaults {
    AudioDefaults(
        input: slot == 0 ? value : 90,
        output: slot == 1 ? value : 91,
        systemOutput: slot == 2 ? value : 92)
}
@Test func t40PhysicalDefaultsGuardChecksEverySlotAndRead() throws {
    for slot in 0..<3 {
        let fixture = RecoveryRouteFixture()
        #expect(throws: RecoveryDefaultsError.self) {
            try RecoveryRoutes(
                endpoints: fixture.endpoints, inventory: { fixture.devices },
                defaults: { t40PhysicalDefaults(slot: slot, value: 0) })
        }
        for read in 1...5 {
            for value in [UInt32(0), UInt32(99)] {
                var count = 0
                let routes = try RecoveryRoutes(
                    endpoints: fixture.endpoints, inventory: { fixture.devices },
                    defaults: {
                        defer { count += 1 }
                        return count == read ? t40PhysicalDefaults(slot: slot, value: value) : fixture.defaults
                    },
                    observe: { endpoint, input in
                        SilentRoutes.Observation(
                            uid: endpoint.uid, alive: true, transport: endpoint.transport,
                            rate: 24_000, channels: input ? 1 : 2, busy: false)
                    })
                if value == 0 {
                    #expect(throws: RecoveryDefaultsError.self) { try routes.sample() }
                } else {
                    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.sample() }
                }
            }
        }
    }
}

@Test func t40PhysicalDefaultsChurnDoesNotHideBFaults() throws {
    for missing in [true, false] {
        let fixture = RecoveryRouteFixture()
        let original = fixture.devices
        let routes = try RecoveryRoutes(
            endpoints: fixture.endpoints, inventory: { fixture.devices },
            defaults: { fixture.defaults },
            observe: { endpoint, input in
                SilentRoutes.Observation(
                    uid: endpoint.uid, alive: endpoint.uid != original[3].uid,
                    transport: endpoint.transport, rate: 24_000, channels: input ? 1 : 2, busy: false)
            })
        fixture.defaults = t40PhysicalDefaults(slot: 0, value: 0)
        fixture.devices = missing ? [original[1]] : [original[1], original[3]]
        if missing {
            #expect(try routes.sample() == .missingOther)
        } else {
            #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample() }
        }
    }
}

@Test func t40PhysicalMissingBPrecedesTrailingDefaultReadFailure() throws {
    for missingIndex in [1, 3] {
        let fixture = RecoveryRouteFixture()
        var reads = 0
        let routes = try RecoveryRoutes(
            endpoints: fixture.endpoints, inventory: { fixture.devices },
            defaults: {
                defer { reads += 1 }
                if reads == 2 {
                    var failure = RecoveryReadFailure(status: kAudioHardwareBadObjectError, selector: 123)
                    failure.deviceID = 1
                    throw failure
                }
                return fixture.defaults
            })
        fixture.devices.remove(at: missingIndex)
        #expect(try routes.sample() == .missingOther)
        #expect(reads == 2)
    }
}

@Test func t40PhysicalCheckedDefaultsKeepInitialBaseline() throws {
    let fixture = RecoveryRouteFixture()
    let routes = try fixture.make()
    let baseline = fixture.defaults
    #expect(try routes.checkedDefaults() == baseline)
    for slot in 0..<3 {
        for value in [UInt32(0), UInt32(99)] {
            fixture.defaults = t40PhysicalDefaults(slot: slot, value: value)
            #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.checkedDefaults() }
        }
    }
    fixture.defaults = baseline
    #expect(try routes.checkedDefaults() == baseline)
}

@Test func t40PhysicalDefaultsChurnPreservesFirstHardFailure() throws {
    let fixture = RecoveryRouteFixture()
    var count = 0
    let routes = try RecoveryRoutes(
        endpoints: fixture.endpoints,
        inventory: { throw SilentRoutes.Blocked.selection },
        defaults: {
            defer { count += 1 }
            if count > 1 { throw SilentRoutes.Blocked.deviceChanged }
            return count == 0 ? fixture.defaults : t40PhysicalDefaults(slot: 1, value: 0)
        })
    #expect(throws: SilentRoutes.Blocked.selection) { try routes.sample() }
    #expect(count == 2)
}

@Test func t40PhysicalRoutesRereadAndRefreshBindings() throws {
    let fixture = RecoveryRouteFixture()
    let routes = try fixture.make()
    guard case .idle(let first) = try routes.sample() else {
        Issue.record("Expected idle")
        return
    }
    fixture.busy = true
    #expect(try routes.sample() == .busy)
    fixture.busy = false
    fixture.staleAt = fixture.observations + 3
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample() }
    fixture.staleAt = nil
    guard case .idle(let same) = try routes.sample() else {
        Issue.record("Expected idle")
        return
    }
    #expect(first == same)
    let old = fixture.devices[0]
    fixture.devices[0] = Endpoint(
        uid: old.uid, deviceID: 100, name: "renamed", transport: old.transport,
        inputChannels: old.inputChannels, outputChannels: old.outputChannels)
    guard case .idle(let changed) = try routes.sample() else {
        Issue.record("Expected idle")
        return
    }
    #expect(first != changed && changed.deviceIDs[0] == 100)
    fixture.rate = 48_000
    guard case .idle(let newRate) = try routes.sample() else {
        Issue.record("Expected idle")
        return
    }
    #expect(changed != newRate)
}
