public struct TransitionSimulationReport: Codable, Sendable {
    public let scenario: String
    public let synthetic: Bool
    public let matchedExpectation: Bool
    public let missedCallbacks: UInt64
    public let report: TransitionReport
}

public enum TransitionSimulation {
    public static func run(scenario: String) throws -> TransitionSimulationReport {
        let expected: String
        switch scenario {
        case "transition-persistent": expected = "persistent"
        case "transition-recovered": expected = "recovered"
        case "transition-not-recovered": expected = "not-recovered"
        case "transition-gap": expected = "transport-failure"
        default: throw AudioSimulation.Problem.invalidScenario
        }
        let adapter = SimulatedAdapter(scenario: scenario, leakLevel: 0)
        let report = try TransitionCapture.run(firstUID: SimulatedAdapter.firstUID,
                                               secondUID: SimulatedAdapter.secondUID,
                                               duration: 10, adapter: adapter,
                                               onEvent: { _, _ in }, cancelled: { false })
        let missed = adapter.sessions.first?.callbackGaps ?? 0
        let lifecycle = adapter.sessions.map(\.uid) == [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID] &&
            adapter.sessions.allSatisfy { !$0.running }
        let matched = lifecycle && report.synthetic && report.finding == expected &&
            matchesStages(report, expected: expected, missed: missed)
        return TransitionSimulationReport(scenario: scenario, synthetic: true, matchedExpectation: matched,
                                          missedCallbacks: missed, report: report)
    }

    private static func matchesStages(_ report: TransitionReport, expected: String, missed: UInt64) -> Bool {
        if expected == "transport-failure" {
            return report.outcome == .failed && missed > 0 && report.stages.first?.name == "before"
        }
        guard report.outcome == .pending, missed == 0,
              report.stages.map(\.name) == ["before", "together", "after"] else {
            return false
        }
        return report.stages.allSatisfy { stage in
            let paired = stage.name == "together"
            let silent = (paired && expected == "recovered") || (stage.name != "before" && expected == "not-recovered")
            return !stage.windows.isEmpty && stage.windows.allSatisfy { window in
                let peer = window.first
                let source = window.second
                let hasZerosOnly = source.zeroSamples == source.frames && source.nonzeroSamples == 0
                return (paired ? (peer?.nonzeroSamples ?? 0) > 0 : peer == nil) &&
                    source.frames > 0 && source.sampleBuffers > 0 &&
                    (silent ? hasZerosOnly : source.nonzeroSamples > 0)
            }
        }
    }
}
