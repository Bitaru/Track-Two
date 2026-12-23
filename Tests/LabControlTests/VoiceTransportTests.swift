import ConversationCore
import Testing

@testable import LabControl

@Test func voicePreflightHandsOffBothOrdersWithoutRestart() throws {
    for order in [StagedOrder.ab, .ba] {
        let fixture = SilentTrialFixture()
        var calls = 0
        var patch: VoicePatch?
        let report = try fixture.trial().runVoice(
            order: order, event: fixture.event, cancelled: { false },
            body: { transport in
                calls += 1
                #expect(fixture.phase == "both")
                #expect(fixture.adapter.sessions.count == 2)
                #expect(fixture.adapter.sessions.allSatisfy { $0.running && $0.starts == 1 })
                #expect(fixture.sinks.count == 2)
                #expect(fixture.sinks.allSatisfy { $0.running && $0.starts == 1 && $0.stops == 0 })
                let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                patch = value
                try transport.connect(value, microphones: false)
                let sinkA = fixture.sinks.first { $0.id == fixture.endpoints["aOutput"]?.deviceID }
                let sinkB = fixture.sinks.first { $0.id == fixture.endpoints["bOutput"]?.deviceID }
                #expect(sinkA?.voice === value.output(destinationA: true))
                #expect(sinkB?.voice === value.output(destinationA: false))
                transport.sleep(0.5)
                try transport.poll()
            })
        #expect(calls == 1 && report.stage == .second && report.finding == nil)
        #expect(report.issue == nil && report.recovered)
        #expect(report.transitions.map(\.stage) == [.anchor, .baseline, .first, .both])
        #expect(fixture.sinks.allSatisfy { $0.stops == 1 && !$0.running })
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
        #expect(patch?.aToB.snapshot().invalidated == true)
        #expect(patch?.bToA.snapshot().invalidated == true)
    }
}

@Test func voicePreflightFailureNeverCallsBody() throws {
    let fixture = SilentTrialFixture()
    fixture.lostBaseline = true
    var called = false
    let report = try fixture.trial().runVoice(
        order: .ba, event: fixture.event, cancelled: { false }, body: { _ in called = true })
    #expect(!called && report.finding != nil && report.stage == .baseline)
    #expect(fixture.sinks.isEmpty && fixture.adapter.sessions.allSatisfy { !$0.running })
}

@Test func voiceBodyErrorsAndCancellationCleanUp() throws {
    for cancel in [false, true] {
        let fixture = SilentTrialFixture()
        var cancelled = false
        var patch: VoicePatch?
        do {
            _ = try fixture.trial().runVoice(
                order: .ab, event: fixture.event, cancelled: { cancelled },
                body: { transport in
                    let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                    patch = value
                    try transport.connect(value, microphones: false)
                    if cancel {
                        cancelled = true
                        try transport.poll()
                    } else {
                        throw SilentTrialEventError.rejected
                    }
                })
            Issue.record("Expected body failure")
        } catch {
            if cancel {
                #expect(error is IndependentCapture.Problem)
            } else {
                #expect(error is SilentTrialEventError)
            }
        }
        #expect(patch?.aToB.snapshot().invalidated == true)
        #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
    }
}

@Test func voiceTransportRejectsPreviousGeneration() throws {
    let first = SilentTrialFixture()
    var oldPatch: VoicePatch?
    _ = try first.trial().runVoice(
        order: .ab, event: first.event, cancelled: { false },
        body: { transport in
            let patch = try VoicePatch(routes: transport.routes, limitSeconds: 1)
            oldPatch = patch
            try transport.connect(patch, microphones: false)
        })
    let second = SilentTrialFixture()
    let report = try second.trial().runVoice(
        order: .ab, event: second.event, cancelled: { false },
        body: { transport in
            guard let oldPatch else { throw SilentTrialEventError.rejected }
            try transport.connect(oldPatch, microphones: false)
        })
    #expect(report.issue == .format)
    #expect(second.sinks.allSatisfy { $0.voice == nil && !$0.running })
}

@Test func voiceTransportPropagatesHeartbeatFailureAfterCleanup() throws {
    let fixture = SilentTrialFixture()
    var inBody = false
    #expect(throws: SilentTrialEventError.self) {
        try fixture.trial().runVoice(
            order: .ab,
            event: { kind, detail in
                fixture.event(kind, detail)
                if inBody && kind == "progress" { throw SilentTrialEventError.rejected }
            }, cancelled: { false },
            body: { transport in
                inBody = true
                transport.sleep(2)
                try transport.poll()
            })
    }
    #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
}

@Test func voiceTransportAcceptsJitterAndExpiresAfterScope() throws {
    let fixture = SilentTrialFixture()
    var retained: (any VoiceTransport)?
    let report = try fixture.trial().runVoice(
        order: .ab, event: fixture.event, cancelled: { false },
        body: { transport in
            retained = transport
            fixture.routeObservations = 0
            for index in 0..<90 {
                transport.sleep(index.isMultiple(of: 2) ? 0.011 : 0.017)
                try transport.poll()
            }
            #expect(fixture.routeObservations < 120)
        })
    #expect(report.issue == nil && report.recovered)
    #expect(throws: (any Error).self) { try retained?.poll() }
}

@Test func voiceTransportInvalidatesBothLanesWhenOneFails() throws {
    let fixture = SilentTrialFixture()
    var patch: VoicePatch?
    let report = try fixture.trial().runVoice(
        order: .ab, event: fixture.event, cancelled: { false },
        body: { transport in
            let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
            patch = value
            try transport.connect(value, microphones: false)
            value.aToB.invalidate()
            try transport.poll()
        })
    #expect(report.issue != nil)
    #expect(patch?.bToA.snapshot().invalidated == true)
}

@Test func voiceTransportStopsOnRouteOrProgressLoss() throws {
    for fault in 0..<6 {
        let fixture = SilentTrialFixture()
        var patch: VoicePatch?
        let report = try fixture.trial().runVoice(
            order: .ab, event: fixture.event, cancelled: { false },
            body: { transport in
                let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                patch = value
                try transport.connect(value, microphones: false)
                switch fault {
                case 0: fixture.routeRate = 44_100
                case 1: fixture.routeAlive = false
                case 2: fixture.routeUIDChanged = true
                case 3: fixture.defaultChanged = true
                case 4: fixture.stale = true
                default: fixture.adapter.sleep(0.5)
                }
                if fault == 4 { transport.sleep(0.25) }
                try transport.poll()
            })
        #expect(report.issue != nil && report.stage == .second, "Fault \(fault)")
        #expect(patch?.aToB.snapshot().invalidated == true, "Fault \(fault)")
        #expect(fixture.sinks.allSatisfy { !$0.running }, "Fault \(fault)")
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running }, "Fault \(fault)")
    }
}
