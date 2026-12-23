import ConversationCore
import Testing

@testable import LabControl

private final class PlaybackReleaseFixture {
    let bridge = BridgeFixture()
    var defaults = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    var events: [(String, String)] = []

    func transport() throws -> OutputTransport {
        bridge.defaultsOverride = { self.defaults }
        let transport = try bridge.transport()
        transport.routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { _ in .media })
        transport.routes.playbackHidden = { _ in false }
        return transport
    }

    var options: OutputTransport.Listening {
        .init(conversation: false, readiness: .init(), release: .init(processes: { [] }, ownPID: 1))
    }

    func record(_ kind: String, _ detail: String) { events.append((kind, detail)) }
}

@Test func t60PlaybackReleaseStartupFailureCanStillConfirmIdle() throws {
    let fixture = PlaybackReleaseFixture()
    fixture.bridge.onSinkStart = { _ in
        fixture.defaults = .init(input: 10, output: 99, systemOutput: 12)
    }
    let result = try fixture.transport().runListening(
        options: fixture.options, event: fixture.record, cancelled: { false },
        body: { _ in Issue.record("Unexpected handoff") })
    #expect(result.issue == .route && result.recovered)
    #expect(fixture.events.contains { $0.0 == "routeFailure" })
    #expect(fixture.events.contains { $0.0 == "released" })
    #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t60PlaybackReleaseActiveFailureCanStillConfirmIdle() throws {
    let fixture = PlaybackReleaseFixture()
    let result = try fixture.transport().runListening(
        options: fixture.options, event: fixture.record, cancelled: { false }, body: { transport in
            fixture.defaults = .init(input: 10, output: 99, systemOutput: 12)
            try transport.poll()
        })
    #expect(result.issue == .route && result.recovered)
    #expect(fixture.events.contains { $0.0 == "released" })
}

@Test func t60PlaybackReleaseCleanupOnlyDriftFailsWithIdleConfirmed() throws {
    let fixture = PlaybackReleaseFixture()
    let result = try fixture.transport().runListening(
        options: fixture.options, event: { kind, detail in
            fixture.record(kind, detail)
            if kind == "stopped" { fixture.defaults = .init(input: 10, output: 99, systemOutput: 12) }
        }, cancelled: { false }, body: { _ in })
    #expect(result.issue == .route && result.recovered)
    #expect(fixture.events.contains { $0.0 == "cleanupRouteFailure" })
    #expect(fixture.events.contains { $0.0 == "released" })
}

@Test func t60PlaybackReleaseDiagnosticFailureStillStopsSinks() throws {
    enum Failure: Error { case event }
    let fixture = PlaybackReleaseFixture()
    let transport = try fixture.transport()
    #expect(throws: Failure.event) {
        try transport.runListening(
            options: fixture.options, event: { kind, detail in
                if kind == "playbackStage" && detail == "startA" { throw Failure.event }
            }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
    }
    #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    #expect(transport.routes.playback == nil)
}

@Test func t60PlaybackReleaseStageBoundaryDriftIsRouteFailure() throws {
    let fixture = PlaybackReleaseFixture()
    let result = try fixture.transport().runListening(
        options: fixture.options, event: { kind, detail in
            fixture.record(kind, detail)
            if kind == "playbackStage" && detail == "startB" {
                fixture.defaults = .init(input: 10, output: 99, systemOutput: 12)
            }
        }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
    #expect(result.issue == .route && result.recovered)
    #expect(fixture.events.contains { $0.0 == "released" })
}

@Test func t60PlaybackReleaseCancellationAtStartStageDoesNotStartSink() throws {
    let fixture = PlaybackReleaseFixture()
    var cancelled = false
    var starts = 0
    fixture.bridge.onSinkStart = { _ in starts += 1 }
    #expect(throws: IndependentCapture.Problem.self) {
        try fixture.transport().runListening(
            options: fixture.options, event: { kind, detail in
                if kind == "playbackStage" && detail == "startA" { cancelled = true }
            }, cancelled: { cancelled }, body: { _ in Issue.record("Unexpected handoff") })
    }
    #expect(starts == 0)
    #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running })
}

@Test func t60PlaybackReleaseCancellationAtActiveNeverHandsOff() throws {
    let fixture = PlaybackReleaseFixture()
    var cancelled = false
    #expect(throws: IndependentCapture.Problem.self) {
        try fixture.transport().runListening(
            options: fixture.options, event: { kind, detail in
                if kind == "playbackStage" && detail == "active" { cancelled = true }
            }, cancelled: { cancelled }, body: { _ in Issue.record("Unexpected handoff") })
    }
    #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t60PlaybackReleaseStopFailureIsNotReportedAsSuccess() throws {
    let fixture = PlaybackReleaseFixture()
    fixture.bridge.silent.failStop = true
    let result = try fixture.transport().runListening(
        options: fixture.options, event: fixture.record, cancelled: { false }, body: { _ in })
    #expect(result.issue == .cleanup && !result.recovered)
    #expect(fixture.events.contains { $0.0 == "stopped" && $0.1.contains("failed") })
    #expect(fixture.events.contains { $0.0 == "released" })
}
