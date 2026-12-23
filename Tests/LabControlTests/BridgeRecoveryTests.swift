import ConversationCore
import Testing

@testable import LabControl

private enum T40EventFailure: Error { case rejected }

@Test func t40BridgeStagesAndRetainedMonitorReleasePaths() throws {
    let fixture = BridgeFixture()
    var events: [String] = []
    let monitor = OutputMonitor(
        transport: try fixture.transport(),
        event: { kind, value in
            if kind == "voiceStage" { events.append(value) }
        }, cancelled: { false }, bridge: true)
    var savedInputs: OutputInputs?
    var patch: VoicePatch?
    let result = try monitor.run(mode: .bAddOutputA) { transport in
        #expect(events == ["inputB", "outputB", "inputA", "outputA", "routing"])
        #expect(fixture.sessions.allSatisfy { $0.lane == nil })
        #expect(fixture.silent.sinks.allSatisfy { $0.voice == nil })
        savedInputs = monitor.inputs
        #expect(throws: VoiceTransportFailure.self) {
            try monitor.run(mode: .bAddOutputA) { _ in Issue.record("Monitor re-entered") }
        }
        let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
        patch = value
        try transport.connect(value, microphones: true)
    }
    #expect(events == ["inputB", "outputB", "inputA", "outputA", "routing"])
    #expect(result.issue == nil && result.recovered)
    #expect(result.inputStages?.count == 3 && result.starts.count == 2)
    #expect(monitor.inputs == nil && monitor.streams.isEmpty)
    #expect(savedInputs?.inputA == nil && savedInputs?.inputB == nil)
    #expect(savedInputs?.activeA == false && savedInputs?.activeB == false)
    savedInputs?.stop()
    if let savedInputs {
        #expect(throws: RunContractError.self) {
            try savedInputs.prepare(first: true, uid: SimulatedAdapter.firstUID, adapter: fixture)
        }
        #expect(throws: RunContractError.self) { try savedInputs.start(first: true) }
    }
    #expect(fixture.sessions.allSatisfy { $0.stops == 1 && !$0.running })
    #expect(fixture.silent.sinks.allSatisfy { $0.stops == 1 && !$0.running })
    #expect(throws: VoiceTransportFailure.self) {
        try monitor.run(mode: .bAddOutputA) { _ in Issue.record("Spent monitor reopened") }
    }
    if let patch {
        #expect(patch.aToB.snapshot().invalidated && patch.bToA.snapshot().invalidated)
        #expect(throws: VoiceTransportFailure.self) { try monitor.connect(patch, microphones: true) }
    }
}

@Test func t40BridgePreparedAndFailedInputsStopOnce() throws {
    for failStart in [false, true] {
        let fixture = BridgeFixture()
        var cancel = false
        if failStart {
            fixture.failInputStartUID = SimulatedAdapter.firstUID
        } else {
            fixture.onInputConstruction = { uid in cancel = uid == SimulatedAdapter.firstUID }
        }
        if failStart {
            let result = try fixture.transport().runBridge(
                event: { _, _ in }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
            #expect(result.issue == .input && result.recovered)
            #expect(result.starts.count == 1 && result.inputStages?.count == 1)
        } else {
            #expect(throws: IndependentCapture.Problem.self) {
                try fixture.transport().runBridge(
                    event: { _, _ in }, cancelled: { cancel }, body: { _ in Issue.record("Unexpected handoff") })
            }
        }
        #expect(fixture.sessions.count == 2)
        #expect(fixture.sessions.allSatisfy { $0.stops == 1 && !$0.running })
        #expect(fixture.silent.sinks.count == 1 && fixture.silent.sinks[0].stops == 1)
    }
}

@Test func t40BridgeCancellationDuringEarlierStartsDoesNotAdvance() throws {
    for point in 0..<3 {
        let fixture = BridgeFixture()
        var cancel = false
        fixture.onInputStart = { uid in
            if point == 0 && uid == SimulatedAdapter.secondUID { cancel = true }
            if point == 2 && uid == SimulatedAdapter.firstUID { cancel = true }
        }
        fixture.onSinkStart = { [unowned fixture] id in
            if point == 1 && id == fixture.silent.endpoints["bOutput"]?.deviceID { cancel = true }
        }
        #expect(throws: IndependentCapture.Problem.self) {
            try fixture.transport().runBridge(
                event: { _, _ in }, cancelled: { cancel }, body: { _ in Issue.record("Unexpected handoff") })
        }
        #expect(fixture.sessions.count == (point == 2 ? 2 : 1))
        #expect(fixture.silent.sinks.count == (point == 0 ? 0 : 1))
        #expect(fixture.sessions.allSatisfy { $0.stops == 1 && !$0.running })
        #expect(fixture.silent.sinks.allSatisfy { $0.stops == 1 && !$0.running })
    }
}

