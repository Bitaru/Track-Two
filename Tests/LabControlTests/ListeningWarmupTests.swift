import Testing

@testable import LabControl

@Test func t60ListeningWarmupStartsInOrderAndRoutesPromptly() throws {
    for conversation in [false, true] {
        let fixture = BridgeFixture()
        var order: [String] = []
        let coldStart = fixture.now()
        var routing: Double?
        fixture.onInputStart = { uid in
            order.append(uid == SimulatedAdapter.firstUID ? "micA" : "micB")
        }
        fixture.onSinkStart = { id in
            order.append(id == fixture.silent.endpoints["aOutput"]?.deviceID ? "outputA" : "outputB")
        }
        let result = try fixture.transport().runListening(
            options: .init(conversation: conversation, readiness: .init(), release: .strict),
            event: { kind, detail in
                if kind == "voiceStage" && detail == "routing" { routing = fixture.now() }
            }, cancelled: { false }, body: { _ in })
        #expect(result.issue == nil && result.recovered)
        #expect(order == (conversation ? ["micB", "outputB", "micA", "outputA"] : ["outputA", "outputB"]))
        let duration = try #require(routing) - coldStart
        #expect(duration >= (conversation ? 3.5 : 1.5) && duration < (conversation ? 5 : 3))
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
        #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

@Test func t60FastSwitchWaitsForBothMicrophonesAndStartsPromptly() throws {
    let fixture = ConversationSwitchFixture()
    let bridge = fixture.bridge
    let capture = T60SessionCapture()
    try MacAudioSession.withContinuousCapture(capture) { _ in
        try fixture.switchFrom(conversation: false)
        var micB: Double?
        var micA: Double?
        var outputB: Double?
        var outputA: Double?
        bridge.onInputStart = { [unowned bridge] uid in
            if uid == SimulatedAdapter.secondUID {
                micB = bridge.now()
            } else {
                micA = bridge.now()
            }
        }
        bridge.onSinkStart = { [unowned bridge] id in
            if id == bridge.silent.endpoints["bOutput"]?.deviceID {
                outputB = bridge.now()
            } else {
                outputA = bridge.now()
            }
        }
        let result = try fixture.segment(conversation: true) {}
        #expect(result.issue == nil && result.recovered)
        let bDelay = try #require(outputB) - #require(micB)
        let aDelay = try #require(outputA) - #require(micA)
        #expect(bDelay >= 0.2 && bDelay < 1)
        #expect(aDelay >= 0.2 && aDelay < 1)
        #expect(try #require(outputB) < #require(micA))
        #expect(bridge.sessions.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

@Test func t60FastSwitchWaitsForDelayedSignalAndRejectsSilence() throws {
    for uid in [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID] {
        for delayed in [true, false] {
            let fixture = ConversationSwitchFixture()
            let bridge = fixture.bridge
            let capture = T60SessionCapture()
            try MacAudioSession.withContinuousCapture(capture) { _ in
                try fixture.switchFrom(conversation: false)
                var started: Double?
                var routed: Double?
                bridge.onInputStart = { [unowned bridge] input in
                    if input == uid { started = bridge.now() }
                }
                bridge.silent.adapter.silentInput = { [unowned bridge] input in
                    if input == uid, let started, !delayed || bridge.now() - started < 1.4 {
                        return .silence
                    }
                    return .signal
                }
                let result = try fixture.segment(conversation: true) { routed = bridge.now() }
                if delayed {
                    #expect(result.issue == nil && result.recovered)
                    #expect(try #require(routed) - #require(started) >= 1.4)
                } else {
                    #expect(routed == nil && result.issue == .input)
                    #expect(result.inputFailure?.reason == .noSignal)
                    #expect(result.inputFailure?.stage == (uid == SimulatedAdapter.secondUID ? .inputB : .inputA))
                }
                #expect(bridge.sessions.allSatisfy { !$0.running && $0.stops == 1 })
            }
        }
    }
}

@Test func t60ListeningWarmupWaitsForFirstMicrophoneSignal() throws {
    for delayed in [true, false] {
        let fixture = BridgeFixture()
        var started: Double?
        fixture.onInputStart = { uid in
            if uid == SimulatedAdapter.secondUID { started = fixture.now() }
        }
        fixture.silent.adapter.silentInput = { uid in
            if uid == SimulatedAdapter.secondUID, let started,
               !delayed || fixture.now() - started < 1.4 { return .silence }
            return .signal
        }
        var routed = false
        let result = try fixture.transport().runListening(
            options: .init(conversation: true, readiness: .init(), release: .strict),
            event: { _, _ in }, cancelled: { false }, body: { _ in routed = true })
        if delayed {
            #expect(routed && result.issue == nil && result.recovered)
        } else {
            #expect(!routed && result.issue == .input)
            #expect(result.inputFailure?.stage == .inputB && result.inputFailure?.reason == .noSignal)
            #expect(fixture.silent.sinks.isEmpty)
        }
    }
}

@Test func t60ListeningWarmupWaitsForSecondMicrophoneSignal() throws {
    let fixture = BridgeFixture()
    var started: Double?
    var routed: Double?
    fixture.onInputStart = { uid in
        if uid == SimulatedAdapter.firstUID { started = fixture.now() }
    }
    fixture.silent.adapter.silentInput = { uid in
        if uid == SimulatedAdapter.firstUID, let started, fixture.now() - started < 1.4 {
            return .silence
        }
        return .signal
    }
    let result = try fixture.transport().runListening(
        options: .init(conversation: true, readiness: .init(), release: .strict),
        event: { kind, detail in
            if kind == "voiceStage" && detail == "routing" { routed = fixture.now() }
        }, cancelled: { false }, body: { _ in })
    #expect(result.issue == nil && result.recovered)
    #expect(try #require(routed) - #require(started) >= 2.35)
}

@Test func t60ListeningWarmupLeavesBridgeLabTimingUnchanged() throws {
    let fixture = BridgeFixture()
    var first: Double?
    var routing: Double?
    fixture.onInputStart = { uid in
        if uid == SimulatedAdapter.secondUID { first = fixture.now() }
    }
    let result = try fixture.transport().runBridge(
        event: { kind, detail in
            if kind == "voiceStage" && detail == "routing" { routing = fixture.now() }
        }, cancelled: { false }, body: { _ in })
    #expect(result.issue == nil && result.recovered)
    #expect(try #require(routing) - #require(first) >= 25.99)
}

@Test func t60ListeningWarmupRejectsStalledOutputsBeforeOneSecond() throws {
    let fixture = BridgeFixture()
    fixture.silent.stale = true
    var routed = false
    let result = try fixture.transport().runListening(
        options: .init(conversation: false, readiness: .init(), release: .strict),
        event: { _, _ in }, cancelled: { false }, body: { _ in routed = true })
    #expect(!routed && result.issue == .output)
    #expect(fixture.silent.sinks.count == 1 && fixture.silent.sinks[0].stops == 1)
}

@Test func t60ListeningWarmupStopAndFailedReleaseDoNotHideIncidents() throws {
    do {
        let fixture = BridgeFixture()
        var stop = false
        fixture.onSinkStart = { _ in stop = true }
        do {
            _ = try fixture.transport().runListening(
                options: .init(conversation: false, readiness: .init(), release: .strict),
                event: { _, _ in }, cancelled: { stop }, body: { _ in Issue.record("Unexpected handoff") })
            Issue.record("Expected cancellation")
        } catch IndependentCapture.Problem.cancelled {
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(fixture.silent.sinks.count == 1)
        #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    }
    do {
        let fixture = BridgeFixture()
        fixture.silent.stale = true
        fixture.silent.failStop = true
        var incidents: [String] = []
        let result = try fixture.transport().runListening(
            options: .init(conversation: false, readiness: .init(), release: .strict),
            event: { kind, detail in if kind == "incident" { incidents.append(detail) } },
            cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
        #expect(result.issue == .output && !result.recovered)
        #expect(incidents.contains("output") && incidents.contains("cleanup"))
    }
}

@Test func t60ListeningStopPreservesShutdownFailure() throws {
    let fixture = BridgeFixture()
    fixture.silent.failStop = true
    var stop = false
    fixture.onSinkStart = { _ in stop = true }
    let result = try fixture.transport().runListening(
        options: .init(conversation: false, readiness: .init(), release: .strict),
        event: { _, _ in }, cancelled: { stop }, body: { _ in Issue.record("Unexpected handoff") })
    #expect(result.issue == .cleanup && !result.recovered)
    #expect(fixture.silent.sinks.count == 1)
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t60ListeningStopPreservesPrimaryIssueWhenShutdownFails() throws {
    let fixture = BridgeFixture()
    fixture.silent.stale = true
    fixture.silent.failStop = true
    var stop = false
    let result = try fixture.transport().runListening(
        options: .init(conversation: false, readiness: .init(), release: .strict),
        event: { kind, detail in if kind == "incident" && detail == "output" { stop = true } },
        cancelled: { stop }, body: { _ in Issue.record("Unexpected handoff") })
    #expect(result.issue == .output && !result.recovered)
    #expect(fixture.silent.sinks.count == 1)
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t60ListeningEarlyCancellationDoesNotReportCleanupFailure() throws {
    let fixture = BridgeFixture()
    do {
        _ = try fixture.transport().runListening(
            options: .init(conversation: false, readiness: .init(), release: .strict),
            event: { _, _ in }, cancelled: { true }, body: { _ in Issue.record("Unexpected handoff") })
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
    #expect(fixture.sessions.isEmpty && fixture.silent.sinks.isEmpty)
}

@Test func t60ListeningStopPreservesUnconfirmedRelease() throws {
    let fixture = BridgeFixture()
    var stop = false
    let result = try fixture.transport().runListening(
        options: .init(conversation: false, readiness: .init(), release: .strict),
        event: { _, _ in }, cancelled: { stop }, body: { _ in
            fixture.silent.busyInput = true
            stop = true
        })
    #expect(result.issue == .cleanup && !result.recovered)
    #expect(fixture.silent.sinks.count == 2)
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t60ListeningWarmupWaitsForBridgeDefaultsToSettle() throws {
    let fixture = BridgeFixture()
    let original = AudioDefaults(input: 10, output: 12, systemOutput: 13)
    var started: Double?
    fixture.onInputStart = { uid in
        if uid == SimulatedAdapter.secondUID { started = fixture.now() }
    }
    fixture.defaultsOverride = {
        guard let started, fixture.sessions.contains(where: \.running),
              fixture.now() - started >= 0.8 else { return original }
        return AudioDefaults(input: 10, output: 12, systemOutput: 99)
    }
    var routed = false
    let result = try fixture.transport().runListening(
        options: .init(conversation: true, readiness: .init(), release: .strict),
        event: { _, _ in }, cancelled: { false }, body: { _ in routed = true })
    #expect(!routed && result.issue == .route)
    #expect(fixture.silent.sinks.isEmpty)
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t60ListeningWarmupReportsReleaseFailureSeparately() throws {
    let fixture = BridgeFixture()
    var events: [String] = []
    let result = try fixture.transport().runListening(
        options: .init(conversation: false, readiness: .init(), release: .strict),
        event: { kind, _ in events.append(kind) }, cancelled: { false },
        body: { _ in fixture.silent.defaultChanged = true })
    #expect(result.issue == .route && !result.recovered)
    #expect(events.contains("incident") && events.contains("releaseFailure"))
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t60ListeningWarmupRejectsWatchdogDelay() throws {
    let fixture = BridgeFixture()
    var delayed = false
    fixture.onSleep = {
        if !delayed && !fixture.silent.sinks.isEmpty {
            delayed = true
            fixture.silent.adapter.sleep(0.4)
        }
    }
    let result = try fixture.transport().runListening(
        options: .init(conversation: false, readiness: .init(), release: .strict),
        event: { _, _ in }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
    #expect(result.issue == .timing)
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}
