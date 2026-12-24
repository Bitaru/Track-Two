import ConversationCore
import Foundation
import Testing

@testable import LabControl

final class ConversationSwitchFixture {
    let bridge = BridgeFixture()
    var defaults = AudioDefaults(input: 11, output: 13, systemOutput: 12)
    var owner: Int32 = 2
    var unexpectedWorkerOutput = false
    var voiceOutput: UInt32?
    var hiddenOutput: UInt32?
    var events: [(String, String)] = []
    var processObservations: (() throws -> [ListeningRelease.ProcessObservation])?
    var onEvent: (String, String) -> Void = { _, _ in }
    var isCancelled: () -> Bool = { false }
    lazy var release = ListeningRelease(processes: { [unowned self] in
        if let processObservations = self.processObservations { return try processObservations() }
        let running = self.bridge.silent.sinks.filter(\.running).map(\.id)
        let devices = self.unexpectedWorkerOutput ? [self.defaults.output] : running
        return [
            .init(pid: 1, runningOutput: !devices.isEmpty, devices: devices),
            .init(pid: self.owner, runningOutput: true, devices: [self.defaults.output])
        ]
    }, ownPID: 1)

    func segment(conversation: Bool, body: () throws -> Void) throws -> OutputPreflight {
        try segmentTransport(conversation: conversation) { _ in try body() }
    }

