import Testing

@testable import LabControl

private func formatReleased(_ fixture: FormatWarmupFixture) {
    #expect(fixture.bridge.sessions.allSatisfy { !$0.running && $0.stops == 1 })
    #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

private func formatTransitionEvidence(_ fixture: FormatWarmupFixture) throws {
    let inputB = try #require(fixture.sessions.first { $0.uid == SimulatedAdapter.secondUID })
    let inputA = try #require(fixture.sessions.first { $0.uid == SimulatedAdapter.firstUID })
    let first = try #require(inputB.polls.first { $0.generation == 1 && $0.due })
    #expect(first.frames == 2_880 && !first.frozen)
    let changed = try #require(inputB.polls.first { $0.generation == 2 && $0.due })
    #expect(changed.frames > 0 && !changed.frozen)
    let locked = try #require(inputB.polls.first { $0.frozen })
    #expect(locked.generation == 2 && locked.elapsed > changed.elapsed)
    #expect(inputB.tap.accumulator.zeros == 0 && inputB.tap.accumulator.nonzeros == inputB.tap.accumulator.frames)
    #expect(inputB.tap.accumulator.peak == 0.25 && inputB.tap.accumulator.rms == 0.25)
    #expect(inputA.polls.contains { $0.frozen && $0.generation == 1 })
    #expect(inputB.tap.accumulator.formatGeneration == 2 && inputB.frozen)
    for session in fixture.sessions where session.acceptedAtAttach != nil {
        #expect(session.frozenAtAttach && session.acceptedAtAttach == 0)
    }
    let transition = try #require(fixture.transitionTime)
    #expect(transition >= 0.32 && transition < 0.4 && fixture.transitionFrames == 480)
    #expect(fixture.transitionObserved && fixture.bFrozenWhenAStarted && !fixture.observedBeforeLock)
    formatReleased(fixture)
}

@Test func t40FormatRecoveryRealWarmupTransition() throws {
    let fixture = FormatWarmupFixture()
    defer { fixture.clear() }
    var handedOff = false
    let result = try fixture.transport().runRecovery(
        event: { _, _ in }, cancelled: { false }, body: { _ in handedOff = true })
    #expect(handedOff && result.issue == nil && result.recovered)
    #expect(result.starts.map(\.destinationA) == [false, true])
    let stages = try #require(result.inputStages)
    #expect(stages.map(\.withA) == [false, true, true])
    #expect(stages.map(\.seconds) == [3, 10, 10])
    #expect(fixture.bridge.sessions.allSatisfy { $0.lane == nil })
    try formatTransitionEvidence(fixture)
}

@Test func t40FormatBridgeRealWarmupTransition() throws {
    let fixture = FormatWarmupFixture()
    defer { fixture.clear() }
    var handedOff = false
    let result = try fixture.transport().runBridge(
        event: { _, _ in }, cancelled: { false }, body: { _ in handedOff = true })
    #expect(handedOff && result.issue == nil && result.recovered)
    #expect(result.starts.map(\.destinationA) == [false, true])
    let stages = try #require(result.inputStages)
    #expect(stages.map(\.seconds) == [3, 10, 10])
    try formatTransitionEvidence(fixture)
}

@Test func t40FormatListeningConversationSettlesEarly() throws {
    let fixture = FormatWarmupFixture()
    defer { fixture.clear() }
    let start = fixture.now()
    var routed: Double?
    let result = try fixture.transport().runListening(
        options: .init(conversation: true, readiness: .init(), release: .strict),
        event: { kind, detail in
            if kind == "voiceStage" && detail == "routing" { routed = fixture.now() }
        }, cancelled: { false }, body: { _ in })
    #expect(result.issue == nil && result.recovered)
    let elapsed = try #require(routed) - start
    #expect(elapsed >= 3.5 && elapsed < 5)
    try formatTransitionEvidence(fixture)
}
