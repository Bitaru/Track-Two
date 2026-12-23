import ConversationCore
import Testing

@testable import LabControl

private final class T40Clock {
    enum Fault { case none, frozen, backward, jump, nonfinite }
    var fault: Fault = .none
    var frozen = 0.0
    var sleeps = 0

    func activate(_ fault: Fault, at time: Double) {
        self.fault = fault
        frozen = time
        sleeps = 0
    }
}

private struct T40ClockAdapter: IndependentAdapter {
    let base: any IndependentAdapter
    let clock: T40Clock

    func makeSession(uid: String) throws -> any IndependentSession { try base.makeSession(uid: uid) }
    func now() -> Double {
        if clock.sleeps > 2500 { return clock.frozen + 20 }
        switch clock.fault {
        case .none: return base.now()
        case .frozen: return clock.frozen
        case .backward: return clock.frozen - Double(clock.sleeps) * 0.1
        case .jump: return clock.frozen + (clock.sleeps > 0 ? 1 : 0)
        case .nonfinite: return .nan
        }
    }
    func sleep(_ seconds: Double) {
        clock.sleeps += 1
        base.sleep(seconds)
    }
}

private func t40Trial(_ fixture: SilentTrialFixture, _ clock: T40Clock) throws -> SilentTrial {
    let original = try fixture.trial()
    return SilentTrial(
        endpoints: original.endpoints,
        adapter: T40ClockAdapter(base: original.adapter, clock: clock),
        isolation: original.isolation, routes: original.routes, makeSink: original.makeSink)
}

@Test func t40WarmupClockFaultStopsAndReportsTimingAndCleanup() throws {
    for fault in [T40Clock.Fault.frozen, .backward, .jump, .nonfinite] {
        let fixture = SilentTrialFixture()
        let clock = T40Clock()
        let trial = try t40Trial(fixture, clock)
        let report = try trial.run(
            order: .ab,
            event: { kind, detail in
                fixture.event(kind, detail)
                if kind == "silentStage" && detail == "anchor" {
                    clock.activate(fault, at: fixture.adapter.now())
                }
            }, cancelled: { false })
        #expect(report.issue == .timing)
        #expect(!report.recovered)
        #expect(clock.sleeps <= 2500)
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
        #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

@Test func t40ActiveSoloClockFaultInvalidatesPatchAndRejectsReactivation() throws {
    for fault in [T40Clock.Fault.frozen, .backward, .jump, .nonfinite] {
        let fixture = SilentTrialFixture()
        let clock = T40Clock()
        let trial = try t40Trial(fixture, clock)
        var retained: (any VoiceTransport)?
        var patch: VoicePatch?
        let report = try trial.runVoice(
            order: .ab, event: fixture.event, cancelled: { false },
            body: { transport in
                retained = transport
                let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                patch = value
                try transport.connect(value, microphones: false)
                clock.activate(fault, at: fixture.adapter.now())
                transport.sleep(0.5)
                try transport.poll()
            })
        #expect(report.issue == .timing && !report.recovered)
        #expect(patch?.aToB.snapshot().invalidated == true)
        #expect(patch?.bToA.snapshot().invalidated == true)
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
        #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        if let retained, let patch {
            #expect(throws: VoiceTransportFailure.self) { try retained.connect(patch, microphones: false) }
            #expect(patch.aToB.snapshot().invalidated && patch.bToA.snapshot().invalidated)
        }
    }
}

@Test func t40SoloCancellationInvalidatesBeforeBoundedIdleFailure() throws {
    let fixture = SilentTrialFixture()
    fixture.idleDelay = 20
    var cancelled = false
    var patch: VoicePatch?
    #expect(throws: IndependentCapture.Problem.self) {
        try fixture.trial().runVoice(
            order: .ab, event: fixture.event, cancelled: { cancelled },
            body: { transport in
                let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                patch = value
                try transport.connect(value, microphones: false)
                cancelled = true
                transport.sleep(0.1)
                try transport.poll()
            })
    }
    #expect(patch?.aToB.snapshot().invalidated == true)
    #expect(patch?.bToA.snapshot().invalidated == true)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
    #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    #expect(fixture.adapter.now() < 60)
}

@Test func t40CleanupIdleTimeoutPreservesOriginalIssue() throws {
    let fixture = SilentTrialFixture()
    fixture.idleDelay = 20
    let report = try fixture.trial().runVoice(
        order: .ab, event: fixture.event, cancelled: { false },
        body: { transport in
            let patch = try VoicePatch(routes: transport.routes, limitSeconds: 1)
            try transport.connect(patch, microphones: false)
            fixture.routeAlive = false
            try transport.poll()
        })
    #expect(report.issue == .route && !report.recovered)
    #expect(fixture.adapter.now() < 60)
    #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t40DuplicateCleanupStopsEachResourceOnce() throws {
    let fixture = SilentTrialFixture()
    let trial = try fixture.trial()
    let state = try SilentTrialState(trial: trial, order: .ab, event: fixture.event, cancelled: { false })
    let sink = SilentTrialSink(id: 12, fixture: fixture)
    state.sinkA = sink
    state.cleanup()
    state.cleanup()
    #expect(sink.stops == 1)
    #expect(state.sinkA == nil && state.anchor == nil && state.peer == nil)
}
