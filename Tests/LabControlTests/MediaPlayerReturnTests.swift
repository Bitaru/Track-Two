import Testing

@testable import LabControl

final class T62MediaReturnFixture {
    enum ProcessFault {
        case none, absent, changed, multiple, unknownWorker, workerOutput, extraDestination, unrelated
        case workerMissing, speakerOnly, unknownPlayer, changedInGap, multipleInGap
    }

    let fixture = ConversationSwitchFixture()
    var processFault: ProcessFault = .none
    var releasing = false
    var releaseTime: Double?

    init(output: UInt32 = 13) {
        fixture.defaults = output == 12
            ? .init(input: 10, output: 12, systemOutput: 13)
            : .init(input: 11, output: 13, systemOutput: 12)
        fixture.processObservations = { [unowned self] in
            let running = self.fixture.bridge.silent.sinks.filter(\.running).map(\.id)
            let external = self.fixture.bridge.silent.externalOutput
            let workerDevices = self.processFault == .workerOutput ? [self.fixture.defaults.output] : running
            var observations: [ListeningRelease.ProcessObservation] = self.processFault == .workerMissing ? [] : [
                .init(pid: 1, runningOutput: !workerDevices.isEmpty || self.processFault == .unknownWorker,
                      devices: workerDevices)
            ]
            if self.processFault == .speakerOnly {
                observations.append(.init(pid: 2, runningOutput: true, devices: [91]))
            } else if self.processFault == .unknownPlayer {
                observations.append(.init(pid: 2, runningOutput: true, devices: []))
            } else if self.processFault == .changedInGap || self.processFault == .multipleInGap {
                observations.append(.init(pid: 3, runningOutput: true, devices: [self.fixture.defaults.output]))
                if self.processFault == .multipleInGap {
                    observations.append(.init(pid: 2, runningOutput: true, devices: [self.fixture.defaults.output]))
                }
            } else if let external, self.processFault != .absent {
                let devices: [UInt32] = self.processFault == .extraDestination ? [external, 91] : [external]
                observations.append(.init(pid: self.processFault == .changed ? 3 : 2,
                                          runningOutput: true, devices: devices))
                if self.processFault == .multiple {
                    observations.append(.init(pid: 3, runningOutput: true, devices: [external]))
                }
                if self.processFault == .unrelated {
                    observations.append(.init(pid: 3, runningOutput: true, devices: [91]))
                }
            }
            return observations
        }
        fixture.onEvent = { [unowned self] kind, detail in
            if kind == "releasing" { self.releasing = true }
            if kind == "released" && detail.contains("idle") { self.releaseTime = self.fixture.bridge.now() }
        }
    }

    func prepare(failStop: Bool = false) throws {
        // The player begins on the selected default while the first media graph is active.
        try fixture.switchFrom(conversation: false)
        releasing = false
        releaseTime = nil
        fixture.bridge.onSleep = { [unowned self] in
            if self.releasing { self.fixture.bridge.silent.externalOutput = nil }
        }
        fixture.bridge.silent.failStop = failStop
        do {
            let result = try fixture.segment(conversation: true) {
                #expect(self.fixture.bridge.silent.externalOutput == self.fixture.defaults.output)
                #expect(self.fixture.bridge.sessions.filter(\.running).count == 2)
                #expect(self.fixture.bridge.silent.sinks.filter(\.running).count == 2)
                throw IndependentCapture.Problem.cancelled
            }
            #expect(failStop && result.issue == .cleanup && !result.recovered)
        } catch IndependentCapture.Problem.cancelled {
            #expect(!failStop)
        }
        fixture.bridge.onSleep = {}
        fixture.bridge.silent.failStop = false
        #expect(fixture.bridge.silent.externalOutput == nil)
        #expect(fixture.bridge.sessions.allSatisfy { !$0.running })
        #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running })
        #expect(releaseTime != nil)
    }

    func resume() { fixture.bridge.silent.externalOutput = fixture.defaults.output }

