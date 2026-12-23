import CoreAudio
import Testing

@testable import LabControl

private struct WakeAlertBoundaryPrepared {
    let recovery: RecoveryRoutes
    let binding: RecoveryBinding
    let routes: SilentRoutes
}

private final class WakeAlertBoundaryFixture {
    let endpoints: [String: Endpoint]
    var devices: [Endpoint]
    var defaults = AudioDefaults(input: 10, output: 12, systemOutput: 13)
    var alertUID = "built-in"
    var alertLive = true
    var time = 0.0
    var events: [String] = []
    var observations = 0
    var afterObservation: ((Int) -> Void)?

    init() {
        let devices = (0..<4).map { index in
            Endpoint(
                uid: "boundary\(index)", deviceID: UInt32(10 + index), name: "boundary",
                transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
        }
        self.devices = devices
        endpoints = Dictionary(uniqueKeysWithValues: zip(["aInput", "bInput", "aOutput", "bOutput"], devices))
    }

    func observe(_ endpoint: Endpoint, _ input: Bool) -> SilentRoutes.Observation {
        observations += 1
        afterObservation?(observations)
        return .init(uid: endpoint.uid, alive: true, transport: endpoint.transport,
                     rate: 44_100, channels: input ? 1 : 2, busy: false)
    }

    func prepare() throws -> WakeAlertBoundaryPrepared {
        let recovery = try RecoveryRoutes(
            endpoints: endpoints, inventory: { self.devices }, defaults: { self.defaults },
            builtInUID: { id, input in id == 90 && !input ? self.alertUID : nil },
            observe: { self.observe($0, $1) })
        recovery.verifyAlert = { _, uid in
            guard self.alertLive else { throw RecoveryRouteFault.alertUnverified }
            guard self.alertUID == uid else { throw RecoveryRouteFault.alertIdentity }
        }
        _ = try recovery.sample()
        defaults = .init(input: 11, output: 13, systemOutput: 90)
        guard case .idle(let binding) = try recovery.sample(.woken) else {
            throw SilentRoutes.Blocked.deviceChanged
        }
        let routes = try recovery.returningTransportRoutes(
            for: binding, wake: true,
            probe: StartupRouteProbe(isBuiltIn: { $0 == 90 }, profile: { _ in .unknown }),
            observe: { self.observe($0, $1) })
        routes.beginBridgeDefaults(now: { self.time }, event: { self.events.append($0) }, recovery: true)
        return WakeAlertBoundaryPrepared(recovery: recovery, binding: binding, routes: routes)
    }

    func move() { defaults = .init(input: 11, output: 13, systemOutput: 13) }

    func inspect(_ routes: SilentRoutes, _ instant: Double, inputB: Bool = true, output: Bool = false) throws {
        time = instant
        _ = try routes.inspect(aInput: false, bInput: inputB, aOutput: output, bOutput: false)
    }

    func stable(_ routes: SilentRoutes) throws {
        move()
        for instant in [0.0, 0.25, 0.5] { try inspect(routes, instant) }
    }
}

@Test func t40WakeAlertBoundaryAtThreeSeconds() throws {
    let fixture = WakeAlertBoundaryFixture()
    let prepared = try fixture.prepare()
    let recovery = prepared.recovery
    let binding = prepared.binding
    let routes = prepared.routes
    fixture.move()
    for instant in [2.5, 2.75, 3.0] { try fixture.inspect(routes, instant) }
    try routes.finishBridgeDefaults()
    #expect(recovery.verifiedBinding(binding).defaults == fixture.defaults)
    #expect(fixture.events == ["changing", "builtInAligned"])
}

@Test func t40WakeAlertBoundaryGapRestartsStability() throws {
    let fixture = WakeAlertBoundaryFixture()
    let prepared = try fixture.prepare()
    let recovery = prepared.recovery
    let binding = prepared.binding
    let routes = prepared.routes
    fixture.move()
    for instant in [0.0, 0.25, 0.625, 0.875] { try fixture.inspect(routes, instant) }
    #expect(!routes.bridgeDefaultsReady)
    try fixture.inspect(routes, 1.125)
    #expect(routes.bridgeDefaultsReady)
    try routes.finishBridgeDefaults()
    #expect(recovery.verifiedBinding(binding).defaults == fixture.defaults)
}

@Test func t40WakeAlertBoundaryRejectsTimeRegression() throws {
    let fixture = WakeAlertBoundaryFixture()
    let prepared = try fixture.prepare()
    let recovery = prepared.recovery
    let binding = prepared.binding
    let routes = prepared.routes
    fixture.move()
    try fixture.inspect(routes, 0.25)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, 0.2) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
    #expect(recovery.verifiedBinding(binding) == binding)
}

