import ConversationCore
import Testing

@testable import LabControl

final class ConversationSwitchFixture {
    let bridge = BridgeFixture()
    var defaults = AudioDefaults(input: 11, output: 13, systemOutput: 12)
    var owner: Int32 = 2
    var unexpectedWorkerOutput = false
    var events: [(String, String)] = []
    lazy var release = ListeningRelease(processes: { [unowned self] in
        let running = self.bridge.silent.sinks.filter(\.running).map(\.id)
        let devices = self.unexpectedWorkerOutput ? [self.defaults.output] : running
        return [
            .init(pid: 1, runningOutput: !devices.isEmpty, devices: devices),
            .init(pid: self.owner, runningOutput: true, devices: [self.defaults.output])
        ]
    }, ownPID: 1)

    func segment(conversation: Bool, body: () throws -> Void) throws -> OutputPreflight {
        events.removeAll()
        bridge.defaultsOverride = { [unowned self] in self.defaults }
        let transport = try bridge.transport()
        transport.routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { _ in .media })
        transport.routes.playbackHidden = { _ in false }
        return try transport.runListening(
            options: .init(conversation: conversation, readiness: .init(), release: release),
            event: { self.events.append(($0, $1)) }, cancelled: { false }, body: { _ in try body() })
    }

    func switchFrom(conversation: Bool) throws {
        do {
            _ = try segment(conversation: conversation) {
                #expect(bridge.silent.sinks.filter(\.running).count == 2)
                #expect(bridge.sessions.filter(\.running).count == (conversation ? 2 : 0))
                bridge.silent.externalOutput = defaults.output
                throw IndependentCapture.Problem.cancelled
            }
            Issue.record("Expected a clean mode change")
        } catch IndependentCapture.Problem.cancelled {
            #expect(events.contains { $0.0 == "released" && $0.1.contains("another process") })
            #expect(bridge.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
            #expect(bridge.sessions.allSatisfy { !$0.running && $0.stops == 1 })
        }
    }
}

@Test func t60SharedReleaseCreditsOnlyFreshContinuity() throws {
    for stale in [false, true] {
        let fixture = ConversationSwitchFixture()
        try fixture.switchFrom(conversation: false)
        if stale { fixture.bridge.sleep(0.3) }
        let result = try fixture.segment(conversation: true) {}
        #expect(result.issue == nil && result.recovered)
        #expect(fixture.events.contains { $0.0 == "readiness" } == stale)
    }
}

@Test func t60SharedReleaseGoingIdleRequiresFreshReadiness() throws {
    let fixture = ConversationSwitchFixture()
    try fixture.switchFrom(conversation: false)
    fixture.bridge.silent.externalOutput = nil
    let result = try fixture.segment(conversation: true) {}
    #expect(result.issue == nil && result.recovered)
    #expect(fixture.events.contains { $0.0 == "readiness" })
}

