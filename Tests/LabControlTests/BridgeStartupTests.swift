import Testing

@testable import LabControl

private let bridgeOriginal = AudioDefaults(input: 10, output: 12, systemOutput: 13)
private let bridgeAligned = AudioDefaults(input: 10, output: 12, systemOutput: 12)
private let bridgeOther = AudioDefaults(input: 10, output: 12, systemOutput: 99)

private func bridgeStartupFixture(
    defaults: @escaping (Double) -> AudioDefaults
) -> BridgeFixture {
    let fixture = BridgeFixture()
    var started: Double?
    fixture.onInputStart = { [unowned fixture] uid in
        if uid == SimulatedAdapter.secondUID { started = fixture.now() }
    }
    fixture.defaultsOverride = { [unowned fixture] in
        guard let started else { return bridgeOriginal }
        return defaults(fixture.now() - started)
    }
    return fixture
}

@Test func bridgeStartupAcceptsRestoredOrSelectedAlignment() throws {
    for aligned in [false, true] {
        let accepted = aligned ? bridgeAligned : bridgeOriginal
        let fixture = bridgeStartupFixture { time in time < 0.6 ? bridgeOther : accepted }
        var events: [String] = []
        var handedOff = false
        let result = try fixture.transport().runBridge(
            event: { kind, value in if kind == "bridgeDefaults" { events.append(value) } },
            cancelled: { false }, body: { _ in handedOff = true })
        #expect(handedOff && result.issue == nil && result.recovered)
        #expect(events == ["changing", aligned ? "aligned" : "restored"])
        #expect(result.starts.map(\.destinationA) == [false, true])
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
        #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.starts == 1 && $0.stops == 1 })
    }
}

@Test func bridgeDefaultsSettlementUsesObservedTimes() throws {
    for settled in [false, true] {
        let fixture = SilentTrialFixture()
        var value = bridgeOriginal
        var now = 0.0
        var events: [String] = []
        let routes = try fixture.trial(defaults: { value }).routes
        routes.beginBridgeDefaults(
            now: { now },
            event: { event in
                events.append(event)
                if event == "changing" { now = 100 }
            })
        value = bridgeOther
        _ = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
        value = bridgeOriginal
        now = 101
        _ = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
        now = 101.25
        _ = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
        now = settled ? 101.5 : 101.49
        _ = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
        now = 200
        if settled {
            try routes.finishBridgeDefaults()
            #expect(events == ["changing", "restored"])
        } else {
            #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
            #expect(events == ["changing", "unsettled"])
        }
    }
}

@Test func bridgeStartupRejectsUnsettledAlert() throws {
    for scenario in 0..<3 {
        let fixture = bridgeStartupFixture { time in
            switch scenario {
            case 0: return bridgeOther
            case 1: return time < 2.8 ? bridgeOther : bridgeOriginal
            default: return Int(time * 10) % 2 == 0 ? bridgeOriginal : bridgeOther
            }
        }
        var events: [String] = []
        var handedOff = false
        let result = try fixture.transport().runBridge(
            event: { kind, value in if kind == "bridgeDefaults" { events.append(value) } },
            cancelled: { false }, body: { _ in handedOff = true })
        #expect(!handedOff && result.issue == .route)
        #expect(events == ["changing", "unsettled"])
        #expect(fixture.silent.sinks.isEmpty)
        #expect(fixture.sessions.count == 1 && fixture.sessions[0].stops == 1 && !fixture.sessions[0].running)
        #expect(fixture.silent.adapter.sessions.allSatisfy { $0.starts == 1 })
    }
}

