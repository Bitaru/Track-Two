import ConversationCore
import Testing

@testable import LabControl

@Test func stagedTransportSimulationsExerciseBothOrdersAndFaults() throws {
    for (name, order) in [("staged-ab", StagedOrder.ab), ("staged-ba", .ba)] {
        for (suffix, finding) in [
            ("", StagedPair.Finding.sustained), ("-silent", .silentPeer),
            ("-drop", .lostPeer), ("-gap", .stalled)
        ] {
            let scenario = name + suffix
            let adapter = SimulatedAdapter(scenario: scenario, leakLevel: 0)
            let output = RouteIsolation.Output(rate: 48_000, channels: 2)
            let isolation = RouteIsolation {
                adapter.sessions.contains(where: \.running) ? nil : .init(first: output, second: output)
            }
            let capture = StagedCapture(
                first: SimulatedAdapter.firstUID, second: SimulatedAdapter.secondUID,
                adapter: adapter, isolation: isolation, verify: { _ in })
            let report = try capture.run(order: order, event: { _, _ in }, cancelled: { false })
            let expectedUIDs =
                order == .ab
                ? [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID]
                : [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID]
            #expect(adapter.sessions.map(\.uid) == expectedUIDs)
            #expect(adapter.sessions.allSatisfy { $0.starts == 1 && !$0.running })
            #expect(report.synthetic && report.order == order && report.identity == nil)
            #expect(report.finding == finding && report.recovered && report.outcome != .passed)
            let paired = Array(report.windows.drop { $0.second == nil })
            let first = try #require(paired.first)
            let initialPeer = try #require(first.second)
            #expect(initialPeer.frames > 0 && initialPeer.nonzeroSamples == 0 && initialPeer.rms == 0)
            #expect(abs((first.first.rms ?? 0) - (order == .ab ? 0.5 : 0.25)) < 0.001)
            let last = try #require(paired.last)
            let lastPeer = try #require(last.second)
            switch suffix {
            case "":
                #expect(report.sustainedSeconds == 60)
                let joint = try #require(paired.firstIndex { ($0.second?.nonzeroSamples ?? 0) > 0 })
                #expect(paired.dropFirst(joint + 1).reduce(0) { $0 + $1.seconds } == 60)
                #expect(abs((lastPeer.rms ?? 0) - (order == .ab ? 0.25 : 0.5)) < 0.001)
                #expect(lastPeer.frames > 0 && lastPeer.nonzeroSamples == lastPeer.frames)
            case "-silent":
                #expect(report.sustainedSeconds == 0 && lastPeer.frames > 0 && lastPeer.nonzeroSamples == 0)
            case "-drop":
                #expect(report.sustainedSeconds > 58 && report.sustainedSeconds < 60)
                #expect(lastPeer.frames > 0 && lastPeer.nonzeroSamples == 0)
                #expect(paired.contains { ($0.second?.nonzeroSamples ?? 0) > 0 })
            default:
                #expect(report.sustainedSeconds > 0 && report.sustainedSeconds < 2)
                #expect(lastPeer.frames == 0 && last.first.frames > 0)
                #expect(adapter.sessions[1].callbackGaps > 0 && adapter.sessions[0].callbackGaps == 0)
            }
            let simulation = try StagedSimulation.run(scenario: scenario)
            #expect(simulation.matchedExpectation && simulation.report.finding == finding)
            #expect(simulation.report.order == order && simulation.report.outcome != .passed)
        }
    }
}