    func segmentTransport(
        conversation: Bool, body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight {
        events.removeAll()
        bridge.defaultsOverride = { [unowned self] in self.defaults }
        let transport = try bridge.transport()
        transport.routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { [unowned self] id in
            id == self.voiceOutput ? .voice : .media
        })
        transport.routes.playbackHidden = { [unowned self] in $0 == self.hiddenOutput }
        return try transport.runListening(
            options: .init(conversation: conversation, readiness: .init(), release: release),
            event: { self.events.append(($0, $1)); self.onEvent($0, $1) },
            cancelled: { self.isCancelled() }, body: body)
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

@Test func t62MovedReleaseRevalidatesBeforeConversation() throws {
    for warmup in [false, true] {
        for fromB in [false, true] {
            for idle in [false, true] {
                let fixture = ConversationSwitchFixture()
                fixture.defaults = .init(input: fromB ? 11 : 10, output: fromB ? 13 : 12, systemOutput: 13)
                let target = AudioDefaults(input: fromB ? 10 : 11, output: fromB ? 12 : 13, systemOutput: 13)
                if warmup {
                    var changed = false
                    fixture.bridge.onSinkStart = { [unowned fixture] _ in
                        if !changed { changed = true; fixture.defaults = target }
                    }
                }
                do {
                    _ = try fixture.segmentTransport(conversation: false) { transport in
                        if !warmup {
                            fixture.defaults = target
                            try transport.poll()
                            transport.sleep(0.6)
                            try transport.poll()
                        }
                        fixture.bridge.silent.externalOutput = idle ? nil : target.output
                        throw IndependentCapture.Problem.cancelled
                    }
                    Issue.record("Expected cancellation")
                } catch IndependentCapture.Problem.cancelled {}
                #expect(fixture.events.contains { $0.0 == "released" })
                fixture.bridge.onSinkStart = { _ in }
                let started = fixture.bridge.now()
                let result = try fixture.segment(conversation: true) {}
                #expect(result.issue == nil && result.recovered)
                #expect(fixture.bridge.now() - started >= 0.5)
                #expect(fixture.events.contains { $0.0 == "readiness" })
            }
        }
    }
}

@Test func t62MovedReleaseRejectsChangedNewGraph() throws {
    enum Fault: CaseIterable { case owner, pair, visibility, defaults, format, idleBeforeRelease, idleAfterRelease }
    for fault in Fault.allCases {
        let fixture = ConversationSwitchFixture()
        fixture.defaults = .init(input: 11, output: 13, systemOutput: 13)
        do {
            _ = try fixture.segmentTransport(conversation: false) { transport in
                fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
                try transport.poll()
                transport.sleep(0.6)
                try transport.poll()
                fixture.bridge.silent.externalOutput = fault == .idleBeforeRelease ? nil : 12
                throw IndependentCapture.Problem.cancelled
            }
            Issue.record("Expected cancellation")
        } catch IndependentCapture.Problem.cancelled {}
        switch fault {
        case .owner: fixture.owner = 3
        case .pair: fixture.bridge.silent.routeUIDChanged = true
        case .visibility: fixture.hiddenOutput = 13
        case .defaults: fixture.defaults = .init(input: 11, output: 13, systemOutput: 13)
        case .idleBeforeRelease, .idleAfterRelease:
            fixture.bridge.silent.externalOutput = nil
            fixture.defaults = .init(input: 10, output: 90, systemOutput: 13)
        case .format: fixture.bridge.silent.routeRate = 44_100
        }
        let result = try fixture.segment(conversation: true) { Issue.record("Unsafe capture opened") }
        #expect(result.issue != nil)
        #expect(fixture.bridge.sessions.isEmpty)
    }
}

@Test func t62ReleaseFailureIndexTracksObservationFailures() throws {
    enum Failure: Error { case read }
    let fixture = SilentTrialFixture()
    let source = try fixture.trial().routes
    let baseline = try source.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    for index in 0..<4 {
        for readFailure in [false, true] {
            var failing = true
            let routes = try SilentRoutes(
                endpoints: fixture.endpoints, defaults: source.defaults,
                observe: { endpoint, input in
                    let value = try source.observe(endpoint, input)
                    guard failing, endpoint.deviceID == UInt32(index + 10) else { return value }
                    if readFailure { throw Failure.read }
                    return .init(uid: value.uid, alive: value.alive, transport: value.transport,
                                 rate: 0, channels: value.channels, busy: value.busy)
                })
            #expect(throws: (any Error).self) { try routes.releaseObservations(baseline: baseline) }
            #expect(routes.releaseFailureIndex == index)
            failing = false
            _ = try routes.releaseObservations(baseline: baseline)
            #expect(routes.releaseFailureIndex == nil)
        }
    }
}

@Test func t62MovedReleaseOldOutputBusyCannotAuthorizeCapture() throws {
    let fixture = ConversationSwitchFixture()
    fixture.defaults = .init(input: 11, output: 13, systemOutput: 13)
    let result = try fixture.segmentTransport(conversation: false) { transport in
        fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
        try transport.poll()
        transport.sleep(0.6)
        try transport.poll()
        fixture.bridge.silent.externalOutput = 13
        throw IndependentCapture.Problem.cancelled
    }
    #expect(!result.recovered && result.issue != nil)
    #expect(fixture.events.contains { $0.0 == "releaseDiagnostic" })
    let next = try fixture.segment(conversation: true) { Issue.record("Unsafe capture opened") }
    #expect(next.issue != nil && fixture.bridge.sessions.isEmpty)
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

@Test func t62FailedReleaseWarnsToPausePlayerAndCheckOutput() throws {
    let fixture = ConversationSwitchFixture()
    fixture.bridge.silent.failStop = true
    let result = try fixture.segment(conversation: false) {
        fixture.bridge.silent.externalOutput = 13
        throw IndependentCapture.Problem.cancelled
    }
    let (outcome, warning) = ListeningOperation.preflightFailure(issue: result.issue, recovered: result.recovered)
    #expect(outcome == .failed && warning.hasSuffix(ListeningSelection.Feedback.releaseWarning))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = Data("""
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)
    let store = try RunStore.create(directory: directory, command: "listen", selectionJSON: selection,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 30)
    let worker = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                           complete: true, outcome: outcome, limitations: [warning])
    let classified = Controller.classifiedResult(worker, store: store, stopOutcome: .cancelled,
                                                 deadlineExpired: false)
    let receipt = TrackTwoReceipt(runID: worker.runID, visible: false, started: true, exit: .stop)
    let status = TrackTwoReturn(result: classified, receipt: receipt)
    #expect(status.mode == .uncertain && status.notice && !status.present && status.exit == nil)
    #expect(status.message == ListeningSelection.Feedback.releaseRecovery)
    #expect(status.message.contains("Pause playback") && status.message.contains("check Mac output"))
    #expect(!TrackTwoLaunchPolicy.openDirectly(mode: status.mode, visible: true, valid: true))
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
