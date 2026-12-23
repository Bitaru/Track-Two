import ConversationCore

public struct HandoffSimulation: Encodable, Sendable {
    public let scenario: String
    public let synthetic = true
    public let matchedExpectation: Bool
    public let finding: String
    public let report: MicrophoneHandoff.Report?

    public static func run(scenario: String) throws -> Self {
        guard ["handoff-normal", "handoff-silent", "handoff-stuck"].contains(scenario) else {
            throw AudioSimulation.Problem.invalidScenario
        }
        let adapter = SimulatedAdapter(scenario: scenario == "handoff-silent" ? "silent-microphone" : "normal",
                                       leakLevel: 0)
        let listening = RouteIsolation.Output(rate: 48_000, channels: 2)
        let voice = RouteIsolation.Output(rate: 24_000, channels: 1)
        var releasedAt = 0.0
        var activeDuringWait = false
        let isolation = RouteIsolation {
            if adapter.sessions.contains(where: \.running) { activeDuringWait = true }
            let delayed = !adapter.sessions.isEmpty && (scenario == "handoff-stuck" || adapter.now() - releasedAt < 2.2)
            return RouteIsolation.Profile(first: delayed ? voice : listening, second: listening)
        }
        let report: MicrophoneHandoff.Report?
        let finding: String
        do {
            let measured = try HandoffCapture.run(first: SimulatedAdapter.firstUID, second: SimulatedAdapter.secondUID,
                duration: 10, adapter: adapter, isolation: isolation, event: { name, _ in
                    if name == "stopped" { releasedAt = adapter.now() }
                }, cancelled: { false })
            report = measured
            finding = measured.finding.rawValue
        } catch RouteIsolation.Blocked.unstable {
            report = nil
            finding = "blocked"
        }
        let expected = scenario == "handoff-stuck" ? "blocked" : scenario == "handoff-silent" ? "silent" : "completed"
        let count = expected == "blocked" ? 1 : expected == "silent" ? 2 : 3
        let order = [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID, SimulatedAdapter.firstUID]
        let matched = finding == expected && !activeDuringWait && adapter.sessions.allSatisfy { !$0.running } &&
            adapter.sessions.map(\.uid).elementsEqual(order.prefix(count))
        return Self(scenario: scenario, matchedExpectation: matched, finding: finding, report: report)
    }
}
