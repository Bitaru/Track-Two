import CoreAudio
import Testing

@testable import LabControl

private final class StartupRecoveryFixture {
    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    let original: [Endpoint]
    var devices: [Endpoint]
    var value = AudioDefaults(input: 11, output: 13, systemOutput: 90)
    var time = 0.0
    var failInventory = false
    var failDefaults = false
    let probe = StartupRouteProbe(isBuiltIn: { $0 == 90 }, profile: { _ in .unknown })

    init() {
        let endpoints = (0..<4).map { index in
            Endpoint(
                uid: "startup\(index)", deviceID: UInt32(10 + index), name: "startup",
                transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
        }
        original = endpoints
        devices = endpoints
    }

    var endpoints: [String: Endpoint] { Dictionary(uniqueKeysWithValues: zip(roles, original)) }

    func recovery() throws -> RecoveryRoutes {
        try RecoveryRoutes(
            endpoints: endpoints, inventory: {
                if self.failInventory { throw SilentRoutes.Blocked.deviceChanged }
                return self.devices
            }, defaults: {
                if self.failDefaults { throw RecoveryDefaultsError.unavailable }
                return self.value
            }, observe: { endpoint, input in
                SilentRoutes.Observation(
                    uid: endpoint.uid, alive: true, transport: endpoint.transport,
                    rate: 44_100, channels: input ? 1 : 2, busy: false)
            })
    }

    func align(_ routes: SilentRoutes) throws {
        routes.beginBridgeDefaults(now: { self.time }, event: { _ in }, recovery: true)
        value = .init(input: value.input, output: value.output, systemOutput: value.output)
        for instant in [0.0, 0.25, 0.5] {
            time = instant
            _ = try routes.inspect(aInput: false, bInput: true, aOutput: false, bOutput: false)
        }
        try routes.finishBridgeDefaults()
    }

    func remap() {
        devices = original.enumerated().map { index, endpoint in
            Endpoint(
                uid: endpoint.uid, deviceID: UInt32(20 + index), name: endpoint.name,
                transport: endpoint.transport, inputChannels: endpoint.inputChannels,
                outputChannels: endpoint.outputChannels)
        }
    }
}

@Test func t40StartupRecoveryRejectsConstructionDriftAndReadFailures() throws {
    let fixture = StartupRecoveryFixture()
    let recovery = try fixture.recovery()
    fixture.value = .init(input: 11, output: 13, systemOutput: 13)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
        try recovery.initialTransportRoutes(endpoints: fixture.endpoints, probe: fixture.probe)
    }
    fixture.value = .init(input: 11, output: 13, systemOutput: 90)
    fixture.failInventory = true
    #expect(throws: (any Error).self) {
        try recovery.initialTransportRoutes(endpoints: fixture.endpoints, probe: fixture.probe)
    }
    fixture.failInventory = false
    fixture.failDefaults = true
    #expect(throws: (any Error).self) {
        try recovery.initialTransportRoutes(endpoints: fixture.endpoints, probe: fixture.probe)
    }
}

@Test func t40StartupRecoveryPinsAlignmentAcrossWakeAndVerification() throws {
    let fixture = StartupRecoveryFixture()
    let recovery = try fixture.recovery()
    guard case .idle = try recovery.sample() else { Issue.record("Expected initial routes"); return }
    let routes = try recovery.initialTransportRoutes(endpoints: fixture.endpoints, probe: fixture.probe)
    try fixture.align(routes)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try recovery.checkedDefaults() }
    guard case .idle = try recovery.sample() else { Issue.record("Expected aligned routes"); return }
    fixture.remap()
    fixture.value = .init(input: 21, output: 23, systemOutput: 23)
    guard case .idle(let binding) = try recovery.sample(.woken) else {
        Issue.record("Expected remapped routes")
        return
    }
    #expect(!binding.switchedToB)
    let reader = try recovery.transportDefaults(for: binding, wake: true)
    #expect(try reader() == fixture.value)
    fixture.value = .init(input: 21, output: 23, systemOutput: 22)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try reader() }
    #expect(throws: RecoveryDefaultsMismatch.self) { try recovery.sample(.woken) }
    #expect(throws: RecoveryDefaultsMismatch.self) { try recovery.sample(.reconnected) }
}

@Test func t40StartupRecoveryCommitRejectsDriftAndForgedTuple() throws {
    let fixture = StartupRecoveryFixture()
    let recovery = try fixture.recovery()
    let routes = try recovery.initialTransportRoutes(endpoints: fixture.endpoints, probe: fixture.probe)
    let aligned = AudioDefaults(input: 11, output: 13, systemOutput: 13)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.validateAlignment?(aligned) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.commitAlignment?(aligned) }
    fixture.value = aligned
    let forged = AudioDefaults(input: 10, output: 13, systemOutput: 13)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.validateAlignment?(forged) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.commitAlignment?(forged) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.commitAlignment?(aligned) }
    try routes.validateAlignment?(aligned)
    try routes.commitAlignment?(aligned)
    fixture.value = .init(input: 11, output: 13, systemOutput: 90)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try recovery.sample() }
}

@Test func t40StartupRecoveryAlignmentDoesNotEarnWakeSwitch() throws {
    let fixture = StartupRecoveryFixture()
    fixture.value = .init(input: 10, output: 12, systemOutput: 90)
    let recovery = try fixture.recovery()
    guard case .idle = try recovery.sample() else { Issue.record("Expected initial routes"); return }
    let routes = try recovery.initialTransportRoutes(endpoints: fixture.endpoints, probe: fixture.probe)
    try fixture.align(routes)
    fixture.remap()
    fixture.value = .init(input: 21, output: 23, systemOutput: 23)
    #expect(throws: RecoveryDefaultsMismatch.self) { try recovery.sample(.woken) }
}

@Test func t40StartupRecoveryExternalAndMixedDefaultsRemainStrictOnWake() throws {
    for initial in [
        AudioDefaults(input: 90, output: 13, systemOutput: 91),
        AudioDefaults(input: 10, output: 13, systemOutput: 12)
    ] {
        let fixture = StartupRecoveryFixture()
        fixture.value = initial
        let recovery = try fixture.recovery()
        guard case .idle = try recovery.sample() else { Issue.record("Expected initial routes"); return }
        fixture.remap()
        fixture.value = .init(input: 21, output: 23, systemOutput: 23)
        #expect(throws: RecoveryDefaultsMismatch.self) { try recovery.sample(.woken) }
    }
}
