import CoreAudio
import Testing

@testable import LabControl

private final class WakeIdentityFixture {
    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    let original: [Endpoint]
    var devices: [Endpoint]
    var defaults = AudioDefaults(input: 10, output: 13, systemOutput: 12)
    var failRead = false
    var defaultReads: [AudioDefaults] = []

    init() {
        let values = (0..<4).map { index in
            Endpoint(
                uid: "wake\(index)", deviceID: UInt32(10 + index), name: "wake",
                transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
        }
        original = values
        devices = values
    }

    func routes() throws -> RecoveryRoutes {
        try RecoveryRoutes(
            endpoints: Dictionary(uniqueKeysWithValues: zip(roles, original)),
            inventory: {
                if self.failRead { throw SilentRoutes.Blocked.deviceChanged }
                return self.devices
            },
            defaults: {
                self.defaultReads.isEmpty ? self.defaults : self.defaultReads.removeFirst()
            },
            observe: { endpoint, input in
                SilentRoutes.Observation(
                    uid: endpoint.uid, alive: true, transport: endpoint.transport,
                    rate: 44_100, channels: input ? 1 : 2, busy: false)
            })
    }

    func remap(_ index: Int, id: UInt32, uid: String? = nil, input: Int? = nil, output: Int? = nil) {
        let old = original[index]
        devices[index] = Endpoint(
            uid: uid ?? old.uid, deviceID: id, name: old.name, transport: old.transport,
            inputChannels: input ?? old.inputChannels, outputChannels: output ?? old.outputChannels)
    }
}

@Test func t40PhysicalWakeCompleteSwitchAndPinnedReader() throws {
    let fixture = WakeIdentityFixture()
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 12)
    let routes = try fixture.routes()
    guard case .idle = try routes.sample(.strict) else {
        Issue.record("Expected initial binding")
        return
    }
    for (index, id) in [UInt32(11), 10, 23, 24].enumerated() { fixture.remap(index, id: id) }
    fixture.defaults = .init(input: 10, output: 24, systemOutput: 24)
    guard case .idle(let binding) = try routes.sample(.woken) else {
        Issue.record("Expected complete switched binding")
        return
    }
    #expect(binding.switchedToB)
    #expect(binding.deviceIDs == [11, 10, 23, 24])
    let pinned = try routes.transportDefaults(for: binding, wake: true)
    #expect(try pinned() == fixture.defaults)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.sample(.strict) }
    fixture.remap(1, id: 25)
    #expect(throws: SilentRoutes.Blocked.deviceChanged) {
        try routes.transportDefaults(for: binding, wake: true)
    }
    fixture.remap(1, id: 10)
    fixture.defaults = .init(input: 11, output: 23, systemOutput: 23)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try pinned() }
    guard case .idle(let reverted) = try routes.sample(.woken) else {
        Issue.record("Expected original roles after reverting")
        return
    }
    #expect(!reverted.switchedToB)
    #expect(reverted != binding)
}

@Test func t40PhysicalWakeSwitchRejectsDisallowedOrigins() throws {
    let allA = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    let allB = AudioDefaults(input: 11, output: 13, systemOutput: 13)
    for initial in [
        allB, AudioDefaults(input: 10, output: 13, systemOutput: 12),
        AudioDefaults(input: 90, output: 12, systemOutput: 12)
    ] {
        let fixture = WakeIdentityFixture()
        fixture.defaults = initial
        let routes = try fixture.routes()
        guard case .idle = try routes.sample(.strict) else {
            Issue.record("Expected initial binding")
            return
        }
        fixture.defaults = initial == allB ? allA : allB
        #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
        let formats = SilentRoutes.Snapshot(
            aInput: .init(rate: 44_100, channels: 1), bInput: .init(rate: 44_100, channels: 1),
            aOutput: .init(rate: 44_100, channels: 2), bOutput: .init(rate: 44_100, channels: 2))
        let forged = RecoveryBinding(
            endpoints: Dictionary(uniqueKeysWithValues: zip(fixture.roles, fixture.devices)),
            formats: formats, defaults: fixture.defaults)
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
            try routes.transportDefaults(for: forged, wake: true)
        }
    }
}

@Test func t40PhysicalWakeSwitchRejectsPartialAndStaleDefaults() throws {
    let allA = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    let allB = AudioDefaults(input: 11, output: 13, systemOutput: 13)
    let fixture = WakeIdentityFixture()
    fixture.defaults = allA
    let routes = try fixture.routes()
    guard case .idle = try routes.sample(.strict) else {
        Issue.record("Expected initial binding")
        return
    }
    for (index, id) in [UInt32(20), 21, 22, 23].enumerated() { fixture.remap(index, id: id) }
    for wrong in [
        AudioDefaults(input: 21, output: 23, systemOutput: 22),
        AudioDefaults(input: 20, output: 23, systemOutput: 23),
        AudioDefaults(input: 21, output: 22, systemOutput: 23),
        allB, allA,
        AudioDefaults(input: 0, output: 23, systemOutput: 23)
    ] {
        fixture.defaults = wrong
        #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    }
    fixture.defaults = .init(input: 21, output: 23, systemOutput: 23)
    fixture.remap(0, id: 20, uid: "substitute")
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    fixture.remap(0, id: 20)
    guard case .idle(let approved) = try routes.sample(.woken) else {
        Issue.record("Expected complete switched binding")
        return
    }
    fixture.remap(3, id: 23, uid: "substitute")
    #expect(throws: SilentRoutes.Blocked.deviceChanged) {
        try routes.transportDefaults(for: approved, wake: true)
    }
    #expect(try routes.sample(.woken) == .missingOther)
}

