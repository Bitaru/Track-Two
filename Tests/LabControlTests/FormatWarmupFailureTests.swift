import Testing

@testable import LabControl

@Test func t40FormatRealPendingCaptureFailures() throws {
    let cases: [(FormatWarmupFixture.Pattern, (InputFailure.Reason, CaptureFormatIssue?))] = [
        (.churn, (.formatChanged, .unstable)),
        (.lateSignal, (.formatChanged, .unstable)),
        (.noFrames, (.noProgress, nil)),
        (.noSignal, (.noSignal, nil)),
        (.stall, (.noProgress, nil)),
        (.unsupported, (.formatChanged, .unsupportedLayout)),
        (.malformed, (.formatChanged, .malformedBuffer)),
        (.changedAfterLock, (.formatChanged, .changed)),
        (.malformedAfterLock, (.formatChanged, .malformedBuffer))
    ]
    for (pattern, expected) in cases {
        let fixture = FormatWarmupFixture(pattern)
        defer { fixture.clear() }
        var incident: Double?
        var handedOff = false
        let result = try fixture.transport().runRecovery(
            event: { kind, _ in if kind == "incident" { incident = fixture.now() } },
            cancelled: { false }, body: { _ in handedOff = true })
        let failure = try #require(result.inputFailure)
        let session = try #require(fixture.sessions.first)
        let elapsed = try #require(incident) - session.started
        #expect(!handedOff)
        #expect(result.issue == (expected.0 == .formatChanged ? .format : .input))
        #expect(failure.stage == .inputB && failure.role == .bInput)
        #expect(failure.reason == expected.0 && failure.formatIssue == expected.1)
        if pattern == .noFrames { #expect(failure.bInput.frames == 0) }
        if pattern == .noSignal { #expect(failure.bInput.frames > 0 && failure.bInput.nonzeroSamples == 0) }
        if pattern == .churn || pattern == .lateSignal { #expect(failure.bInput.nonzeroSamples > 0) }
        #expect(elapsed <= 3.01)
        if pattern == .churn || pattern == .lateSignal || pattern == .noSignal {
            #expect(elapsed >= 2.99)
        }
        #expect(result.starts.isEmpty && fixture.bridge.silent.sinks.isEmpty)
        #expect(fixture.bridge.sessions.allSatisfy { !$0.running && $0.stops == 1 && $0.lane == nil })
    }
}

private func formatPendingReady(_ fixture: FormatWarmupFixture) -> Bool {
    guard let session = fixture.sessions.first, session.uid == SimulatedAdapter.secondUID else { return false }
    return session.running && !session.frozen && fixture.now() - session.started >= 0.3
        && session.polls.contains { !$0.frozen && $0.frames > 0 }
}

private func formatPendingReleased(_ fixture: FormatWarmupFixture) throws -> FormatWarmupSession {
    #expect(fixture.sessions.count == 1 && fixture.bridge.sessions.count == 1)
    let session = try #require(fixture.sessions.first)
    let base = try #require(fixture.bridge.sessions.first)
    #expect(session.uid == SimulatedAdapter.secondUID && base.uid == SimulatedAdapter.secondUID)
    #expect(session.polls.contains { !$0.frozen && $0.frames > 0 })
    #expect(!session.frozen && !session.running && session.acceptedAtAttach == nil)
    #expect(!base.running && base.stops == 1 && base.lane == nil)
    #expect(fixture.bridge.silent.sinks.isEmpty)
    return session
}

@Test func t40FormatPendingRouteDriftStopsBeforeOutput() throws {
    for identity in [false, true] {
        let fixture = FormatWarmupFixture(.noSignal)
        defer { fixture.clear() }
        let pump = fixture.bridge.onSleep
        var injected: Double?
        fixture.bridge.onSleep = { [unowned fixture] in
            pump()
            if injected == nil && formatPendingReady(fixture) {
                injected = fixture.now()
                if identity {
                    fixture.bridge.silent.routeUIDChanged = true
                } else {
                    fixture.bridge.silent.routeAlive = false
                }
            }
        }
        var incident: Double?
        var handedOff = false
        let result = try fixture.transport().runBridge(
            event: { kind, detail in
                if kind == "incident" && detail == "route" && incident == nil { incident = fixture.now() }
            }, cancelled: { false }, body: { _ in handedOff = true })
        let session = try formatPendingReleased(fixture)
        let injection = try #require(injected)
        let routeIncident = try #require(incident)
        #expect(injection - session.started >= 0.3)
        #expect(routeIncident >= injection && routeIncident - session.started < 3)
        #expect(!handedOff && result.issue == .route && !result.recovered)
        #expect(result.starts.isEmpty)
    }
}

@Test func t40FormatPendingCancellationReleasesCapture() throws {
    let fixture = FormatWarmupFixture(.noSignal)
    defer { fixture.clear() }
    var cancelledAt: Double?
    var handedOff = false
    do {
        _ = try fixture.transport().runListening(
            options: .init(conversation: true, readiness: .init(), release: .strict),
            event: { _, _ in }, cancelled: {
                if cancelledAt == nil && formatPendingReady(fixture) { cancelledAt = fixture.now() }
                return cancelledAt != nil
            }, body: { _ in handedOff = true })
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {
        // Expected cancellation during provisional capture.
    }
    let session = try formatPendingReleased(fixture)
    let cancellation = try #require(cancelledAt)
    #expect(cancellation - session.started >= 0.3 && cancellation - session.started < 3)
    #expect(!handedOff)
}
