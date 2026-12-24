import Testing

@testable import LabControl

private func movedConversationRelease() throws -> T62MediaReturnFixture {
    let scenario = T62MediaReturnFixture()
    let fixture = scenario.fixture
    let bridge = fixture.bridge
    fixture.defaults = .init(input: 11, output: 13, systemOutput: 13)
    var moved = false
    bridge.onSinkStart = { [unowned fixture] _ in
        if !moved {
            moved = true
            fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
        }
    }
    do {
        _ = try fixture.segment(conversation: false) {
            bridge.silent.externalOutput = 12
            throw IndependentCapture.Problem.cancelled
        }
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {}
    bridge.onSinkStart = { _ in }
    #expect(moved)
    #expect(fixture.events.contains { $0.0 == "released" && $0.1.contains("committed") })
    scenario.releasing = false
    scenario.releaseTime = nil
    bridge.onSleep = { [unowned scenario, unowned bridge, unowned fixture] in
        guard scenario.releasing else { return }
        #expect(bridge.sessions.allSatisfy { !$0.running })
        #expect(bridge.silent.sinks.allSatisfy { !$0.running })
        bridge.silent.externalOutput = nil
        bridge.silent.routeRate = 48_000
        fixture.voiceOutput = nil
    }
    do {
        _ = try fixture.segment(conversation: true) {
            #expect(fixture.defaults.output == 12 && fixture.defaults.systemOutput == 13)
            #expect(bridge.sessions.filter(\.running).count == 2)
            bridge.silent.routeRate = 24_000
            fixture.voiceOutput = 12
            throw IndependentCapture.Problem.cancelled
        }
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {}
    bridge.onSleep = {}
    return scenario
}

@Test func t62MediaReturnReplaysMovedDefaultsAndRepeatedPlayerBursts() throws {
    let scenario = try movedConversationRelease()
    let fixture = scenario.fixture
    let bridge = fixture.bridge
    let released = try #require(scenario.releaseTime)
    let inputs = bridge.sessions.count
    let sinks = bridge.silent.sinks.count
    bridge.sleep(0.862)
    scenario.resume()
    let observe = try #require(fixture.processObservations)
    var samples: [(Double, Bool)] = []
    fixture.processObservations = { [unowned bridge] in
        samples.append((bridge.now() - released, bridge.silent.externalOutput != nil))
        return try observe()
    }
    var finalReturn: Double?
    bridge.onSleep = { [unowned bridge, unowned scenario] in
        let elapsed = bridge.now() - released
        if elapsed < 2.44 {
            bridge.silent.externalOutput = nil
        } else if elapsed < 2.56 {
            scenario.resume()
        } else if elapsed < 4.14 {
            bridge.silent.externalOutput = nil
        } else if finalReturn == nil {
            scenario.resume()
            finalReturn = bridge.now()
        }
        if finalReturn == nil || bridge.now() - (finalReturn ?? 0) < 0.5 {
            #expect(bridge.silent.sinks.count == sinks)
        }
    }
    try scenario.assertMedia(from: { finalReturn })
    #expect(finalReturn != nil)
    #expect(bridge.sessions.count == inputs)
    #expect(samples.contains { $0.0 >= 0.86 && $0.0 < 0.98 && $0.1 })
    #expect(samples.contains { $0.0 >= 0.98 && $0.0 < 1.01 && !$0.1 })
    #expect(samples.contains { $0.0 >= 2.44 && $0.0 < 2.56 && $0.1 })
    #expect(samples.contains { $0.0 >= 2.56 && $0.0 < 4.14 && !$0.1 })
    #expect(samples.contains { $0.0 >= 4.14 && $0.1 })
}

@Test func t62MediaReturnRepeatedNearReadyInterruptionsInBothOrders() throws {
    for output in [UInt32(12), 13] {
        let scenario = T62MediaReturnFixture(output: output)
        try scenario.prepare()
        let bridge = scenario.fixture.bridge
        scenario.resume()
        let start = bridge.now()
        let sinks = bridge.silent.sinks.count
        var finalReturn: Double?
        bridge.onSleep = { [unowned bridge, unowned scenario] in
            let elapsed = bridge.now() - start
            if (0.375..<0.625).contains(elapsed) || (1.0..<2.5).contains(elapsed) {
                bridge.silent.externalOutput = nil
            } else {
                scenario.resume()
                if elapsed >= 2.5 && finalReturn == nil { finalReturn = bridge.now() }
            }
            if finalReturn == nil || bridge.now() - (finalReturn ?? 0) < 0.5 {
                #expect(bridge.silent.sinks.count == sinks)
            }
        }
        try scenario.assertMedia(from: { finalReturn })
        #expect(finalReturn != nil)
    }
}

@Test func t62MediaReturnChurnUsesOriginalReadinessDeadline() throws {
    let scenario = T62MediaReturnFixture()
    try scenario.prepare()
    let bridge = scenario.fixture.bridge
    scenario.resume()
    let start = bridge.now()
    bridge.onSleep = { [unowned bridge, unowned scenario] in
        let interval = Int((bridge.now() - start) / 0.25)
        bridge.silent.externalOutput = interval.isMultiple(of: 2) ? scenario.fixture.defaults.output : nil
    }
    try scenario.assertRejected()
    #expect(bridge.now() - start >= 8 && bridge.now() - start < 8.25)
    scenario.expectDiagnostic(stage: "readiness", reason: "timeout")
}

@Test func t62MediaReturnCancellationDuringIdleGap() throws {
    let scenario = T62MediaReturnFixture()
    try scenario.prepare()
    let bridge = scenario.fixture.bridge
    scenario.resume()
    let start = bridge.now()
    let sinks = bridge.silent.sinks.count
    let inputs = bridge.sessions.count
    bridge.onSleep = { [unowned bridge] in bridge.silent.externalOutput = nil }
    scenario.fixture.isCancelled = { [unowned bridge] in bridge.now() - start >= 0.25 }
    do {
        _ = try scenario.fixture.segment(conversation: false) { Issue.record("Opened during cancelled gap") }
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {}
    #expect(bridge.silent.sinks.count == sinks && bridge.sessions.count == inputs)
    #expect(bridge.silent.sinks.allSatisfy { !$0.running })
}

@Test func t62MediaReturnRejectsUnprovenEvidenceDuringIdleGap() throws {
    let faults: [(T62MediaReturnFixture.ProcessFault, String)] = [
        (.workerMissing, "workerMissing"), (.unknownWorker, "workerActive"),
        (.speakerOnly, "otherDestination"), (.unknownPlayer, "unknownOwner"),
        (.changedInGap, "changedOwner"), (.multipleInGap, "multipleOwners")
    ]
    for (fault, reason) in faults {
        let scenario = T62MediaReturnFixture()
        try scenario.prepare()
        scenario.resume()
        let bridge = scenario.fixture.bridge
        let start = bridge.now()
        bridge.onSleep = { [unowned bridge, unowned scenario] in
            if bridge.now() - start >= 0.125 {
                bridge.silent.externalOutput = nil
                scenario.processFault = fault
            }
        }
        try scenario.assertRejected()
        scenario.expectDiagnostic(stage: "readiness", reason: reason)
    }
}

private enum GapRouteFault: CaseIterable {
    case input, peer, disconnected, changed, hidden, voice, voicePeer, format, defaults

    func apply(to fixture: ConversationSwitchFixture) {
        let silent = fixture.bridge.silent
        switch self {
        case .input: silent.busyInput = true
        case .peer: silent.externalOutput = 12
        case .disconnected: silent.routeAlive = false
        case .changed: silent.routeUIDChanged = true
        case .hidden: fixture.hiddenOutput = 12
        case .voice: fixture.voiceOutput = 13
        case .voicePeer: fixture.voiceOutput = 12
        case .format: silent.routeRate = 44_100
        case .defaults: fixture.defaults = .init(input: 10, output: 12, systemOutput: 13)
        }
    }
}

@Test func t62MediaReturnRejectsRouteChangesDuringIdleGap() throws {
    for fault in GapRouteFault.allCases {
        let scenario = T62MediaReturnFixture()
        try scenario.prepare()
        let fixture = scenario.fixture
        let bridge = fixture.bridge
        scenario.resume()
        let start = bridge.now()
        bridge.onSleep = { [unowned bridge, unowned fixture] in
            guard bridge.now() - start >= 0.125 else { return }
            bridge.silent.externalOutput = nil
            fault.apply(to: fixture)
        }
        try scenario.assertRejected()
        if fault == .input { scenario.expectDiagnostic(stage: "readiness", reason: "inputBusy") }
        if fault == .peer { scenario.expectDiagnostic(stage: "readiness", reason: "peerBusy") }
    }
}

@Test func t62MediaReturnRechecksOwnerAtPreOpenAfterGap() throws {
    let scenario = T62MediaReturnFixture()
    try scenario.prepare()
    let bridge = scenario.fixture.bridge
    scenario.resume()
    let start = bridge.now()
    bridge.onSleep = { [unowned bridge, unowned scenario] in
        let elapsed = bridge.now() - start
        if elapsed < 0.375 { bridge.silent.externalOutput = nil } else { scenario.resume() }
    }
    bridge.silent.onSinkConstruction = { [unowned scenario] in scenario.processFault = .changed }
    let inputs = bridge.sessions.count
    let result = try scenario.fixture.segment(conversation: false) {
        Issue.record("Opened after owner changed at the boundary")
    }
    #expect(result.issue != nil && result.starts.isEmpty)
    #expect(scenario.hasDiagnostic(stage: "preOpen", reason: "changedOwner")
        || scenario.hasDiagnostic(stage: "readiness", reason: "changedOwner"))
    #expect(bridge.sessions.count == inputs)
    #expect(bridge.silent.sinks.allSatisfy { !$0.running })
}