@Test func t40WakeAlertBoundaryRequiresOnlyBInput() throws {
    for (inputB, output) in [(false, false), (true, true)] {
        let fixture = WakeAlertBoundaryFixture()
        let prepared = try fixture.prepare()
        let recovery = prepared.recovery
        let binding = prepared.binding
        let routes = prepared.routes
        fixture.move()
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
            try fixture.inspect(routes, 0, inputB: inputB, output: output)
        }
        #expect(recovery.verifiedBinding(binding) == binding)
    }
}

@Test func t40WakeAlertBoundaryRejectsChangedAlertAtCommit() throws {
    for identityChange in [true, false] {
        let fixture = WakeAlertBoundaryFixture()
        let prepared = try fixture.prepare()
        let recovery = prepared.recovery
        let binding = prepared.binding
        let routes = prepared.routes
        try fixture.stable(routes)
        if identityChange { fixture.alertUID = "replacement" } else { fixture.alertLive = false }
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
        #expect(routes.defaultFailure == (identityChange ? "alerts=identity" : "alerts=unverified"))
        #expect(recovery.verifiedBinding(binding) == binding)
        #expect(!fixture.events.contains("builtInAligned"))
    }
}

@Test func t40WakeAlertBoundaryRejectsRollbackAndMixedSlots() throws {
    for rollback in [true, false] {
        let fixture = WakeAlertBoundaryFixture()
        let prepared = try fixture.prepare()
        let recovery = prepared.recovery
        let binding = prepared.binding
        let routes = prepared.routes
        try fixture.stable(routes)
        fixture.defaults = rollback ? binding.defaults! : .init(input: 10, output: 13, systemOutput: 13)
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
        #expect(recovery.verifiedBinding(binding) == binding)
        #expect(!fixture.events.contains("builtInAligned"))
    }
}

@Test func t40WakeAlertBoundaryRejectsUnsafeIntermediateAndEndpointReplacement() throws {
    let fixture = WakeAlertBoundaryFixture()
    let prepared = try fixture.prepare()
    let recovery = prepared.recovery
    let binding = prepared.binding
    let routes = prepared.routes
    fixture.move()
    try fixture.inspect(routes, 0)
    fixture.defaults = .init(input: 10, output: 13, systemOutput: 13)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, 0.25) }
    fixture.move()
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, 0.5) }
    #expect(recovery.verifiedBinding(binding) == binding)

    let replacement = WakeAlertBoundaryFixture()
    let otherPrepared = try replacement.prepare()
    let otherRecovery = otherPrepared.recovery
    let otherBinding = otherPrepared.binding
    let otherRoutes = otherPrepared.routes
    try replacement.stable(otherRoutes)
    let old = replacement.devices[1]
    replacement.devices[1] = Endpoint(
        uid: old.uid, deviceID: 31, name: old.name, transport: old.transport,
        inputChannels: old.inputChannels, outputChannels: old.outputChannels)
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try otherRoutes.finishBridgeDefaults() }
    #expect(otherRoutes.routeFailure == "identity")
    #expect(otherRecovery.verifiedBinding(otherBinding) == otherBinding)
}