    func assertMedia(from returnTime: () -> Double?) throws {
        let bridge = fixture.bridge
        let previousSinks = bridge.silent.sinks.count
        var opened: Double?
        bridge.onSinkStart = { [unowned bridge] _ in if opened == nil { opened = bridge.now() } }
        defer { bridge.onSinkStart = { _ in } }
        let result = try fixture.segment(conversation: false) {
            #expect(Set(bridge.silent.sinks.filter(\.running).map(\.id)) == [12, 13])
            #expect(bridge.sessions.allSatisfy { !$0.running })
        }
        #expect(result.issue == nil && result.recovered)
        #expect(bridge.silent.sinks.count == previousSinks + 2)
        #expect(result.starts.count == 2 && result.starts.allSatisfy { $0.frames > 0 && $0.callbacks > 0 })
        #expect(fixture.events.contains { $0.0 == "readiness" })
        if let returnTime = returnTime() { #expect(try #require(opened) - returnTime >= 0.5) }
        #expect(bridge.silent.sinks.allSatisfy { !$0.running })
        #expect(bridge.sessions.allSatisfy { !$0.running })
        #expect(fixture.events.contains { $0.0 == "released" })
    }

    func hasDiagnostic(stage: String, reason: String) -> Bool {
        fixture.events.contains {
            $0.0 == "mediaReturnDiagnostic" && $0.1.contains("stage=\(stage)")
                && $0.1.contains("reason=\(reason)")
        }
    }
    func expectDiagnostic(stage: String, reason: String) {
        #expect(hasDiagnostic(stage: stage, reason: reason))
    }

    func assertRejected() throws {
        let previousSinks = fixture.bridge.silent.sinks.count
        let result = try fixture.segment(conversation: false) { Issue.record("Unsafe media return opened") }
        #expect(result.issue != nil && result.starts.isEmpty)
        #expect(fixture.bridge.silent.sinks.count == previousSinks)
        #expect(fixture.bridge.sessions.allSatisfy { !$0.running })
        #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running })
    }
}

@Test func t62MediaReturnAfterVoiceFormatRestoresDuringRelease() throws {
    let scenario = T62MediaReturnFixture()
    let fixture = scenario.fixture
    let bridge = fixture.bridge
    try fixture.switchFrom(conversation: false)
    scenario.releasing = false
    scenario.releaseTime = nil
    var observedStoppedVoice = false
    bridge.onSleep = { [unowned scenario, unowned bridge] in
        guard scenario.releasing, !observedStoppedVoice else { return }
        #expect(bridge.sessions.allSatisfy { !$0.running })
        #expect(bridge.silent.sinks.allSatisfy { !$0.running })
        #expect(bridge.silent.externalOutput == 13)
        #expect(bridge.silent.routeRate == 24_000)
        #expect(scenario.fixture.voiceOutput == 13)
        observedStoppedVoice = true
        bridge.silent.externalOutput = nil
        bridge.silent.routeRate = 48_000
        scenario.fixture.voiceOutput = nil
    }
    do {
        _ = try fixture.segment(conversation: true) {
            bridge.silent.routeRate = 24_000
            fixture.voiceOutput = 13
            throw IndependentCapture.Problem.cancelled
        }
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {}
    bridge.onSleep = {}
    #expect(observedStoppedVoice)
    let released = try #require(scenario.releaseTime)
    #expect(bridge.silent.externalOutput == nil)
    bridge.sleep(0.988)
    scenario.resume()
    let returned = bridge.now()
    #expect(abs(returned - released - 0.988) < 0.000_001)
    try scenario.assertMedia(from: { returned })
}

@Test func t62MediaReturnRejectsOwnerFaultsBeforeOrDuringRelease() throws {
    let faults: [T62MediaReturnFixture.ProcessFault] = [
        .absent, .changed, .multiple, .unknownWorker, .workerOutput, .extraDestination
    ]
    for during in [false, true] {
        for fault in faults {
            let scenario = T62MediaReturnFixture()
            let fixture = scenario.fixture
            let bridge = fixture.bridge
            try fixture.switchFrom(conversation: false)
            scenario.releasing = false
            scenario.releaseTime = nil
            var releaseSleeps = 0
            bridge.onSleep = { [unowned scenario, unowned bridge] in
                guard scenario.releasing else { return }
                releaseSleeps += 1
                if releaseSleeps == 1 {
                    scenario.processFault = during ? fault : .none
                } else {
                    scenario.processFault = .none
                    bridge.silent.externalOutput = nil
                }
            }
            do {
                _ = try fixture.segment(conversation: true) {
                    if !during { scenario.processFault = fault }
                    throw IndependentCapture.Problem.cancelled
                }
                Issue.record("Expected cancellation")
            } catch IndependentCapture.Problem.cancelled {}
            bridge.onSleep = {}
            #expect(releaseSleeps > 0)
            #expect(scenario.releaseTime != nil)
            scenario.resume()
            try scenario.assertRejected()
        }
    }
}

@Test func t62MediaReturnBeforeFirstReadinessInBothOrders() throws {
    for output in [UInt32(12), 13] {
        let scenario = T62MediaReturnFixture(output: output)
        try scenario.prepare()
        scenario.fixture.bridge.sleep(0.988)
        scenario.resume()
        let returned = scenario.fixture.bridge.now()
        try scenario.assertMedia(from: { returned })
    }
}

@Test func t62MediaReturnDuringFreshReadinessAndIdle() throws {
    for returns in [false, true] {
        let scenario = T62MediaReturnFixture()
        try scenario.prepare()
        let bridge = scenario.fixture.bridge
        let start = bridge.now()
        var returned: Double?
        bridge.onSleep = { [unowned scenario, unowned bridge] in
            if returns && returned == nil && bridge.now() - start >= 0.25 {
                scenario.resume()
                returned = bridge.now()
            }
        }
        try scenario.assertMedia(from: { returned })
        #expect(!returns || returned != nil)
    }
}

@Test func t62MediaReturnRemainsValidBeyondWindowAfterProofStarts() throws {
    let scenario = T62MediaReturnFixture()
    try scenario.prepare()
    scenario.fixture.bridge.sleep(1.99)
    scenario.resume()
    let returned = scenario.fixture.bridge.now()
    try scenario.assertMedia(from: { returned })
}

@Test func t62MediaReturnRejectsObservationFinishingAfterDeadline() throws {
    let scenario = T62MediaReturnFixture()
    try scenario.prepare()
    let fixture = scenario.fixture
    let bridge = fixture.bridge
    let released = try #require(scenario.releaseTime)
    bridge.sleep(1.5)
    scenario.resume()
    let observe = try #require(fixture.processObservations)
    var started: Double?
    var finished: Double?
    fixture.processObservations = { [unowned bridge] in
        if started == nil {
            started = bridge.now()
            bridge.sleep(1)
            finished = bridge.now()
        }
        return try observe()
    }
    try scenario.assertRejected()
    #expect(try #require(started) < released + 2)
    #expect(try #require(finished) > released + 2)
}

@Test func t62MediaReturnAllowsSeparateUnrelatedPlayer() throws {
    let scenario = T62MediaReturnFixture()
    scenario.processFault = .unrelated
    try scenario.prepare()
    scenario.resume()
    let returned = scenario.fixture.bridge.now()
    try scenario.assertMedia(from: { returned })
}

@Test func t62MediaReturnRejectsPlayerAbsentAtRelease() throws {
    let scenario = T62MediaReturnFixture()
    try scenario.fixture.switchFrom(conversation: false)
    // An idle release cannot identify a player that left before local stop.
    do {
        _ = try scenario.fixture.segment(conversation: true) {
            scenario.fixture.bridge.silent.externalOutput = nil
            throw IndependentCapture.Problem.cancelled
        }
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {}
    scenario.expectDiagnostic(stage: "release", reason: "missingOwner")
    scenario.resume()
    try scenario.assertRejected()
}

@Test func t62MediaReturnRejectsInterruptedProof() throws {
    let scenario = T62MediaReturnFixture()
    try scenario.prepare()
    scenario.resume()
    let bridge = scenario.fixture.bridge
    let start = bridge.now()
    bridge.onSleep = { [unowned bridge] in
        if bridge.now() - start >= 0.25 { bridge.silent.externalOutput = nil }
    }
    try scenario.assertRejected()
    #expect(bridge.now() - start >= 8)
    scenario.expectDiagnostic(stage: "readiness", reason: "timeout")
}

@Test func t62MediaReturnRejectsUnprovenOwners() throws {
    let faults: [T62MediaReturnFixture.ProcessFault] = [
        .absent, .changed, .multiple, .unknownWorker, .workerOutput, .extraDestination
    ]
    for fault in faults {
        let scenario = T62MediaReturnFixture()
        try scenario.prepare()
        scenario.resume()
        scenario.processFault = fault
        try scenario.assertRejected()
        switch fault {
        case .absent: scenario.expectDiagnostic(stage: "readiness", reason: "missingOwner")
        case .changed: scenario.expectDiagnostic(stage: "readiness", reason: "changedOwner")
        case .multiple: scenario.expectDiagnostic(stage: "readiness", reason: "multipleOwners")
        case .unknownWorker: scenario.expectDiagnostic(stage: "readiness", reason: "workerActive")
        case .workerOutput: scenario.expectDiagnostic(stage: "readiness", reason: "workerActive")
        case .extraDestination: scenario.expectDiagnostic(stage: "readiness", reason: "otherDestination")
        default: break
        }
    }
}

private enum ReturnRouteFault: CaseIterable {
    case peer, input, hidden, voice, voicePeer, format, defaults, stale

    func apply(to fixture: ConversationSwitchFixture) {
        switch self {
        case .peer: fixture.bridge.silent.externalOutput = 12
        case .input: fixture.bridge.silent.busyInput = true
        case .hidden: fixture.hiddenOutput = 12
        case .voice: fixture.voiceOutput = 13
        case .voicePeer: fixture.voiceOutput = 12
        case .format: fixture.bridge.silent.routeRate = 44_100
        case .defaults: fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
        case .stale: break
        }
    }
}

@Test func t62MediaReturnRejectsUnprovenRoutes() throws {
    for fault in ReturnRouteFault.allCases {
        let scenario = T62MediaReturnFixture()
        try scenario.prepare()
        let fixture = scenario.fixture
        if fault == .stale { fixture.bridge.sleep(2.01) }
        scenario.resume()
        fault.apply(to: fixture)
        try scenario.assertRejected()
        switch fault {
        case .peer: scenario.expectDiagnostic(stage: "readiness", reason: "peerBusy")
        case .input: scenario.expectDiagnostic(stage: "readiness", reason: "inputBusy")
        case .stale: scenario.expectDiagnostic(stage: "readiness", reason: "lateFirstReturn")
        case .defaults: scenario.expectDiagnostic(stage: "readiness", reason: "defaults")
        default: break
        }
    }
}

@Test func t62MediaReturnCannotReuseConsumedOrFailedRelease() throws {
    for failed in [false, true] {
        let scenario = T62MediaReturnFixture()
        try scenario.prepare(failStop: failed)
        if !failed {
            // An idle media graph consumes the one-use return authorization.
            try scenario.assertMedia(from: { nil })
        }
        scenario.resume()
        try scenario.assertRejected()
    }
}

@Test func t62MediaReturnRejectsLostOwnerBeforeOpening() throws {
    let scenario = T62MediaReturnFixture()
    try scenario.prepare()
    scenario.resume()
    scenario.fixture.bridge.silent.onSinkConstruction = { [unowned scenario] in scenario.processFault = .absent }
    let result = try scenario.fixture.segment(conversation: false) { Issue.record("Opened after owner disappeared") }
    #expect(result.issue != nil && result.starts.isEmpty)
    #expect(scenario.fixture.bridge.silent.sinks.allSatisfy { !$0.running })
    #expect(scenario.fixture.bridge.sessions.allSatisfy { !$0.running })
}

@Test func t62MediaReturnCancellationDoesNotOpenStreams() throws {
    let scenario = T62MediaReturnFixture()
    try scenario.prepare()
    scenario.resume()
    let bridge = scenario.fixture.bridge
    let start = bridge.now()
    scenario.fixture.isCancelled = { [unowned bridge] in bridge.now() - start >= 0.25 }
    do {
        _ = try scenario.fixture.segment(conversation: false) { Issue.record("Opened after cancellation") }
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {}
    #expect(bridge.silent.sinks.allSatisfy { !$0.running })
    #expect(bridge.sessions.allSatisfy { !$0.running })
}
