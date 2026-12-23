import CoreAudio
import Testing

@testable import LabControl

private final class WakeAlignmentFixture {
    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    let endpoints: [String: Endpoint]
    var devices: [Endpoint]
    var value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    var alertUID: String? = "built-in"
    var time = 0.0
    var events: [String] = []

    init() {
        let values = (0..<4).map { index in
            Endpoint(
                uid: "alignment\(index)", deviceID: UInt32(10 + index), name: "alignment",
                transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
        }
        devices = values
        endpoints = Dictionary(uniqueKeysWithValues: zip(roles, values))
    }

    func observation(_ endpoint: Endpoint, _ input: Bool) -> SilentRoutes.Observation {
        .init(uid: endpoint.uid, alive: true, transport: endpoint.transport,
              rate: 44_100, channels: input ? 1 : 2, busy: false)
    }

    func prepare() throws -> (RecoveryRoutes, RecoveryBinding) {
        let routes = try RecoveryRoutes(
            endpoints: endpoints, inventory: { self.devices }, defaults: { self.value },
            builtInUID: { id, input in id == 90 && !input ? self.alertUID : nil },
            observe: { self.observation($0, $1) })
        _ = try routes.sample()
        value = .init(input: 11, output: 13, systemOutput: 90)
        guard case .idle(let binding) = try routes.sample(.woken) else {
            throw SilentRoutes.Blocked.deviceChanged
        }
        return (routes, binding)
    }

    func transport(_ recovery: RecoveryRoutes, _ binding: RecoveryBinding) throws -> SilentRoutes {
        try recovery.returningTransportRoutes(
            for: binding, wake: true,
            probe: StartupRouteProbe(isBuiltIn: { $0 == 90 }, profile: { _ in .unknown }),
            observe: { self.observation($0, $1) })
    }

    func align(_ routes: SilentRoutes) throws {
        routes.beginBridgeDefaults(now: { self.time }, event: { self.events.append($0) }, recovery: true)
        value = .init(input: 11, output: 13, systemOutput: 13)
        for instant in [0.0, 0.25, 0.5] {
            time = instant
            _ = try routes.inspect(aInput: false, bInput: true, aOutput: false, bOutput: false)
        }
        try routes.finishBridgeDefaults()
    }
}

@Test func t40WakeAlertAlignmentCommitsOnlyStableWakeTuple() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    let routes = try fixture.transport(recovery, original)
    try fixture.align(routes)
    let expected = recovery.verifiedBinding(original)
    #expect(expected != original)
    #expect(expected.defaults == fixture.value)
    #expect(fixture.events.contains("builtInAligned"))
    guard case .idle(let fresh) = try recovery.sample(.woken) else {
        Issue.record("Expected fresh aligned binding")
        return
    }
    #expect(fresh == expected)
    fixture.value = original.defaults!
    #expect(throws: RecoveryRouteFault.self) { try recovery.sample(.woken) }
}

@Test func t40WakeAlertRejectsDriftBeforeWindowAndAtCommit() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    fixture.value = .init(input: 11, output: 13, systemOutput: 13)
    #expect(throws: RecoveryRouteFault.self) { try fixture.transport(recovery, original) }
    fixture.value = original.defaults!
    let routes = try fixture.transport(recovery, original)
    #expect(throws: RecoveryRouteFault.self) {
        try routes.commitAlignment?(.init(input: 10, output: 13, systemOutput: 13))
    }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
        try routes.commitAlignment?(.init(input: 11, output: 13, systemOutput: 13))
    }
    #expect(recovery.verifiedBinding(original) == original)
}

@Test func t40WakeAlertPinnedRecheckRejectsDriftBeforeTransport() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    recovery.pinWake(original)
    fixture.value = .init(input: 0, output: 13, systemOutput: 90)
    #expect(throws: RecoveryRouteFault.mismatch(fixture.value, expected: original.defaults!)) {
        try recovery.sample(.woken)
    }
    #expect(recovery.verifiedBinding(original) == original)
}

