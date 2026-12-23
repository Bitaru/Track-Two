import ConversationCore
import Testing

@testable import LabControl

private func transportTrial(_ adapter: SimulatedAdapter, recover: Bool = true) -> StagedCapture {
    let output = RouteIsolation.Output(rate: 48_000, channels: 2)
    let isolation = RouteIsolation {
        if adapter.sessions.contains(where: \.running) { Issue.record("Waited before stopping capture") }
        return recover || adapter.sessions.isEmpty ? .init(first: output, second: output) : nil
    }
    return StagedCapture(
        first: SimulatedAdapter.firstUID, second: SimulatedAdapter.secondUID,
        adapter: adapter, isolation: isolation, verify: { _ in })
}

@Test func stagedTransportOpensInRequestedOrderAndMeasuresOpeningRoles() throws {
    for order in [StagedOrder.ab, .ba] {
        let adapter = SimulatedAdapter(scenario: "normal", leakLevel: 0)
        var progress: [String] = []
        var labels: [String] = []
        let measurement = try transportTrial(adapter).run(
            order: order,
            event: { name, detail in
                if name == "stagedProgress" { progress.append(detail) }
                if name == "anchor" || name == "join" { labels.append(detail) }
            }, cancelled: { false })
        let expected =
            order == .ab
            ? [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID]
            : [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID]
        #expect(adapter.sessions.map(\.uid) == expected)
        #expect(adapter.sessions.allSatisfy { !$0.running })
        #expect(measurement.order == order && measurement.identity == nil)
        #expect(measurement.synthetic && measurement.outcome == .pending && measurement.recovered)
        #expect(measurement.finding == .sustained && measurement.sustainedSeconds == 60)
        #expect(progress == (0...60).map(String.init))
        try #require(labels.count == 2)
        #expect(labels[0].contains("Starting \(order.anchor) only"))
        #expect(labels[1].contains("Adding \(order.peer) once"))
        let paired = try #require(measurement.windows.last)
        let peer = try #require(paired.second)
        let anchorRMS = try #require(paired.first.rms)
        let peerRMS = try #require(peer.rms)
        #expect(abs(anchorRMS - (order == .ab ? 0.5 : 0.25)) < 0.001)
        #expect(abs(peerRMS - (order == .ab ? 0.25 : 0.5)) < 0.001)
        #expect(measurement.windows.allSatisfy { $0.first.rms != nil && ($0.second == nil || $0.second?.rms != nil) })
    }
}

@Test func stagedTransportCancellationStopsWithoutReverseOpening() throws {
    let adapter = SimulatedAdapter(scenario: "normal", leakLevel: 0)
    var cancelled = false
    #expect(throws: IndependentCapture.Problem.self) {
        try transportTrial(adapter).run(
            order: .ba,
            event: { name, detail in
                if name == "stagedProgress" && detail == "1" { cancelled = true }
            }, cancelled: { cancelled })
    }
    #expect(adapter.sessions.map(\.uid) == [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID])
    #expect(adapter.sessions.allSatisfy { !$0.running })
}

@Test func stagedTransportRecoveryFailureCannotPass() throws {
    let adapter = SimulatedAdapter(scenario: "normal", leakLevel: 0)
    let measurement = try transportTrial(adapter, recover: false).run(
        order: .ba, event: { _, _ in }, cancelled: { false })
    #expect(measurement.finding == .sustained && measurement.sustainedSeconds == 60)
    #expect(!measurement.recovered && measurement.outcome == .failed)
    #expect(adapter.sessions.map(\.uid) == [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID])
    #expect(adapter.sessions.allSatisfy { !$0.running })
}

@Test func stagedTransportRejectsIdentityAndRecognizesOnlyExactCommands() throws {
    #expect(StagedOrder(command: "capture-control-staged-ab") == .ab)
    #expect(StagedOrder(command: "capture-control-staged-ba") == .ba)
    #expect(StagedOrder(command: "capture-control-staged") == nil)
    #expect(StagedOrder(command: "capture-control-staged-AB") == nil)
    let adapter = SimulatedAdapter(scenario: "normal", leakLevel: 0)
    #expect(throws: RunContractError.invalidIdentity) {
        try transportTrial(adapter).run(identity: true, order: .ab, event: { _, _ in }, cancelled: { false })
    }
    #expect(adapter.sessions.isEmpty)
}