@Test func t40PhysicalWakeReusedNumbersAreNotSwitchEvidence() throws {
    let fixture = WakeIdentityFixture()
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 12)
    let routes = try fixture.routes()
    guard case .idle = try routes.sample(.strict) else {
        Issue.record("Expected initial binding")
        return
    }
    for (index, id) in [UInt32(11), 10, 13, 12].enumerated() { fixture.remap(index, id: id) }
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    fixture.defaults = .init(input: 11, output: 13, systemOutput: 13)
    guard case .idle(let binding) = try routes.sample(.woken) else {
        Issue.record("Expected remapped original roles")
        return
    }
    #expect(!binding.switchedToB)
}

@Test func t40PhysicalWakeRejectsSwitchWhenInitialNumbersBelongToB() throws {
    let fixture = WakeIdentityFixture()
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 12)
    let routes = try fixture.routes()
    for (index, id) in [UInt32(11), 10, 13, 12].enumerated() { fixture.remap(index, id: id) }
    guard case .idle(let initial) = try routes.sample(.strict) else {
        Issue.record("Expected strict startup with remapped identities")
        return
    }
    fixture.remap(1, id: 20)
    fixture.remap(3, id: 22)
    fixture.defaults = .init(input: 20, output: 22, systemOutput: 22)
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    let forged = RecoveryBinding(
        endpoints: Dictionary(uniqueKeysWithValues: zip(fixture.roles, fixture.devices)),
        formats: initial.formats, defaults: fixture.defaults)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
        try routes.transportDefaults(for: forged, wake: true)
    }
    fixture.defaults = .init(input: 11, output: 13, systemOutput: 13)
    guard case .idle(let binding) = try routes.sample(.woken) else {
        Issue.record("Expected ordinary remapped wake")
        return
    }
    #expect(!binding.switchedToB)
    let pinned = try routes.transportDefaults(for: binding, wake: true)
    #expect(try pinned() == fixture.defaults)
}

@Test func t40PhysicalWakeTransientDefaultsCannotQualifySwitch() throws {
    let fixture = WakeIdentityFixture()
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 12)
    let routes = try fixture.routes()
    guard case .idle = try routes.sample(.strict) else {
        Issue.record("Expected initial binding")
        return
    }
    let switched = AudioDefaults(input: 11, output: 13, systemOutput: 13)
    let mixed = AudioDefaults(input: 11, output: 13, systemOutput: 12)
    fixture.defaults = switched
    fixture.defaultReads = [switched, mixed]
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    fixture.defaultReads = [switched, .init(input: 0, output: 13, systemOutput: 13)]
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    guard case .idle(let binding) = try routes.sample(.woken) else {
        Issue.record("Expected switch after coherent reads")
        return
    }
    #expect(binding.switchedToB)
    fixture.defaults = mixed
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
        try routes.transportDefaults(for: binding, wake: true)
    }
}

@Test func t40PhysicalWakeSwitchEvidenceAndRecheck() throws {
    for fault in ["", "revertAfterReady", "mixed", "churning"] {
        let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
        fixture.stagedWake = true
        fixture.wakeDefaultSwitch = true
        fixture.fault = fault
        let measurement = try fixture.run()
        let events = fixture.events
        let switches = events.indices.filter { events[$0] == "recoveryDefaults:acceptedAtoB" }
        if fault == "mixed" || fault == "churning" {
            #expect(switches.isEmpty)
            #expect(fixture.generations == 1)
        } else {
            let switchIndex = try #require(switches.first)
            let ready = try #require(events.firstIndex(of: "recoveryStage:verificationReady"))
            #expect(switches.count == 1 && switchIndex < ready)
            if fault.isEmpty {
                #expect(measurement.finding == .restored)
                #expect(!events[(switchIndex + 1)...].contains("recoveryDefaults:accepted"))
            } else {
                #expect(measurement.finding != .restored)
                #expect(fixture.generations == 1)
            }
        }
    }
}

@Test func t40PhysicalWakeMissingAndPartialBTimeOut() throws {
    for fault in ["noReturn", "partialReturn", "fallback"] {
        let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
        fixture.stagedWake = true
        fixture.fault = fault
        let result = try fixture.run()
        #expect(result.finding == .unavailable)
        #expect(fixture.generations == 1)
    }
}

