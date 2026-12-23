import ConversationCore
import Foundation
import Testing
@testable import LabControl

private let sound = StagedPair.Input(frames: 4000, nonzeroSamples: 3000)
private let quiet = StagedPair.Input(frames: 4000, nonzeroSamples: 0)
private let gap = StagedPair.Input(frames: 0, nonzeroSamples: 0)

private func step(_ pair: inout StagedPair, _ first: StagedPair.Input, _ second: StagedPair.Input? = nil,
                  times: Int = 1) throws {
    for _ in 0..<times { try pair.observe(.init(seconds: 0.25, first: first, second: second)) }
}

@Test func stagedNeedsRecentAnchorSignalBeforeOpeningThePeer() throws {
    var pair = StagedPair()
    try step(&pair, sound, times: 10)
    try step(&pair, quiet)
    try step(&pair, sound, times: 3)
    #expect(!pair.readyForPeer)
    try step(&pair, sound)
    #expect(pair.readyForPeer)
    try step(&pair, sound, quiet, times: 3)
    try step(&pair, sound, sound, times: 40)
    #expect(pair.finding == nil && pair.sustainedSeconds == 9.75)
    try step(&pair, sound, sound)
    #expect(pair.finding == .sustained && pair.sustainedSeconds == 10)
    #expect(throws: StagedPair.Problem.invalidWindow) { try step(&pair, sound, sound) }
}

@Test func stagedDistinguishesStartupSilenceFromLostFramesAndDrops() throws {
    var baseline = StagedPair()
    try step(&baseline, quiet, times: 20)
    #expect(baseline.finding == .silentAnchor && !baseline.readyForPeer)
    var ready = StagedPair()
    try step(&ready, sound, times: 12)
    var stalled = ready
    try step(&stalled, sound, gap, times: 2)
    #expect(stalled.finding == .stalled)
    for (first, second, expected) in [(sound, quiet, StagedPair.Finding.lostPeer), (quiet, sound, .lostAnchor),
                                      (quiet, quiet, .lostBoth), (sound, gap, .stalled), (gap, sound, .stalled)] {
        var pair = ready
        try step(&pair, sound, sound, times: 14)
        try step(&pair, first, second)
        #expect(pair.finding == expected && pair.sustainedSeconds < 10)
    }
}

private let orderedSound = StagedPair.Input(frames: 4000, nonzeroSamples: 3000, rms: 0.1)
private let orderedQuiet = StagedPair.Input(frames: 4000, nonzeroSamples: 0, rms: 0)
private let orderedGap = StagedPair.Input(frames: 0, nonzeroSamples: 0, rms: 0)

private func orderedReady(_ order: StagedOrder) throws -> StagedPair {
    var pair = StagedPair(order: order)
    try step(&pair, orderedSound, times: 12)
    return pair
}

@Test func orderedStagedExcludesWarmupAndFirstJointWindow() throws {
    for order in [StagedOrder.ab, .ba] {
        #expect(order.anchor == (order == .ab ? "A" : "B"))
        #expect(order.peer == (order == .ab ? "B" : "A"))
        #expect(order.rawValue == (order == .ab ? "A->B" : "B->A"))
        var pair = StagedPair(order: order)
        try step(&pair, orderedSound, times: 10)
        try step(&pair, orderedQuiet)
        try step(&pair, orderedSound, times: 3)
        #expect(!pair.readyForPeer)
        try step(&pair, orderedSound)
        #expect(pair.readyForPeer)
        try step(&pair, orderedSound, orderedQuiet, times: 3)
        try step(&pair, orderedSound, orderedSound)
        #expect(pair.firstJoint && pair.sustainedSeconds == 0 && pair.identity == nil)
        try step(&pair, orderedSound, orderedSound, times: 239)
        #expect(!pair.firstJoint && pair.finding == nil && pair.sustainedSeconds == 59.75)
        try step(&pair, orderedSound, orderedSound)
        #expect(pair.finding == .sustained && pair.sustainedSeconds == 60 && pair.identity == nil)
        #expect(throws: StagedPair.Problem.invalidWindow) { try step(&pair, orderedSound, orderedSound) }
    }
}