@Test func bridgeStartupRequiresBothOriginalOutputsSelectedForAlignment() throws {
    let fixture = BridgeFixture()
    let original = AudioDefaults(input: 10, output: 12, systemOutput: 88)
    let aligned = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    var started: Double?
    fixture.onInputStart = { [unowned fixture] _ in started = fixture.now() }
    fixture.defaultsOverride = { [unowned fixture] in
        guard let started else { return original }
        return fixture.now() - started < 0.4 ? bridgeOther : aligned
    }
    var events: [String] = []
    let result = try fixture.transport().runBridge(
        event: { kind, value in if kind == "bridgeDefaults" { events.append(value) } },
        cancelled: { false }, body: { _ in Issue.record("unexpected handoff") })
    #expect(result.issue == .route && fixture.silent.sinks.isEmpty)
    #expect(events == ["changing", "unsettled"])
    #expect(fixture.sessions.count == 1 && fixture.sessions[0].stops == 1)
}

@Test func bridgeStartupDoesNotPermitDepartureBeforeInputBStarts() throws {
    let fixture = BridgeFixture()
    var changed = false
    fixture.defaultsOverride = { changed ? bridgeOther : bridgeOriginal }
    fixture.onInputConstruction = { _ in changed = true }
    var events: [String] = []
    let result = try fixture.transport().runBridge(
        event: { kind, value in if kind == "bridgeDefaults" { events.append(value) } },
        cancelled: { false }, body: { _ in Issue.record("unexpected handoff") })
    #expect(result.issue != nil && fixture.silent.sinks.isEmpty && events.isEmpty)
    #expect(fixture.silent.adapter.sessions.allSatisfy { $0.starts == 0 })
}

@Test func bridgeStartupWithoutDepartureRemainsStrict() throws {
    let fixture = bridgeStartupFixture { _ in bridgeOriginal }
    var changed = false
    let original = fixture.defaultsOverride!
    fixture.defaultsOverride = { changed ? bridgeOther : original() }
    fixture.onSinkStart = { _ in changed = true }
    var events: [String] = []
    let result = try fixture.transport().runBridge(
        event: { kind, value in if kind == "bridgeDefaults" { events.append(value) } },
        cancelled: { false }, body: { _ in Issue.record("unexpected handoff") })
    #expect(result.issue != nil && events.isEmpty)
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.starts == 1 && $0.stops == 1 })
}

@Test func bridgeStartupRejectsMicrophoneOrMediaChanges() throws {
    for input in [true, false] {
        let fixture = bridgeStartupFixture { time in
            guard time >= 0.2 else { return bridgeOther }
            return AudioDefaults(input: input ? 99 : 10, output: input ? 12 : 99, systemOutput: 13)
        }
        let result = try fixture.transport().runBridge(
            event: { _, _ in }, cancelled: { false }, body: { _ in Issue.record("unexpected handoff") })
        #expect(result.issue != nil && fixture.silent.sinks.isEmpty)
        #expect(fixture.sessions.count == 1 && fixture.sessions[0].stops == 1)
    }
}

@Test func bridgeStartupChecksRoutesDuringPendingTransition() throws {
    for fault in 0..<3 {
        let fixture = bridgeStartupFixture { time in time < 0.6 ? bridgeOther : bridgeOriginal }
        var started: Double?
        let start = fixture.onInputStart
        fixture.onInputStart = { [unowned fixture] uid in
            start(uid)
            if uid == SimulatedAdapter.secondUID { started = fixture.now() }
        }
        fixture.onSleep = { [unowned fixture] in
            guard let started else { return }
            let active = fixture.now() - started < 0.4
            switch fault {
            case 0: fixture.silent.routeAlive = !active
            case 1: fixture.silent.busyInput = active
            default: fixture.silent.routeRate = active ? 24_000 : 48_000
            }
        }
        var events: [String] = []
        var incidentAt: Double?
        let result = try fixture.transport().runBridge(
            event: { kind, value in
                if kind == "bridgeDefaults" { events.append(value) }
                if kind == "incident" && incidentAt == nil { incidentAt = fixture.now() }
            }, cancelled: { false }, body: { _ in Issue.record("unexpected handoff") })
        #expect(result.issue == (fault == 2 ? .format : .route))
        #expect(events == ["changing"])
        #expect(incidentAt != nil && started != nil && incidentAt! - started! < 0.4)
        #expect(fixture.silent.sinks.isEmpty)
        #expect(fixture.sessions.count == 1 && fixture.sessions[0].stops == 1)
        #expect(fixture.silent.adapter.sessions.count == 1)
    }
}

