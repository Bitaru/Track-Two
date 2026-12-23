import ConversationCore

public struct StagedSimulation: Encodable, Sendable {
    let scenario: String
    let synthetic = true
    public let matchedExpectation: Bool
    let report: StagedCapture.Measurement

    public static func run(scenario: String) throws -> Self {
        let expected: StagedPair.Finding
        let expectedIdentity: StagedIdentity.Finding?
        let input: String
        let order: StagedOrder?
        switch scenario {
        case "staged-ab", "staged-ab-silent", "staged-ab-drop", "staged-ab-gap":
            order = .ab
        case "staged-ba", "staged-ba-silent", "staged-ba-drop", "staged-ba-gap":
            order = .ba
        default:
            order = nil
        }
        switch scenario {
        case "staged-ab", "staged-ba": (input, expected, expectedIdentity) = (scenario, .sustained, nil)
        case "staged-ab-silent", "staged-ba-silent": (input, expected, expectedIdentity) = (scenario, .silentPeer, nil)
        case "staged-ab-drop", "staged-ba-drop": (input, expected, expectedIdentity) = (scenario, .lostPeer, nil)
        case "staged-ab-gap", "staged-ba-gap": (input, expected, expectedIdentity) = (scenario, .stalled, nil)
        case "staged-slow": (input, expected, expectedIdentity) = (scenario, .sustained, nil)
        case "staged-silent": (input, expected, expectedIdentity) = ("silent-microphone", .silentPeer, nil)
        case "staged-drop": (input, expected, expectedIdentity) = (scenario, .lostPeer, nil)
        case "staged-identity": (input, expected, expectedIdentity) = (scenario, .sustained, .separated)
        case "staged-identity-duplicate": (input, expected, expectedIdentity) = (scenario, .sustained, .inconclusive)
        case "staged-identity-silent": (input, expected, expectedIdentity) = (scenario, .silentPeer, .incomplete)
        case "staged-identity-drop": (input, expected, expectedIdentity) = (scenario, .lostPeer, .incomplete)
        default: throw AudioSimulation.Problem.invalidScenario
        }
        let adapter = SimulatedAdapter(scenario: input, leakLevel: 0)
        let output = RouteIsolation.Output(rate: 48_000, channels: 2)
        let isolation = RouteIsolation {
            adapter.sessions.contains(where: \.running) ? nil : .init(first: output, second: output)
        }
        let trial = StagedCapture(
            first: SimulatedAdapter.firstUID, second: SimulatedAdapter.secondUID,
            adapter: adapter, isolation: isolation
        ) { paired in
            let active = adapter.sessions.count { $0.running }
            guard paired ? active == 2 : active <= 1 else {
                throw RunContractError.invalidIdentity
            }
        }
        let report = try trial.run(
            identity: expectedIdentity != nil, order: order,
            event: { kind, value in
                if kind == "identityCue" { adapter.identityCue = value }
            }, cancelled: { false })
        let matched =
            report.synthetic && report.finding == expected && report.identity?.finding == expectedIdentity
            && report.recovered && report.order == order
            && adapter.sessions.map(\.uid)
                == (order == .ba
                    ? [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID]
                    : [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID])
            && adapter.sessions.allSatisfy { !$0.running && $0.starts == 1 }
        return Self(scenario: scenario, matchedExpectation: matched, report: report)
    }
}
