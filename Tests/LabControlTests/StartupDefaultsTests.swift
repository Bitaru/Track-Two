import Testing

@testable import LabControl

private final class StartupDefaultsFixture {
    let trial = SilentTrialFixture()
    var value = AudioDefaults(input: 11, output: 13, systemOutput: 90)
    var time = 0.0
    var events: [String] = []
    var committed: [AudioDefaults] = []
    var unavailable = false

    func routes(builtIn: Bool = true, recovery: Bool = false) throws -> SilentRoutes {
        let routes = try trial.trial(defaults: {
            if self.unavailable { throw SilentRoutes.Blocked.defaultsChanged }
            return self.value
        }).routes
        routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in builtIn }, profile: { _ in .unknown })
        routes.commitAlignment = { self.committed.append($0) }
        routes.beginBridgeDefaults(now: { self.time }, event: { self.events.append($0) }, recovery: recovery)
        return routes
    }

    func inspect(_ routes: SilentRoutes, at time: Double, bAlone: Bool = true) throws {
        self.time = time
        _ = try routes.inspect(aInput: false, bInput: bAlone, aOutput: false, bOutput: false)
    }

    func align() { value = AudioDefaults(input: 11, output: 13, systemOutput: 13) }
}

@Test func t40StartupBuiltInAlignmentPinsAndCommits() throws {
    for recovery in [false, true] {
        let fixture = StartupDefaultsFixture()
        let routes = try fixture.routes(recovery: recovery)
        fixture.align()
        for time in [0.0, 0.25, 0.5] { try fixture.inspect(routes, at: time) }
        #expect(routes.bridgeDefaultsReady)
        try routes.finishBridgeDefaults()
        #expect(fixture.events == ["changing", "builtInAligned"])
        #expect(fixture.committed == [fixture.value])
        try fixture.inspect(routes, at: 1)
        fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: 90)
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, at: 1.1) }
        #expect(routes.defaultFailure == (recovery ? "alerts=changed" : "system"))
    }
}

@Test func t40StartupRestorationDoesNotCommit() throws {
    let fixture = StartupDefaultsFixture()
    let routes = try fixture.routes(recovery: true)
    fixture.align()
    try fixture.inspect(routes, at: 0)
    fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: 90)
    for time in [0.1, 0.35, 0.6, 0.7] { try fixture.inspect(routes, at: time) }
    try routes.finishBridgeDefaults()
    #expect(fixture.events == ["changing", "restored"])
    #expect(fixture.committed.isEmpty)
}

@Test func t40StartupRejectsUnprovenAndUnsafeRoutes() throws {
    for origin in [UInt32(0), 1, 90] {
        let fixture = StartupDefaultsFixture()
        fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: origin)
        let routes = try fixture.routes(builtIn: false, recovery: true)
        fixture.align()
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, at: 0) }
        #expect(routes.defaultFailure == "alerts=changed")
        #expect(fixture.committed.isEmpty)
    }
    for value in [
        AudioDefaults(input: 10, output: 13, systemOutput: 90),
        AudioDefaults(input: 11, output: 12, systemOutput: 90),
        AudioDefaults(input: 10, output: 12, systemOutput: 13),
        AudioDefaults(input: 11, output: 13, systemOutput: 99)
    ] {
        let fixture = StartupDefaultsFixture()
        let routes = try fixture.routes(recovery: true)
        fixture.value = value
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, at: 0) }
        #expect(fixture.committed.isEmpty)
    }
    let fixture = StartupDefaultsFixture()
    let routes = try fixture.routes()
    fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: 99)
    try fixture.inspect(routes, at: 0)
    fixture.align()
    for time in [0.1, 0.3, 0.5, 0.7] { try fixture.inspect(routes, at: time) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
    #expect(fixture.committed.isEmpty)
}

@Test func t40StartupRequiresBAndContinuousTimelyObservations() throws {
    for scenario in 0..<4 {
        let fixture = StartupDefaultsFixture()
        let routes = try fixture.routes()
        fixture.align()
        switch scenario {
        case 0:
            try fixture.inspect(routes, at: 0, bAlone: false)
        case 1:
            try fixture.inspect(routes, at: 2.6)
            try fixture.inspect(routes, at: 2.8)
            try fixture.inspect(routes, at: 3.0)
        case 2:
            try fixture.inspect(routes, at: 0)
            try fixture.inspect(routes, at: 0.3)
            try fixture.inspect(routes, at: 0.5)
        default:
            try fixture.inspect(routes, at: 0)
            fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: 90)
            try fixture.inspect(routes, at: 0.2)
            fixture.align()
            try fixture.inspect(routes, at: 0.4)
            try fixture.inspect(routes, at: 0.6)
        }
        #expect(!routes.bridgeDefaultsReady)
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
        #expect(fixture.committed.isEmpty)
    }
}

@Test func t40StartupPrestartClockAndRejectedCleanup() throws {
    let prestart = StartupDefaultsFixture()
    let routes = try prestart.trial.trial(defaults: { prestart.value }).routes
    prestart.align()
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
        _ = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    }
    #expect(routes.defaultFailure == "system")

    for badTime in [Double.nan, -1.0] {
        let fixture = StartupDefaultsFixture()
        let guarded = try fixture.routes()
        fixture.align()
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(guarded, at: badTime) }
        #expect(guarded.defaultFailure == "unsettled")
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try guarded.finishBridgeDefaults() }
        #expect(fixture.committed.isEmpty)
    }

    let fixture = StartupDefaultsFixture()
    let guarded = try fixture.routes()
    fixture.align()
    for time in [0.0, 0.25, 0.5] { try fixture.inspect(guarded, at: time) }
    fixture.trial.routeAlive = false
    #expect(throws: (any Error).self) { try fixture.inspect(guarded, at: 0.6) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try guarded.finishBridgeDefaults() }
    #expect(fixture.committed.isEmpty)
}

@Test func t40StartupDelayedFinalPollDoesNotGrantExtraCredit() throws {
    let fixture = StartupDefaultsFixture()
    let routes = try fixture.routes()
    fixture.align()
    for time in [2.4, 2.6, 2.8, 3.001] { try fixture.inspect(routes, at: time) }
    #expect(routes.bridgeDefaultsReady)
    try routes.finishBridgeDefaults()
    #expect(fixture.committed == [fixture.value])
}

@Test func t40StartupFailureClassificationAndCancellation() throws {
    for failure in ["disconnected", "identity", "busy"] {
        let fixture = StartupDefaultsFixture()
        let routes = try fixture.routes()
        fixture.align()
        try fixture.inspect(routes, at: 0)
        switch failure {
        case "disconnected": fixture.trial.routeAlive = false
        case "identity": fixture.trial.routeUIDChanged = true
        default: fixture.trial.busyInput = true
        }
        #expect(throws: (any Error).self) { try fixture.inspect(routes, at: 0.2) }
        #expect(routes.routeFailure == failure)
        routes.cancelBridgeDefaults()
        #expect(fixture.committed.isEmpty)
    }
    let fixture = StartupDefaultsFixture()
    let routes = try fixture.routes()
    fixture.unavailable = true
    #expect(throws: (any Error).self) { try fixture.inspect(routes, at: 0) }
    #expect(routes.defaultFailure == "unavailable")
    fixture.unavailable = false
    try fixture.inspect(routes, at: 0.1)
    #expect(routes.defaultFailure == nil && routes.routeFailure == nil)
}