@Test func t40PhysicalWakeRemapsOnlyOriginalDefaultRoles() throws {
    let fixture = WakeIdentityFixture()
    let routes = try fixture.routes()
    // Each role can reuse another role's old number; identity, not number, controls the default.
    for (index, id) in [UInt32(11), 10, 13, 12].enumerated() { fixture.remap(index, id: id) }
    fixture.defaults = .init(input: 11, output: 12, systemOutput: 13)
    guard case .idle(let binding) = try routes.sample(.woken) else {
        Issue.record("Expected original identities to return")
        return
    }
    #expect(binding.deviceIDs == [11, 10, 13, 12])
    let pinned = try routes.transportDefaults(for: binding, wake: true)
    #expect(try pinned() == fixture.defaults)
    for wrong in [
        AudioDefaults(input: 10, output: 12, systemOutput: 13),
        AudioDefaults(input: 11, output: 13, systemOutput: 13),
        AudioDefaults(input: 11, output: 12, systemOutput: 12),
        AudioDefaults(input: 13, output: 12, systemOutput: 13)
    ] {
        fixture.defaults = wrong
        #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try pinned() }
    }
}

@Test func t40PhysicalWakeRejectsSubstitutionAndWrongDirection() throws {
    let fixture = WakeIdentityFixture()
    let routes = try fixture.routes()
    fixture.remap(0, id: 100, uid: "substitute")
    do {
        _ = try routes.sample(.woken)
        Issue.record("Expected missing original identity to be rejected")
    } catch let mismatch as RecoveryDefaultsMismatch {
        #expect(mismatch.presence == .partial)
    }
    fixture.remap(0, id: 100, input: 0, output: 2)
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample(.woken) }
    fixture.failRead = true
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample(.woken) }
}

@Test func t40PhysicalWakeUnrelatedDefaultsStayFixedAndCannotCollide() throws {
    let fixture = WakeIdentityFixture()
    fixture.defaults = .init(input: 90, output: 91, systemOutput: 92)
    let routes = try fixture.routes()
    fixture.remap(0, id: 100)
    guard case .idle = try routes.sample(.woken) else {
        Issue.record("Expected unchanged unrelated defaults")
        return
    }
    fixture.defaults = .init(input: 93, output: 91, systemOutput: 92)
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    fixture.defaults = .init(input: 90, output: 91, systemOutput: 92)
    fixture.remap(0, id: 90)
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
}

@Test func t40PhysicalWakeTupleChangesResetStabilityAndPinning() throws {
    let fixture = WakeIdentityFixture()
    let routes = try fixture.routes()
    fixture.remap(0, id: 100)
    fixture.defaults = .init(input: 100, output: 13, systemOutput: 12)
    let first = try routes.sample(.woken)
    guard case .idle(let approved) = first else {
        Issue.record("Expected initial returned tuple")
        return
    }
    var stable: RecoveryBinding?
    var since = 0.0
    #expect(RecoveryRoutes.stableBinding(first, stable: &stable, since: &since, now: 3) == nil)
    fixture.remap(0, id: 101)
    fixture.defaults = .init(input: 101, output: 13, systemOutput: 12)
    let changed = try routes.sample(.woken)
    #expect(RecoveryRoutes.stableBinding(changed, stable: &stable, since: &since, now: 3.5) == nil)
    #expect(RecoveryRoutes.stableBinding(changed, stable: &stable, since: &since, now: 4) != nil)
    #expect(throws: SilentRoutes.Blocked.deviceChanged) {
        try routes.transportDefaults(for: approved, wake: true)
    }
    guard case .idle(let fresh) = changed else {
        Issue.record("Expected changed tuple")
        return
    }
    let pinned = try routes.transportDefaults(for: fresh, wake: true)
    fixture.defaults = .init(input: 100, output: 13, systemOutput: 12)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try pinned() }
}

@Test func t40PhysicalWakeFreshApprovalPinsDefaults() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.stagedWake = true
    fixture.fault = "defaultChange"
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange)
    #expect(fixture.generations == 1)
}

@Test func t40PhysicalWakeRehearsalExercisesRoutes() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.stagedWake = true
    let measurement = try fixture.run()
    #expect(measurement.finding == .restored)
    #expect(fixture.wakeMissingB)
    #expect(fixture.wakePartialB)
    #expect(fixture.wakeStages == ["missing", "partial", "full"])
    #expect(fixture.generations == 2)
    let events = fixture.events
    let waiting = try #require(events.firstIndex(of: "recoveryStage:waitingForIdle"))
    let missing = try #require(events[waiting...].firstIndex(of: "recoveryPresence:missingOther"))
    let idle = try #require(events[missing...].firstIndex(of: "recoveryPresence:idle"))
    let ready = try #require(events[idle...].firstIndex(of: "recoveryStage:verificationReady"))
    #expect(waiting < missing && missing < idle && idle < ready)
    #expect(fixture.matched)
    #expect(try RecoveryRehearsal.run(scenario: .sleepWake).matchedExpectation)
}