@Test func bridgeStartupStopsDuringOutputAWarmupAfterAcceptedChange() throws {
    struct EventFailure: Error {}
    for failure in 0..<3 {
        let fixture = bridgeStartupFixture { time in time < 0.4 ? bridgeOther : bridgeAligned }
        var aStarted: Double?
        var cancelled = false
        var events: [String] = []
        var incidents: [String] = []
        var handedOff = false
        fixture.onSinkStart = { [unowned fixture] id in
            if id == fixture.silent.endpoints["aOutput"]?.deviceID { aStarted = fixture.now() }
        }
        fixture.onSleep = { [unowned fixture] in
            guard let aStarted, fixture.now() - aStarted >= 0.2 else { return }
            if failure == 1 {
                cancelled = true
            } else {
                fixture.silent.routeLostUID = SimulatedAdapter.firstUID
            }
        }
        let run = {
            try fixture.transport().runBridge(
                event: { kind, value in
                    if kind == "bridgeDefaults" { events.append(value) }
                    if kind == "incident" {
                        incidents.append(value)
                        if failure == 2 { throw EventFailure() }
                    }
                }, cancelled: { cancelled }, body: { _ in handedOff = true })
        }
        if failure == 0 {
            let result = try run()
            #expect(result.issue == .route && !result.recovered)
            #expect(result.starts.map(\.destinationA) == [false])
            #expect(incidents.first == "route")
        } else if failure == 1 {
            #expect(throws: IndependentCapture.Problem.self) { try run() }
        } else {
            #expect(throws: EventFailure.self) { try run() }
            #expect(incidents.first == "route")
        }
        #expect(events == ["changing", "aligned"])
        #expect(aStarted != nil && !handedOff)
        #expect(fixture.sessions.count == 2 && fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
        #expect(fixture.silent.sinks.count == 2)
        #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.starts == 1 && $0.stops == 1 })
    }
}

@Test func bridgeStartupCancellationAndEventFailureCleanUp() throws {
    struct EventFailure: Error {}
    for callbackFailure in [false, true] {
        let fixture = bridgeStartupFixture { _ in bridgeOther }
        var cancelled = false
        #expect(throws: (any Error).self) {
            try fixture.transport().runBridge(
                event: { kind, value in
                    if kind == "bridgeDefaults" && value == "changing" {
                        if callbackFailure { throw EventFailure() }
                        cancelled = true
                    }
                }, cancelled: { cancelled }, body: { _ in Issue.record("unexpected handoff") })
        }
        #expect(fixture.silent.sinks.isEmpty)
        #expect(fixture.sessions.count == 1 && fixture.sessions[0].stops == 1 && !fixture.sessions[0].running)
    }
}

@Test func bridgeStartupPinsAcceptedDefaultsThroughCleanup() throws {
    for duringCleanup in [false, true] {
        let fixture = bridgeStartupFixture { time in time < 0.4 ? bridgeOther : bridgeAligned }
        var changed = false
        let original = fixture.defaultsOverride!
        fixture.defaultsOverride = { changed ? bridgeOriginal : original() }
        if !duringCleanup { fixture.onSinkStart = { _ in changed = true } }
        let result = try fixture.transport().runBridge(
            event: { kind, _ in if duringCleanup && kind == "stopped" { changed = true } },
            cancelled: { false }, body: { _ in })
        #expect(duringCleanup ? !result.recovered : result.issue != nil)
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
        #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.starts == 1 && $0.stops == 1 })
    }
}
