import ConversationCore
import Foundation
import Testing

@testable import LabControl

private final class RecoveryReadFaultSink: SilentSink {
    let base: any SilentSink
    let failing: () -> Bool

    init(base: any SilentSink, failing: @escaping () -> Bool) {
        self.base = base
        self.failing = failing
    }

    func start() throws { try base.start() }
    func stop() throws { try base.stop() }
    func snapshot() throws -> SilentTotals {
        if failing() { throw RecoveryReadFailure(status: -42, selector: 123) }
        return try base.snapshot()
    }
}

@Test func t40PhysicalRecoveryMonitorReadIsRedacted() throws {
    let fixture = BridgeFixture()
    let base = try fixture.transport()
    var failing = false
    var events: [(String, String)] = []
    let transport = OutputTransport(
        endpoints: base.endpoints, isolation: base.isolation, routes: base.routes,
        makeSink: { id in RecoveryReadFaultSink(base: try base.makeSink(id), failing: { failing }) },
        now: base.now, sleep: base.sleep, synthetic: base.synthetic, inputAdapter: base.inputAdapter)
    let result = try transport.runRecovery(
        event: { events.append(($0, $1)) }, cancelled: { false },
        body: { monitor in
            failing = true
            monitor.sleep(0.21)
            try monitor.poll()
        })
    #expect(result.issue == .output)
    #expect(
        events.contains {
            $0.0 == "recoveryRead" && $0.1 == "phase=monitor role=unknown selector=123 status=-42"
        })
}

@Test func t40PhysicalRecoveryScenarioCommands() {
    #expect(RecoveryScenario.reconnect.command == "recovery-reconnect")
    #expect(RecoveryScenario.sleepWake.command == "recovery-sleep-wake")
    #expect(RecoveryScenario(command: "recovery-reconnect") == .reconnect)
    #expect(RecoveryScenario(command: "recovery-sleep-wake") == .sleepWake)
    #expect(RecoveryScenario(command: "sleep-wake") == nil)
    #expect(RecoveryScenario.duration == 180)
}

@Test func t40PhysicalRecoveryHealthyMutedPreflight() throws {
    let fixture = BridgeFixture()
    var stages: [String] = []
    let result = try fixture.transport().runRecovery(
        event: { kind, detail in
            if kind == "voiceStage" { stages.append(detail) }
            if kind == "stopped" {
                #expect(fixture.sessions.allSatisfy { !$0.running })
                #expect(fixture.silent.sinks.allSatisfy { !$0.running })
            }
        }, cancelled: { false },
        body: { transport in
            #expect(fixture.sessions.allSatisfy { $0.lane == nil })
            #expect(fixture.silent.sinks.allSatisfy { $0.voice == nil })
            transport.sleep(0.2)
            try transport.poll()
        })
    #expect(stages == ["inputB", "outputB", "inputA", "outputA", "monitoring"])
    #expect(result.issue == nil && result.recovered && result.localStopSucceeded == true)
    #expect(result.starts.map(\.destinationA) == [false, true])
    #expect(result.inputStages?.map(\.withA) == [false, true, true])
    #expect(fixture.sessions.allSatisfy { $0.stops == 1 && $0.lane == nil })
    #expect(fixture.silent.sinks.allSatisfy { $0.stops == 1 && $0.voice == nil })
    #expect(fixture.renderedA.isEmpty && fixture.renderedB.isEmpty)
}

@Test func t40PhysicalRecoveryDisconnectPreservesLocalStopEvidence() throws {
    let fixture = BridgeFixture()
    var events: [(String, String)] = []
    let result = try fixture.transport().runRecovery(
        event: { events.append(($0, $1)) }, cancelled: { false },
        body: { transport in
            fixture.silent.routeAlive = false
            transport.sleep(0.1)
            try transport.poll()
        })
    #expect(result.issue == .route && !result.recovered && result.localStopSucceeded == true)
    #expect(events.contains { $0.0 == "recoveryStop" && $0.1 == "succeeded" })
    #expect(events.contains { $0.0 == "recoveryIdle" && $0.1 == "unavailable" })
    #expect(!events.contains { $0.0 == "recoveryStop" && $0.1 == "failed" })
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 && $0.lane == nil })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 && $0.voice == nil })
    #expect(fixture.renderedA.isEmpty && fixture.renderedB.isEmpty)
}