@Test func t60ConversationSwitchWhilePlayerKeepsDefaultOutput() throws {
    for output in [UInt32(13), 12] {
        let fixture = ConversationSwitchFixture()
        if output == 12 { fixture.defaults = .init(input: 10, output: 12, systemOutput: 13) }
        let capture = T60SessionCapture()
        try MacAudioSession.withContinuousCapture(capture) { _ in
            try fixture.switchFrom(conversation: false)
            try fixture.switchFrom(conversation: true)
            let result = try fixture.segment(conversation: false) {
                #expect(capture.starts == 1 && capture.stops == 0)
                #expect(fixture.bridge.sessions.allSatisfy { !$0.running })
                #expect(fixture.bridge.silent.sinks.filter(\.running).count == 2)
            }
            #expect(result.issue == nil && result.recovered)
            #expect(fixture.bridge.silent.sinks.count == 6)
            #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        }
        #expect(capture.starts == 1 && capture.stops == 1)
    }
}

@Test func t60ConversationRefusalBeforeOpeningIsNotAFailedRelease() throws {
    enum Fault: CaseIterable { case cold, owner, worker, input, peer, defaults, format, lostContinuity }
    for fault in Fault.allCases {
        let fixture = ConversationSwitchFixture()
        let bridge = fixture.bridge
        if fault != .cold { try fixture.switchFrom(conversation: false) }
        switch fault {
        case .cold: bridge.silent.externalOutput = 13
        case .owner: fixture.owner = 3
        case .worker: fixture.unexpectedWorkerOutput = true
        case .input: bridge.silent.busyInput = true
        case .peer: bridge.silent.externalOutput = 12
        case .defaults: fixture.defaults = .init(input: 10, output: 13, systemOutput: 12)
        case .format: bridge.silent.routeRate = 44_100
        case .lostContinuity:
            bridge.silent.externalOutput = nil
            bridge.onSleep = { [unowned bridge] in bridge.silent.externalOutput = 13 }
        }
        let result = try fixture.segment(conversation: true) { Issue.record("Opened an unsafe route: \(fault)") }
        #expect(result.recovered && result.issue == (fault == .format ? .format : .route))
        #expect(bridge.sessions.isEmpty && result.starts.isEmpty)
        #expect(fixture.events.contains { $0.0 == "routeFailure" && $0.1 == (fault == .format ? "format" : "busy") })
        #expect(!fixture.events.contains { ["stopped", "released", "releaseFailure"].contains($0.0) })
        let (_, message) = ListeningOperation.preflightFailure(issue: result.issue, recovered: result.recovered)
        #expect(!message.contains(ListeningSelection.Feedback.releaseWarning))
    }
}

@Test func t60FailedStopNeverAuthorizesConversationSwitch() throws {
    let fixture = ConversationSwitchFixture()
    fixture.bridge.silent.failStop = true
    let result = try fixture.segment(conversation: false) {
        fixture.bridge.silent.externalOutput = 13
        throw IndependentCapture.Problem.cancelled
    }
    #expect(result.issue == .cleanup && !result.recovered)
    #expect(fixture.bridge.silent.sinks.allSatisfy { $0.stops == 1 })
    let (_, message) = ListeningOperation.preflightFailure(issue: result.issue, recovered: result.recovered)
    #expect(message.contains(ListeningSelection.Feedback.releaseWarning))
    let next = try fixture.segment(conversation: true) { Issue.record("Reused a failed release") }
    #expect(next.issue == .route && fixture.bridge.sessions.isEmpty)
}

@Test func t60ContinuousCaptureClosesOnSuccessAndFailure() throws {
    enum Failure: Error { case body }
    let capture = T60SessionCapture()
    let value = try MacAudioSession.withContinuousCapture(capture) { leased in
        #expect(leased === capture)
        #expect(capture.starts == 1 && capture.stops == 0)
        return 42
    }
    #expect(value == 42 && capture.starts == 1 && capture.stops == 1)

    let failed = T60SessionCapture()
    #expect(throws: Failure.body) {
        try MacAudioSession.withContinuousCapture(failed) { _ in throw Failure.body }
    }
    #expect(failed.starts == 1 && failed.stops == 1)

    let startFailed = T60SessionCapture()
    startFailed.startFailure = .permission
    #expect(throws: MacAudioCaptureError.permission) {
        try MacAudioSession.withContinuousCapture(startFailed) { _ in Issue.record("Unexpected lease") }
    }
    #expect(startFailed.starts == 1 && startFailed.stops == 1)

    let cleanupFailed = T60SessionCapture()
    cleanupFailed.stopFailure = .cleanup("close", -1)
    #expect(throws: MacAudioCaptureError.cleanup("close", -1)) {
        try MacAudioSession.withContinuousCapture(cleanupFailed) { _ in throw Failure.body }
    }
    #expect(cleanupFailed.starts == 1 && cleanupFailed.stops == 1)
}

@Test func t60StopPreservesRecoveredPreflightIncidents() throws {
    let input = InputFailure(stage: .inputB, role: .bInput, reason: .formatChanged,
                             bInput: .init(sampleBuffers: 6, frames: 2_880), formatIssue: .unstable)
    for (issue, failure) in [(SilentIssue?.some(.route), InputFailure?.none),
                             (.some(.timing), nil), (nil, .some(input))] {
        let capture = T60SessionCapture()
        let transport = T60SessionTransport(capture)
        var stopped = false
        do {
            _ = try MacAudioSession(conversation: false).runCapture(
                capture, callbacks: .init(mix: { ListeningMix() }, started: {}, cancelled: { stopped }),
                setup: { _, body in
                    try body(transport)
                    stopped = true
                    return OutputPreflight(synthetic: true, starts: [], issue: issue,
                                           recovered: true, inputFailure: failure)
                }, authorize: {})
            Issue.record("Expected preflight failure")
        } catch let result as MacAudioSession.PreflightFailure {
            #expect(result.issue == issue && result.recovered && result.inputFailure == failure)
        }
        #expect(capture.starts == 1 && capture.stops == 1)
    }
}

@Test func t60StopPreservesCleanCancellation() throws {
    let capture = T60SessionCapture()
    let transport = T60SessionTransport(capture)
    var stopped = false
    #expect(throws: IndependentCapture.Problem.self) {
        try MacAudioSession(conversation: false).runCapture(
            capture, callbacks: .init(mix: { ListeningMix() }, started: {}, cancelled: { stopped }),
            setup: { _, body in
                try body(transport)
                stopped = true
                return OutputPreflight(synthetic: true, starts: [], issue: nil, recovered: true)
            }, authorize: {})
    }
    #expect(capture.starts == 1 && capture.stops == 1)
}

@Test func t60StopDuringReleaseRetainsRouteIncident() throws {
    let fixture = BridgeFixture()
    var defaults = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    fixture.defaultsOverride = { defaults }
    let transport = try fixture.transport()
    transport.routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { _ in .media })
    transport.routes.playbackHidden = { _ in false }
    var stopped = false
    let result = try transport.runListening(
        options: .init(conversation: false, readiness: .init(), release: .init(processes: { [] }, ownPID: 1)),
        event: { kind, _ in
            if kind == "stopped" {
                defaults = .init(input: 10, output: 99, systemOutput: 12)
                stopped = true
            }
        }, cancelled: { stopped }, body: { _ in })
    #expect(stopped && result.issue == .route && result.recovered)
}