@Test func t40WakeAlertIdentityRemainsPinnedAfterAlignment() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    let routes = try fixture.transport(recovery, original)
    try fixture.align(routes)
    fixture.alertUID = "replacement"
    #expect(throws: RecoveryRouteFault.alertIdentity) { try recovery.sample(.woken) }
    fixture.alertUID = nil
    #expect(throws: RecoveryRouteFault.alertUnverified) { try recovery.sample(.woken) }
}

@Test func t40WakeAlertRejectsOutsideWindowAndChangedEndpoint() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    let routes = try fixture.transport(recovery, original)
    fixture.value = .init(input: 11, output: 13, systemOutput: 13)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
        try routes.inspect(aInput: false, bInput: true, aOutput: false, bOutput: false)
    }
    fixture.value = original.defaults!
    let old = fixture.devices[1]
    fixture.devices[1] = Endpoint(
        uid: old.uid, deviceID: 31, name: old.name, transport: old.transport,
        inputChannels: old.inputChannels, outputChannels: old.outputChannels)
    #expect(throws: SilentRoutes.Blocked.deviceChanged) {
        try routes.inspect(aInput: false, bInput: true, aOutput: false, bOutput: false)
    }
}

@Test func t40WakeAlertReportsDriftAgainstCommittedDefaults() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    let routes = try fixture.transport(recovery, original)
    try fixture.align(routes)
    fixture.value = .init(input: 11, output: 12, systemOutput: 13)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
        try routes.inspect(aInput: false, bInput: true, aOutput: false, bOutput: false)
    }
    #expect(routes.defaultFailure == "playback=changed")
    fixture.value = .init(input: 10, output: 13, systemOutput: 90)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
        try routes.inspect(aInput: false, bInput: true, aOutput: false, bOutput: false)
    }
    #expect(routes.defaultFailure == "microphone=changed alerts=changed")
}

@Test func t40WakeAlertValidationCannotPublishAfterDeadline() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    let routes = try fixture.transport(recovery, original)
    routes.beginBridgeDefaults(now: { fixture.time }, event: { fixture.events.append($0) }, recovery: true)
    fixture.value = .init(input: 11, output: 13, systemOutput: 13)
    for instant in [2.375, 2.625, 2.875] {
        fixture.time = instant
        _ = try routes.inspect(aInput: false, bInput: true, aOutput: false, bOutput: false)
    }
    recovery.verifyAlert = { _, _ in fixture.time = 3.01 }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
    #expect(recovery.verifiedBinding(original) == original)
    #expect(!fixture.events.contains("builtInAligned"))
}

@Test func t40WakeAlertUsesVerifiedIdentityForStartupProbe() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    recovery.verifyAlert = { _, uid in
        if uid != "built-in" { throw RecoveryRouteFault.alertIdentity }
    }
    fixture.alertUID = nil
    let routes = try fixture.transport(recovery, original)
    try fixture.align(routes)
    #expect(recovery.verifiedBinding(original).defaults == fixture.value)
}

@Test func t40WakeAlertValidationPreservesReadFailure() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    let routes = try fixture.transport(recovery, original)
    routes.beginBridgeDefaults(now: { fixture.time }, event: { fixture.events.append($0) }, recovery: true)
    fixture.value = .init(input: 11, output: 13, systemOutput: 13)
    for instant in [0.0, 0.25, 0.5] {
        fixture.time = instant
        _ = try routes.inspect(aInput: false, bInput: true, aOutput: false, bOutput: false)
    }
    recovery.verifyAlert = { _, _ in throw RecoveryRouteFault.alertRead(selector: 42, status: -1) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
    #expect(routes.defaultFailure == "alerts=read selector=42 status=-1")
    #expect(recovery.verifiedBinding(original) == original)
}

@Test func t40WakeAlertRejectsUnacceptedAndNonWakeBindings() throws {
    let fixture = WakeAlignmentFixture()
    let (recovery, original) = try fixture.prepare()
    var forged = original
    forged.splitAlertUID = "different"
    #expect(throws: RecoveryRouteFault.alertIneligible) { try fixture.transport(recovery, forged) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
        try recovery.returningTransportRoutes(
            for: original, wake: false,
            probe: StartupRouteProbe(isBuiltIn: { _ in true }, profile: { _ in .unknown }),
            observe: { fixture.observation($0, $1) })
    }
    #expect(recovery.verifiedBinding(forged) == forged)
}