@Test func orderedStagedAcceptsJitterWithoutCountingFirstJoint() throws {
    var pair = try orderedReady(.ba)
    try pair.observe(.init(seconds: 0.5, first: orderedSound, second: orderedSound))
    #expect(pair.firstJoint && pair.sustainedSeconds == 0)
    for _ in 0..<80 {
        try pair.observe(.init(seconds: 0.25, first: orderedSound, second: orderedSound))
        try pair.observe(.init(seconds: 0.5, first: orderedSound, second: orderedSound))
    }
    #expect(pair.finding == .sustained && pair.sustainedSeconds == 60)
}

@Test func orderedStagedStopsAtLateLossAndNeverStitches() throws {
    let failures: [(StagedPair.Input, StagedPair.Input, StagedPair.Finding)] = [
        (orderedQuiet, orderedSound, .lostAnchor),
        (orderedSound, orderedQuiet, .lostPeer),
        (orderedQuiet, orderedQuiet, .lostBoth),
        (orderedGap, orderedSound, .stalled),
        (orderedSound, orderedGap, .stalled)
    ]
    for order in [StagedOrder.ab, .ba] {
        for (first, second, expected) in failures {
            var pair = try orderedReady(order)
            try step(&pair, orderedSound, orderedSound, times: 240)
            #expect(pair.sustainedSeconds == 59.75 && pair.finding == nil)
            try step(&pair, first, second)
            #expect(pair.finding == expected && pair.sustainedSeconds == 59.75 && pair.identity == nil)
            #expect(throws: StagedPair.Problem.invalidWindow) { try step(&pair, orderedSound, orderedSound) }
        }
    }
}

@Test func orderedStagedRejectsInvalidLevelsAndWindows() throws {
    var pair = try orderedReady(.ab)
    let invalid: [StagedPair.Input] = [
        sound, .init(frames: 1, nonzeroSamples: 1, rms: .nan),
        .init(frames: 1, nonzeroSamples: 1, rms: .infinity),
        .init(frames: 1, nonzeroSamples: 1, rms: -.infinity),
        .init(frames: 1, nonzeroSamples: 1, rms: -0.1),
        .init(frames: 1, nonzeroSamples: 1, rms: 0),
        .init(frames: 1, nonzeroSamples: 0, rms: 0.1),
        .init(frames: 0, nonzeroSamples: 1, rms: 0.1)
    ]
    for input in invalid {
        #expect(throws: StagedPair.Problem.invalidWindow) { try step(&pair, input, orderedSound) }
        #expect(throws: StagedPair.Problem.invalidWindow) { try step(&pair, orderedSound, input) }
    }
    for seconds in [0.249, 0.501, Double.nan, Double.infinity] {
        #expect(throws: StagedPair.Problem.invalidWindow) {
            try pair.observe(.init(seconds: seconds, first: orderedSound, second: orderedSound))
        }
    }
    try step(&pair, orderedSound, orderedSound)
    #expect(pair.firstJoint && pair.sustainedSeconds == 0)
}

@Test func orderedStagedRetainsStartupTimeouts() throws {
    var anchor = StagedPair(order: .ab)
    try step(&anchor, orderedQuiet, times: 20)
    #expect(anchor.finding == .silentAnchor)
    var peer = try orderedReady(.ba)
    try step(&peer, orderedSound, orderedQuiet, times: 8)
    #expect(peer.finding == .silentPeer && peer.sustainedSeconds == 0)
    var stalled = try orderedReady(.ab)
    try step(&stalled, orderedSound, orderedGap, times: 2)
    #expect(stalled.finding == .stalled && stalled.sustainedSeconds == 0)
}

