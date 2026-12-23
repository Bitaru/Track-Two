import Testing

@testable import LabControl

@Test func t40StartupAlertFallbackGuardPinsCleanupAndLaterInspection() throws {
    for fault in 0..<4 {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        try fixture.stable(routes)
        try routes.finishBridgeDefaults()
        switch fault {
        case 0: fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
        case 1: fixture.uid = "replacement"
        case 2: fixture.live = false
        default: fixture.failDefaults = true
        }
        #expect(throws: (any Error).self) { try fixture.inspect(routes, 1.0, bInput: false) }
        #expect(throws: (any Error).self) { try recovery.sample() }
    }
}

@Test func t40StartupAlertFallbackWakeRejectsIdentityAndRoleSwitches() throws {
    for fault in 0..<5 {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        guard case .idle = try recovery.sample() else { Issue.record("Expected initial routes"); return }
        let routes = try fixture.routes(recovery)
        try fixture.stable(routes)
        try routes.finishBridgeDefaults()
        fixture.remap()
        switch fault {
        case 0: fixture.uid = "replacement"
        case 1: fixture.live = false
        case 2: fixture.defaults = .init(input: 21, output: 23, systemOutput: 90)
        case 3: fixture.defaults = .init(input: 21, output: 23, systemOutput: 23)
        default: fixture.defaults = .init(input: 20, output: 22, systemOutput: 23)
        }
        #expect(throws: (any Error).self) { try recovery.sample(.woken) }
    }
}

@Test func t40StartupAlertFallbackWakeReaderRechecksPinnedIdentity() throws {
    for fault in 0..<3 {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        _ = try recovery.sample()
        let routes = try fixture.routes(recovery)
        try fixture.stable(routes)
        try routes.finishBridgeDefaults()
        fixture.remap()
        guard case .idle(let binding) = try recovery.sample(.woken) else {
            Issue.record("Expected remapped wake routes"); return
        }
        let reader = try recovery.transportDefaults(for: binding, wake: true)
        switch fault {
        case 0: fixture.uid = "replacement"
        case 1: fixture.live = false
        default: fixture.defaults = .init(input: 21, output: 23, systemOutput: 90)
        }
        #expect(throws: (any Error).self) { try reader() }
    }
}

@Test func t40StartupAlertFallbackCleanupViolationRemainsSticky() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    let routes = try fixture.routes(recovery)
    try fixture.stable(routes)
    try routes.finishBridgeDefaults()
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
    #expect(throws: (any Error).self) { try fixture.inspect(routes, 1, bInput: false) }
    fixture.remap()
    #expect(throws: (any Error).self) { try recovery.sample(.woken) }
}

@Test func t40StartupAlertFallbackCleanupMismatchSurvivesInventoryFailure() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    let routes = try fixture.routes(recovery)
    try fixture.stable(routes)
    try routes.finishBridgeDefaults()
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
    fixture.failInventory = true
    #expect(throws: (any Error).self) { try fixture.inspect(routes, 1, bInput: false) }
    fixture.failInventory = false
    fixture.remap()
    #expect(throws: (any Error).self) { try recovery.sample(.woken) }
}

@Test func t40StartupAlertFallbackWakeWaitsForBDisappearingDuringSample() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    _ = try recovery.sample()
    let routes = try fixture.routes(recovery)
    try fixture.stable(routes)
    try routes.finishBridgeDefaults()
    fixture.remap()
    let full = fixture.devices
    var reads = 0
    fixture.onObserve = { endpoint, _ in
        if endpoint.uid == fixture.original[3].uid {
            reads += 1
            if reads == 2 { fixture.devices.removeLast() }
        }
    }
    #expect(try recovery.sample(.woken) == .missingOther)
    fixture.onObserve = nil
    fixture.devices = full
    guard case .idle = try recovery.sample(.woken) else {
        Issue.record("Expected complete routes after B returns"); return
    }
}

@Test func t40StartupAlertFallbackWakeRejectsRemapDuringFinalAlertVerification() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    _ = try recovery.sample()
    let routes = try fixture.routes(recovery)
    try fixture.stable(routes)
    try routes.finishBridgeDefaults()
    fixture.remap()
    var reads = 0
    fixture.onObserve = { endpoint, _ in
        if endpoint.uid == fixture.original[3].uid { reads += 1 }
    }
    fixture.onVerify = {
        if reads == 2 {
            let old = fixture.devices[3]
            fixture.devices[3] = Endpoint(
                uid: old.uid, deviceID: 33, name: old.name, transport: old.transport,
                inputChannels: old.inputChannels, outputChannels: old.outputChannels)
        }
    }
    #expect(throws: (any Error).self) { try recovery.sample(.woken) }
    fixture.onVerify = nil
    fixture.onObserve = nil
    guard case .idle = try recovery.sample(.woken) else {
        Issue.record("Expected coherent remapped routes"); return
    }
}

@Test func t40StartupAlertFallbackWakeWaitsForMissingB() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    _ = try recovery.sample()
    let routes = try fixture.routes(recovery)
    try fixture.stable(routes)
    try routes.finishBridgeDefaults()
    fixture.remap()
    let full = fixture.devices
    for missing in [[1], [3], [1, 3]] {
        fixture.devices = full.enumerated().filter { !missing.contains($0.offset) }.map(\.element)
        #expect(try recovery.sample(.woken) == .missingOther)
    }
    fixture.devices = full
    guard case .idle = try recovery.sample(.woken) else {
        Issue.record("Expected complete routes"); return
    }
    fixture.devices.removeLast()
    fixture.defaults = .init(input: 20, output: 22, systemOutput: 23)
    #expect(throws: (any Error).self) { try recovery.sample(.woken) }
}

@Test func t40StartupAlertFallbackWakeRejectsMidSampleBRemap() throws {
    let fixture = StartupAlertFallbackFixture()
    var remapOnObservation = false
    var bOutputReads = 0
    let recovery = try RecoveryRoutes(
        endpoints: fixture.endpoints, inventory: { fixture.devices }, defaults: { fixture.defaults },
        builtInUID: { _, _ in fixture.uid }, observe: { endpoint, input in
            if remapOnObservation && endpoint.uid == fixture.original[3].uid {
                bOutputReads += 1
                if bOutputReads == 2 {
                    let old = fixture.devices[3]
                    fixture.devices[3] = Endpoint(
                        uid: old.uid, deviceID: 33, name: old.name, transport: old.transport,
                        inputChannels: old.inputChannels, outputChannels: old.outputChannels)
                }
            }
            return .init(uid: endpoint.uid, alive: true, transport: endpoint.transport,
                         rate: 44_100, channels: input ? 1 : 2, busy: false)
        })
    recovery.verifyAlert = { _, _ in }
    _ = try recovery.sample()
    let routes = try fixture.routes(recovery)
    try fixture.stable(routes)
    try routes.finishBridgeDefaults()
    fixture.remap()
    remapOnObservation = true
    #expect(throws: (any Error).self) { try recovery.sample(.woken) }
    #expect(bOutputReads == 2)
}

@Test func t40StartupAlertFallbackReconnectHasNoOptIn() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    let routes = try recovery.initialTransportRoutes(endpoints: fixture.endpoints, probe: fixture.probe)
    #expect(routes.observeAlertFallback == nil)
    routes.beginBridgeDefaults(now: { fixture.time }, event: { fixture.events.append($0) }, recovery: true)
    fixture.move()
    #expect(throws: (any Error).self) { try fixture.inspect(routes, 0.455) }
    #expect(recovery.initialAlertFallback?.id == nil)
}
