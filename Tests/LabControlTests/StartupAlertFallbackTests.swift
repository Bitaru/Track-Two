import Testing

@testable import LabControl

@Test func t40StartupAlertFallbackAcceptsExactTransitionAndPinsWake() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    guard case .idle = try recovery.sample() else { Issue.record("Expected initial routes"); return }
    let routes = try fixture.routes(recovery)
    try fixture.inspect(routes, 0)
    try fixture.stable(routes)
    #expect(routes.recoveryAlignmentReady)
    try routes.finishBridgeDefaults()
    #expect(fixture.events == ["changing", "builtInFallback"])
    #expect(!fixture.verified.isEmpty)
    #expect(fixture.verified.allSatisfy { $0.0 == 90 && $0.1 == "private-built-in-uid" })
    guard case .idle = try recovery.sample() else { Issue.record("Expected committed routes"); return }
    fixture.remap()
    guard case .idle(let binding) = try recovery.sample(.woken) else {
        Issue.record("Expected remapped wake routes"); return
    }
    #expect(!binding.switchedToB)
    #expect(binding.defaults == fixture.defaults)
    #expect(recovery.observedDefaults == .init(microphone: .pairA, playback: .pairA, alerts: .builtIn))
    let reader = try recovery.transportDefaults(for: binding, wake: true)
    #expect(try reader() == fixture.defaults)
    #expect(!fixture.events.joined().contains("private"))
    #expect(!fixture.events.joined().contains("90"))
}

@Test func t40StartupAlertFallbackRejectsUnsafeCandidates() throws {
    for value in [
        AudioDefaults(input: 11, output: 12, systemOutput: 90),
        AudioDefaults(input: 10, output: 13, systemOutput: 90),
        AudioDefaults(input: 10, output: 12, systemOutput: 0),
        AudioDefaults(input: 10, output: 12, systemOutput: 99),
        AudioDefaults(input: 10, output: 12, systemOutput: 12),
        AudioDefaults(input: 11, output: 13, systemOutput: 90)
    ] {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        fixture.defaults = value
        #expect(throws: (any Error).self) { try fixture.inspect(routes, 0.455) }
        #expect(recovery.initialAlertFallback?.id == nil)
        #expect(!fixture.events.contains("builtInFallback"))
    }
    for uid in [nil, "", "private-selected-0"] as [String?] {
        let fixture = StartupAlertFallbackFixture()
        fixture.uid = uid
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        fixture.move()
        #expect(throws: (any Error).self) { try fixture.inspect(routes, 0.455) }
        #expect(recovery.initialAlertFallback?.id == nil)
    }
}

@Test func t40StartupAlertFallbackRejectsReplacedOrOscillatingCandidate() throws {
    for change in 0..<3 {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        fixture.move()
        try fixture.inspect(routes, 0.455)
        switch change {
        case 0: fixture.uid = "replacement"
        case 1: fixture.defaults = .init(input: 10, output: 12, systemOutput: 91)
        default: fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
        }
        #expect(throws: (any Error).self) { try fixture.inspect(routes, 0.705) }
        #expect(recovery.initialAlertFallback?.id == nil)
        #expect(!fixture.events.contains("builtInFallback"))
    }
}

@Test func t40StartupAlertFallbackRequiresOptInAndExactOrigin() throws {
    for origin in [
        AudioDefaults(input: 10, output: 12, systemOutput: 12),
        AudioDefaults(input: 11, output: 12, systemOutput: 13),
        AudioDefaults(input: 10, output: 13, systemOutput: 13),
        AudioDefaults(input: 10, output: 12, systemOutput: 91)
    ] {
        let fixture = StartupAlertFallbackFixture()
        fixture.defaults = origin
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        #expect(routes.observeAlertFallback == nil)
    }
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    let routes = try fixture.routes(recovery, enabled: false)
    #expect(routes.observeAlertFallback == nil)
    fixture.move()
    #expect(throws: (any Error).self) { try fixture.inspect(routes, 0.455) }
}

@Test func t40StartupAlertFallbackCannotForgeCommit() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    let routes = try fixture.routes(recovery)
    fixture.move()
    #expect(throws: (any Error).self) { try routes.commitAlignment?(fixture.defaults) }
    #expect(throws: (any Error).self) { try routes.validateAlignment?(fixture.defaults) }
    try fixture.inspect(routes, 0.455)
    let forged = AudioDefaults(input: 11, output: 12, systemOutput: 90)
    #expect(throws: (any Error).self) { try routes.validateAlignment?(forged) }
    #expect(throws: (any Error).self) { try routes.commitAlignment?(forged) }
    #expect(recovery.initialAlertFallback?.id == nil)
}