@Test func t40PhysicalRecoveryRetiresDisconnectedRoutesWithoutWaiting() throws {
    let fixture = BridgeFixture()
    var events: [(String, String)] = []
    var interruptedAt = 0.0
    let output = try fixture.transport()
    let result = try output.runRecovery(
        event: { events.append(($0, $1)) }, cancelled: { false },
        body: { transport in
            fixture.silent.routeAlive = false
            transport.sleep(0.1)
            do {
                try transport.poll()
            } catch is VoiceTransportFailure {
                interruptedAt = transport.now()
                throw RecoveryDisconnect()
            }
        })
    #expect(result.issue == .route && !result.recovered && result.localStopSucceeded == true)
    #expect(output.now() - interruptedAt < 2)
    #expect(events.contains { $0.0 == "recoveryStop" && $0.1 == "succeeded" })
    #expect(events.contains { $0.0 == "recoveryIdle" && $0.1 == "unavailable" })
    #expect(!events.contains { $0.0 == "incident" && $0.1 == "cleanup" })
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t40PhysicalRecoveryStateTracksCurrentSafeEvidence() {
    var state = VoiceRunState()
    state.observe(name: "voiceStage", detail: "outputA")
    state.observe(name: "voiceStage", detail: "monitoring")
    #expect(!state.recoveryDetail("Stopped.").contains("Stage: outputA"))
    state.observe(name: "incident", detail: "route")
    state.observe(name: "recoveryRead", detail: "phase=monitor role=unknown selector=1 status=-1")
    state.observe(name: "recoveryRead", detail: "phase=loss role=aInput selector=2 status=-2")
    state.observe(name: "recoveryIdle", detail: "unavailable")
    #expect(state.recoveryDetail("Stopped.").contains("Original route idle: unavailable"))
    state.observe(name: "recoveryStage", detail: "verificationWarmup")
    #expect(!state.recoveryDetail("Stopped.").contains("route idle:"))
    state.observe(name: "recoveryIdle", detail: "confirmed")
    state.observe(name: "recoveryRead", detail: "phase=recheck role=bOutput selector=3 status=-3")
    state.observe(name: "recoveryRead", detail: "phase=recheck role=secret selector=3 status=-3")
    let detail = state.recoveryDetail("Stopped.")
    #expect(detail.contains("Fresh route idle: confirmed"))
    #expect(!detail.contains("Original route idle:"))
    #expect(detail.contains("Recovery read: phase=recheck role=bOutput selector=3 status=-3"))
    #expect(detail.contains("First incident: route"))
}

@Test func t40PhysicalRecoveryRetirementStillReportsStopFailure() throws {
    let fixture = BridgeFixture()
    fixture.silent.failStop = true
    var events: [(String, String)] = []
    let result = try fixture.transport().runRecovery(
        event: { events.append(($0, $1)) }, cancelled: { false },
        body: { transport in
            fixture.silent.routeAlive = false
            transport.sleep(0.1)
            do {
                try transport.poll()
            } catch is VoiceTransportFailure {
                throw RecoveryDisconnect()
            }
        })
    #expect(result.issue == .route && !result.recovered && result.localStopSucceeded == false)
    #expect(events.contains { $0.0 == "recoveryStop" && $0.1 == "failed" })
    #expect(events.contains { $0.0 == "incident" && $0.1 == "cleanup" })
    #expect(events.contains { $0.0 == "recoveryIdle" && $0.1 == "unavailable" })
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t40PhysicalRecoveryStopFailureIsCleanup() throws {
    let fixture = BridgeFixture()
    fixture.silent.failStop = true
    var events: [(String, String)] = []
    let result = try fixture.transport().runRecovery(
        event: { events.append(($0, $1)) }, cancelled: { false }, body: { _ in })
    #expect(result.issue == .cleanup && !result.recovered && result.localStopSucceeded == false)
    #expect(events.contains { $0.0 == "recoveryStop" && $0.1 == "failed" })
    #expect(!events.contains { $0.0 == "recoveryStop" && $0.1 == "succeeded" })
    #expect(events.contains { $0.0 == "recoveryStopFailure" && $0.1 == "role=aOutput status=-13" })
    #expect(events.contains { $0.0 == "recoveryStopFailure" && $0.1 == "role=bOutput status=-13" })
    #expect(!events.contains { $0.1.contains("stop:") })
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 && $0.lane == nil })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 && $0.voice == nil })
    #expect(fixture.renderedA.isEmpty && fixture.renderedB.isEmpty)
}

@Test func t40PhysicalRecoveryRejectsConnectDuringAndAfterHandoff() throws {
    for microphones in [false, true] {
        let fixture = BridgeFixture()
        var retained: (any VoiceTransport)?
        var patch: VoicePatch?
        let result = try fixture.transport().runRecovery(
            event: { _, _ in }, cancelled: { false },
            body: { transport in
                retained = transport
                let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                patch = value
                try transport.connect(value, microphones: microphones)
            })
        #expect(result.issue != nil && result.localStopSucceeded == true)
        if let retained, let patch {
            #expect(patch.aToB.snapshot().invalidated && patch.bToA.snapshot().invalidated)
            #expect(throws: VoiceTransportFailure.self) { try retained.connect(patch, microphones: microphones) }
        }
        #expect(fixture.sessions.allSatisfy { $0.lane == nil && !$0.running })
        #expect(fixture.silent.sinks.allSatisfy { $0.voice == nil && !$0.running })
        #expect(fixture.renderedA.isEmpty && fixture.renderedB.isEmpty)
    }
}

@Test func t40PhysicalRecoveryCancellationStopsAllPaths() throws {
    let fixture = BridgeFixture()
    var cancelled = false
    #expect(throws: IndependentCapture.Problem.self) {
        try fixture.transport().runRecovery(
            event: { _, _ in }, cancelled: { cancelled },
            body: { transport in
                cancelled = true
                try transport.poll()
            })
    }
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 && $0.lane == nil })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 && $0.voice == nil })
    #expect(fixture.renderedA.isEmpty && fixture.renderedB.isEmpty)
}

@Test func t40PhysicalRecoveryLegacyEncodingOmitsStopEvidence() throws {
    let fixture = BridgeFixture()
    let result = try fixture.transport().runBridge(
        event: { _, _ in }, cancelled: { false }, body: { _ in })
    let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
    #expect(result.localStopSucceeded == nil && object["localStopSucceeded"] == nil)
}