@Test func t40BridgeCancellationAtLastStartAndAttachments() throws {
    for point in 0..<4 {
        let fixture = BridgeFixture()
        var cancel = false
        var inputAttachments: [String] = []
        var outputAttachments: [UInt32] = []
        fixture.onSinkStart = { [unowned fixture] id in
            if point == 0 && id == fixture.silent.endpoints["aOutput"]?.deviceID { cancel = true }
        }
        fixture.onSinkAttach = { id in
            outputAttachments.append(id)
            if point == 1 { cancel = true }
        }
        fixture.onInputAttach = { uid in
            inputAttachments.append(uid)
            if point == 2 || (point == 3 && uid == SimulatedAdapter.secondUID) { cancel = true }
        }
        var patch: VoicePatch?
        #expect(throws: IndependentCapture.Problem.self) {
            try fixture.transport().runBridge(
                event: { _, _ in }, cancelled: { cancel },
                body: { transport in
                    let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                    patch = value
                    try transport.connect(value, microphones: true)
                    Issue.record("Cancellation allowed routing")
                })
        }
        #expect(outputAttachments.count == (point == 0 ? 0 : point == 1 ? 1 : 2))
        #expect(inputAttachments.count == (point < 2 ? 0 : point == 2 ? 1 : 2))
        #expect(fixture.sessions.allSatisfy { $0.stops == 1 && !$0.running })
        #expect(fixture.silent.sinks.allSatisfy { $0.stops == 1 && !$0.running })
        if let patch {
            #expect(patch.aToB.snapshot().invalidated && patch.bToA.snapshot().invalidated)
        }
    }
}

@Test func t40BridgeCleanupPreservesOriginalIssueAndBoundsIdle() throws {
    for failStop in [false, true] {
        let fixture = BridgeFixture()
        fixture.silent.idleDelay = failStop ? 9 : 0.5
        fixture.silent.failStop = failStop
        fixture.failInputUID = SimulatedAdapter.secondUID
        var incidents: [String] = []
        let result = try fixture.transport().runBridge(
            event: { kind, detail in
                if kind == "incident" { incidents.append(detail) }
            }, cancelled: { false },
            body: { transport in
                let patch = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                try transport.connect(patch, microphones: true)
            })
        #expect(result.issue == .input && result.recovered == !failStop)
        #expect(incidents.contains("input"))
        #expect(incidents.contains("cleanup") == failStop)
        #expect(fixture.sessions.allSatisfy { $0.stops == 1 && !$0.running })
        #expect(fixture.silent.sinks.allSatisfy { $0.stops == 1 && !$0.running })
        #expect(fixture.now() < 40)
    }
}

@Test func t40BridgeStageCancellationAndCallbackFailureStopBeforeNextPath() throws {
    let fixture = BridgeFixture()
    var cancel = false
    #expect(throws: IndependentCapture.Problem.self) {
        try fixture.transport().runBridge(
            event: { kind, value in
                if kind == "voiceStage" && value == "outputB" { cancel = true }
            }, cancelled: { cancel }, body: { _ in Issue.record("Unexpected handoff") })
    }
    #expect(fixture.sessions.count == 1 && fixture.sessions[0].stops == 1)
    #expect(fixture.silent.sinks.isEmpty)

    let rejected = BridgeFixture()
    #expect(throws: T40EventFailure.self) {
        try rejected.transport().runBridge(
            event: { kind, value in
                if kind == "voiceStage" && value == "outputB" { throw T40EventFailure.rejected }
            }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
    }
    #expect(rejected.sessions.count == 1 && rejected.sessions[0].stops == 1)
    #expect(rejected.silent.sinks.isEmpty)
}

@Test func t40ControlKeepsExistingEventsWithoutBridgeStages() throws {
    let fixture = BridgeFixture()
    var kinds: [String] = []
    let result = try fixture.transport().run(
        mode: .bAddOutputA, event: { kind, _ in kinds.append(kind) },
        cancelled: { false }, body: { _ in })
    #expect(result.issue == nil && result.recovered)
    #expect(!kinds.contains("voiceStage"))
    #expect(kinds.contains("progress") && kinds.contains("stopped") && kinds.contains("idle"))
}
