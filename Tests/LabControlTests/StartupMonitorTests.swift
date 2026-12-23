import Testing

@testable import LabControl

@Test func t40StartupRecoveryAlignsOnlyWithOptIn() throws {
    for enabled in [false, true] {
        let fixture = BridgeFixture()
        var started = false
        var committed = false
        var events: [(String, String)] = []
        fixture.defaultsOverride = {
            AudioDefaults(input: 10, output: 12, systemOutput: started ? 12 : 99)
        }
        fixture.onInputStart = { uid in
            if uid == SimulatedAdapter.secondUID { started = true }
        }
        let transport = try fixture.transport()
        transport.routes.startupProbe = StartupRouteProbe(isBuiltIn: { $0 == 99 }, profile: { _ in .virtual })
        if enabled { transport.routes.commitAlignment = { _ in committed = true } }
        let result = try transport.runRecovery(
            event: { events.append(($0, $1)) }, cancelled: { false }, body: { _ in })
        #expect(committed == enabled)
        #expect((result.issue == nil) == enabled)
        #expect(events.contains { $0.0 == "startupDefaults" && $0.1 == "builtInAligned" } == enabled)
        #expect(events.contains { $0.0 == "routeProfileB" && $0.1 == "virtual" })
        #expect(!events.contains { $0.0 == "bridgeDefaults" })
    }
}

@Test func t40StartupProfileChangePrecedesRouteFailure() throws {
    let fixture = BridgeFixture()
    var started = false
    var events: [(String, String)] = []
    fixture.onInputStart = { uid in
        if uid == SimulatedAdapter.secondUID {
            started = true
            fixture.silent.routeAlive = false
        }
    }
    let transport = try fixture.transport()
    transport.routes.startupProbe = StartupRouteProbe(
        isBuiltIn: { _ in false }, profile: { _ in started ? .voice : .media })
    let result = try transport.runRecovery(
        event: { events.append(($0, $1)) }, cancelled: { false }, body: { _ in })
    #expect(result.issue == .route)
    let profiles = events.filter { $0.0 == "routeProfileB" }.map(\.1)
    #expect(profiles == ["media", "voice"])
    let failure = events.firstIndex { $0.0 == "routeFailure" && $0.1 == "disconnected" }
    let profile = events.firstIndex { $0.0 == "routeProfileB" && $0.1 == "voice" }
    #expect(profile != nil && failure != nil && profile! < failure!)
}

@Test func t40StartupBridgeKeepsBridgeEventContract() throws {
    let fixture = BridgeFixture()
    var started = false
    var events: [(String, String)] = []
    fixture.defaultsOverride = {
        AudioDefaults(input: 10, output: 12, systemOutput: started ? 12 : 99)
    }
    fixture.onInputStart = { uid in
        if uid == SimulatedAdapter.secondUID { started = true }
    }
    let transport = try fixture.transport()
    transport.routes.startupProbe = StartupRouteProbe(isBuiltIn: { $0 == 99 }, profile: { _ in .virtual })
    let result = try transport.runBridge(
        event: { events.append(($0, $1)) }, cancelled: { false }, body: { _ in })
    #expect(result.issue == nil)
    #expect(events.contains { $0.0 == "bridgeDefaults" && $0.1 == "builtInAligned" })
    #expect(!events.contains { $0.0 == "startupDefaults" })
}

@Test func t40StartupPlaybackControlDoesNotProbeOrOpenWindow() throws {
    let fixture = BridgeFixture()
    var probes = 0
    var events: [(String, String)] = []
    let transport = try fixture.transport()
    transport.routes.startupProbe = StartupRouteProbe(
        isBuiltIn: { _ in false }, profile: { _ in probes += 1; return .virtual })
    transport.routes.commitAlignment = { _ in Issue.record("Playback must not align defaults") }
    let result = try transport.run(
        mode: .abNoMics, event: { events.append(($0, $1)) }, cancelled: { false }, body: { _ in })
    #expect(result.issue == nil)
    #expect(probes == 0)
    #expect(!events.contains { ["bridgeDefaults", "startupDefaults", "routeProfileB"].contains($0.0) })
}

@Test func t40StartupListeningAlignsOnlyAlertDuringConversation() throws {
    for conversation in [false, true] {
        for drift in 0...2 {
            let fixture = BridgeFixture()
            var started = false
            var probes = 0
            var commits = 0
            var body = false
            var events: [(String, String)] = []
            fixture.defaultsOverride = {
                AudioDefaults(
                    input: started && drift == 1 ? 99 : 10,
                    output: started && drift == 2 ? 99 : 12,
                    systemOutput: started ? 12 : 99)
            }
            fixture.onInputStart = { uid in
                if uid == SimulatedAdapter.secondUID { started = true }
            }
            fixture.onSinkStart = { _ in
                if !conversation { started = true }
            }
            let transport = try fixture.transport()
            transport.routes.startupProbe = StartupRouteProbe(
                isBuiltIn: { $0 == 99 }, profile: { _ in probes += 1; return .virtual })
            transport.routes.commitAlignment = { _ in commits += 1 }
            let result = try transport.runListening(
                options: .init(conversation: conversation, readiness: .init(), release: .strict),
                event: { events.append(($0, $1)) }, cancelled: { false }, body: { _ in body = true })
            let accepted = conversation && drift == 0
            #expect((result.issue == nil) == accepted)
            #expect(body == accepted)
            #expect(commits == (accepted ? 1 : 0))
            if conversation {
                #expect(probes > 0)
                #expect(events.contains { $0.0 == "bridgeDefaults" && $0.1 == "builtInAligned" } == accepted)
            } else {
                #expect(probes == 0)
                #expect(!events.contains { ["bridgeDefaults", "startupDefaults", "routeProfileB"].contains($0.0) })
            }
            #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
            #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        }
    }
}

@Test func t40StartupCancellationDuringChangingReleasesWithoutCommit() throws {
    let fixture = BridgeFixture()
    var started = false
    var cancelled = false
    var committed = false
    var entered = false
    fixture.defaultsOverride = {
        AudioDefaults(input: 10, output: 12, systemOutput: started ? 12 : 99)
    }
    fixture.onInputStart = { uid in
        if uid == SimulatedAdapter.secondUID { started = true }
    }
    let transport = try fixture.transport()
    transport.routes.startupProbe = StartupRouteProbe(isBuiltIn: { $0 == 99 }, profile: { _ in .virtual })
    transport.routes.commitAlignment = { _ in committed = true }
    #expect(throws: IndependentCapture.Problem.self) {
        try transport.runRecovery(
            event: { name, detail in
                if name == "startupDefaults" && detail == "changing" { cancelled = true }
            }, cancelled: { cancelled }, body: { _ in entered = true })
    }
    #expect(cancelled)
    #expect(!entered && !committed)
    #expect(!fixture.sessions.isEmpty)
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t40StartupCleanupReportsChangedDefaultsSeparately() throws {
    let fixture = BridgeFixture()
    var changed = false
    var events: [(String, String)] = []
    fixture.defaultsOverride = {
        AudioDefaults(input: changed ? 99 : 10, output: 12, systemOutput: 13)
    }
    let transport = try fixture.transport()
    let result = try transport.runRecovery(
        event: { kind, detail in
            events.append((kind, detail))
            if kind == "recoveryStop" { changed = true }
        }, cancelled: { false }, body: { _ in })
    #expect(!result.recovered)
    #expect(events.contains { $0.0 == "cleanupRouteFailure" && $0.1 == "input" })
    #expect(!events.contains { $0.0 == "routeFailure" })
}