@Test func stagedRejectsImpossibleOrMisorderedMeasurements() throws {
    var pair = StagedPair()
    #expect(throws: StagedPair.Problem.invalidWindow) { try step(&pair, sound, sound) }
    #expect(throws: StagedPair.Problem.invalidWindow) { try step(&pair, .init(frames: 0, nonzeroSamples: 1)) }
    #expect(throws: StagedPair.Problem.invalidWindow) {
        try pair.observe(.init(seconds: 3.5, first: sound, second: nil))
    }
    try step(&pair, sound, times: 12)
    #expect(throws: StagedPair.Problem.invalidWindow) { try step(&pair, sound) }
}

@Test func stagedSimulationExcludesWarmupAndRejectsLateSilence() throws {
    let delayed = try StagedSimulation.run(scenario: "staged-slow")
    #expect(delayed.matchedExpectation && delayed.report.outcome == .pending)
    let solo = delayed.report.windows.prefix { $0.second == nil }
    #expect(solo.reduce(0) { $0 + $1.seconds } == 3)
    let paired = delayed.report.windows.dropFirst(solo.count)
    #expect(paired.first?.second?.nonzeroSamples == 0)
    #expect(paired.suffix(40).allSatisfy { $0.first.nonzeroSamples > 0 && ($0.second?.nonzeroSamples ?? 0) > 0 })
    let silent = try StagedSimulation.run(scenario: "staged-silent")
    #expect(silent.matchedExpectation && silent.report.finding == .silentPeer)
    #expect(silent.report.windows.filter { $0.second != nil }.reduce(0) { $0 + $1.seconds } == 2)
    let dropped = try StagedSimulation.run(scenario: "staged-drop")
    #expect(dropped.matchedExpectation && dropped.report.finding == .lostPeer)
    #expect(dropped.report.sustainedSeconds > 3 && dropped.report.sustainedSeconds < 4)
}

private func stagedTrial(_ adapter: SimulatedAdapter, recover: Bool = true,
                         verify: @escaping (Bool) throws -> Void = { _ in }) -> StagedCapture {
    let output = RouteIsolation.Output(rate: 48_000, channels: 2)
    let isolation = RouteIsolation {
        if adapter.sessions.contains(where: \.running) { Issue.record("Waited before stopping capture") }
        return recover || adapter.sessions.isEmpty ? .init(first: output, second: output) : nil
    }
    return StagedCapture(first: SimulatedAdapter.firstUID, second: SimulatedAdapter.secondUID,
                         adapter: adapter, isolation: isolation, verify: verify)
}

@Test func stagedStopsBeforePeerWhenBlockedAndDrainsBothOnInterruption() throws {
    for duringPair in [false, true] {
        let adapter = SimulatedAdapter(scenario: "normal", leakLevel: 0)
        let trial = stagedTrial(adapter) { paired in
            if paired == duringPair { throw StagedCapture.Blocked.busy }
        }
        #expect(throws: StagedCapture.Blocked.busy) {
            try trial.run(event: { _, _ in }, cancelled: { false })
        }
        #expect(adapter.sessions.count == (duringPair ? 2 : 1))
        #expect(adapter.sessions.allSatisfy { !$0.running })
    }
    let adapter = SimulatedAdapter(scenario: "normal", leakLevel: 0)
    var cancelled = false
    #expect(throws: IndependentCapture.Problem.self) {
        try stagedTrial(adapter).run(event: { name, _ in cancelled = name == "join" }, cancelled: { cancelled })
    }
    #expect(adapter.sessions.map(\.uid) == [SimulatedAdapter.firstUID])
    #expect(adapter.sessions.first?.running == false)
}

@Test func stagedNeverPassesIfOutputProfileFailsToRecover() throws {
    let adapter = SimulatedAdapter(scenario: "normal", leakLevel: 0)
    let measurement = try stagedTrial(adapter, recover: false).run(event: { _, _ in }, cancelled: { false })
    #expect(measurement.finding == .sustained && !measurement.recovered && measurement.outcome == .failed)
    #expect(adapter.sessions.count == 2 && adapter.sessions.allSatisfy { !$0.running })
}