@Test func t40WakeAlertBoundaryRejectsLateStableWindow() throws {
    let fixture = WakeAlertBoundaryFixture()
    let prepared = try fixture.prepare()
    let recovery = prepared.recovery
    let binding = prepared.binding
    let routes = prepared.routes
    fixture.move()
    for instant in [2.51, 2.76, 3.0] { try fixture.inspect(routes, instant) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
    #expect(recovery.verifiedBinding(binding) == binding)
    #expect(!fixture.events.contains("builtInAligned"))
}

@Test func t40WakeAlertBoundaryRejectsLateObservation() throws {
    let fixture = WakeAlertBoundaryFixture()
    let prepared = try fixture.prepare()
    let recovery = prepared.recovery
    let binding = prepared.binding
    let routes = prepared.routes
    fixture.move()
    try fixture.inspect(routes, 2.5)
    try fixture.inspect(routes, 2.75)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, 3.01) }
    #expect(recovery.verifiedBinding(binding) == binding)
    #expect(!fixture.events.contains("builtInAligned"))
}

@Test func t40WakeAlertBoundaryValidationMustFinishInTime() throws {
    for (sampleTime, validationTime) in [(2.5, 3.001), (0.0, 0.751)] {
        let fixture = WakeAlertBoundaryFixture()
        let prepared = try fixture.prepare()
        let recovery = prepared.recovery
        let binding = prepared.binding
        let routes = prepared.routes
        fixture.move()
        for instant in [sampleTime, sampleTime + 0.25, sampleTime + 0.5] {
            try fixture.inspect(routes, instant)
        }
        let validate = routes.validateAlignment
        routes.validateAlignment = { candidate in
            try validate?(candidate)
            fixture.time = validationTime
        }
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
        #expect(routes.defaultFailure == "unsettled")
        #expect(recovery.verifiedBinding(binding) == binding)
        #expect(!fixture.events.contains("builtInAligned"))
    }
}

@Test func t40WakeAlertBoundaryExactlyHalfSecondIsReady() throws {
    let fixture = WakeAlertBoundaryFixture()
    let routes = try fixture.prepare().routes
    fixture.move()
    try fixture.inspect(routes, 0)
    try fixture.inspect(routes, 0.25)
    #expect(!routes.recoveryAlignmentReady)
    try fixture.inspect(routes, 0.5)
    #expect(routes.recoveryAlignmentReady)
    try routes.finishBridgeDefaults()
    #expect(!routes.recoveryAlignmentReady)
    try routes.finishBridgeDefaults()
    #expect(fixture.events == ["changing", "builtInAligned"])
}

@Test func t40WakeAlertBoundaryCommittedRoleDrift() throws {
    for (changed, detail) in [
        (AudioDefaults(input: 11, output: 12, systemOutput: 13), "playback=changed"),
        (AudioDefaults(input: 10, output: 13, systemOutput: 90), "microphone=changed alerts=changed")
    ] {
        let fixture = WakeAlertBoundaryFixture()
        let routes = try fixture.prepare().routes
        try fixture.stable(routes)
        try routes.finishBridgeDefaults()
        fixture.defaults = changed
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, 0.75) }
        #expect(routes.defaultFailure == detail)
    }
}

@Test func t40WakeAlertBoundaryFinalSampleRechecksDefaults() throws {
    let fixture = WakeAlertBoundaryFixture()
    let prepared = try fixture.prepare()
    let recovery = prepared.recovery
    let binding = prepared.binding
    let routes = prepared.routes
    try fixture.stable(routes)
    try routes.finishBridgeDefaults()
    let trigger = fixture.observations + 8
    fixture.afterObservation = { count in
        if count == trigger { fixture.defaults = binding.defaults! }
    }
    #expect(throws: RecoveryRouteFault.self) { try recovery.sample(.woken) }
}
