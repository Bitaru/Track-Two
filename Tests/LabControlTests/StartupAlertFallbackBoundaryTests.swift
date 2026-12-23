import Testing

@testable import LabControl

@Test func t40StartupAlertFallbackGapResetsStableWindow() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    let routes = try fixture.routes(recovery)
    fixture.move()
    for instant in [0.5, 0.75, 1.125, 1.375] { try fixture.inspect(routes, instant) }
    #expect(!routes.recoveryAlignmentReady)
    try fixture.inspect(routes, 1.625)
    #expect(routes.recoveryAlignmentReady)
    try routes.finishBridgeDefaults()
    #expect(recovery.initialAlertFallback?.id == 90)
}

@Test func t40StartupAlertFallbackDeadlineIncludesValidation() throws {
    for (start, validationEnd) in [(2.5, 3.001), (0.0, 0.751)] {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        fixture.move()
        for instant in [start, start + 0.25, start + 0.5] { try fixture.inspect(routes, instant) }
        let validate = routes.validateAlignment
        routes.validateAlignment = { candidate in
            try validate?(candidate)
            fixture.time = validationEnd
        }
        #expect(throws: (any Error).self) { try routes.finishBridgeDefaults() }
        #expect(recovery.initialAlertFallback?.id == nil)
        #expect(!fixture.events.contains("builtInFallback"))
    }
}

@Test func t40StartupAlertFallbackRejectsLateAndIncompleteWindows() throws {
    for times in [[2.51, 2.76, 3.0], [0.455, 0.705], [0.455, 0.706, 0.956]] {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        fixture.move()
        for instant in times { try fixture.inspect(routes, instant) }
        #expect(!routes.recoveryAlignmentReady)
        #expect(throws: (any Error).self) { try routes.finishBridgeDefaults() }
        #expect(recovery.initialAlertFallback?.id == nil)
    }
}

@Test func t40StartupAlertFallbackRequiresBAloneAndStartedWindow() throws {
    for (inputA, inputB, outputA, outputB) in [
        (false, false, false, false), (true, true, false, false),
        (false, true, true, false), (false, true, false, true)
    ] {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        fixture.move()
        #expect(throws: (any Error).self) {
            try fixture.inspect(routes, 0.455, aInput: inputA, bInput: inputB, aOutput: outputA, bOutput: outputB)
        }
        #expect(recovery.initialAlertFallback?.id == nil)
    }
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    let routes = try fixture.routes(recovery, begin: false)
    fixture.move()
    #expect(throws: (any Error).self) { try fixture.inspect(routes, 0.455) }
    #expect(recovery.initialAlertFallback?.id == nil)
}

@Test func t40StartupAlertFallbackRechecksAfterCancellationCallback() throws {
    for failure in 0..<3 {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        try fixture.stable(routes)
        #expect(throws: (any Error).self) {
            try routes.finishBridgeDefaults(cancelled: {
                switch failure {
                case 0: fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
                case 1: fixture.time = 1.207
                default: fixture.time = 3.001
                }
                return false
            })
        }
        #expect(recovery.initialAlertFallback?.id == nil)
        #expect(!fixture.events.contains("builtInFallback"))
    }
}

@Test func t40StartupAlertFallbackMeasuresReadGapsBeforeVerification() throws {
    let fixture = StartupAlertFallbackFixture()
    let recovery = try fixture.recovery()
    let routes = try fixture.routes(recovery)
    let verify = routes.observeAlertFallback
    var first = true
    routes.observeAlertFallback = { value in
        try verify?(value)
        if first { fixture.time += 0.125; first = false }
    }
    fixture.move()
    for instant in [0.0, 0.375, 0.625] { try fixture.inspect(routes, instant) }
    #expect(!routes.recoveryAlignmentReady)
    #expect(throws: (any Error).self) { try routes.finishBridgeDefaults() }
    #expect(recovery.initialAlertFallback?.id == nil)
}

@Test func t40StartupAlertFallbackCancellationAndReadFailuresDoNotCommit() throws {
    for failure in 0..<4 {
        let fixture = StartupAlertFallbackFixture()
        let recovery = try fixture.recovery()
        let routes = try fixture.routes(recovery)
        try fixture.stable(routes)
        switch failure {
        case 0:
            #expect(throws: (any Error).self) { try routes.finishBridgeDefaults(cancelled: { true }) }
        case 1:
            fixture.failDefaults = true
            #expect(throws: (any Error).self) { try routes.finishBridgeDefaults() }
        case 2:
            fixture.live = false
            #expect(throws: (any Error).self) { try routes.finishBridgeDefaults() }
        default:
            routes.cancelBridgeDefaults()
        }
        #expect(recovery.initialAlertFallback?.id == nil)
        #expect(!fixture.events.contains("builtInFallback"))
    }
}
