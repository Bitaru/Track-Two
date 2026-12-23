import ConversationCore
import Foundation

enum ArbiterHiddenRehearsal {
    static let scenarios = ["arbitrate-hidden", "arbitrate-hidden-b", "arbitrate-hidden-direct",
                            "arbitrate-hidden-stuck"]

    static func run(scenario: String) throws -> ArbiterRehearsal {
        let fixture = try ArbiterFixture(hidden: true)
        let pairB = scenario == "arbitrate-hidden-b"
        let direct = scenario == "arbitrate-hidden-direct"
        let stuck = scenario == "arbitrate-hidden-stuck"
        fixture.initial = pairB ? ArbiterFixture.hiddenB : ArbiterFixture.hiddenA
        fixture.defaultsBefore = pairB ? .init(input: 11, output: 12, systemOutput: 12)
            : .init(input: 21, output: 22, systemOutput: 22)
        fixture.defaultsAfter = fixture.defaultsBefore
        fixture.returnAt = stuck ? .infinity : 0.2
        fixture.returned = routes(pairB: pairB, virtual: !direct)
        if !direct && !stuck {
            fixture.onSinkStart = { fixture in
                if pairB {
                    fixture.sinkCallbacks = 1
                    fixture.sinkFrames = 960
                }
                fixture.returned = routes(pairB: pairB, virtual: false)
            }
        }
        let (outcome, summary) = try fixture.run(mode: .hiddenRecovery)
        let observations = fixture.events.map { ArbiterRehearsal.Observation(kind: $0.0, value: $0.1) }
        let expected = matches(fixture, observations: observations, outcome: outcome, summary: summary,
                               scenario: scenario)
        return ArbiterRehearsal(scenario: scenario, outcome: outcome, summary: summary,
                                requestCount: fixture.submitted, leaveCount: fixture.left,
                                captureCount: fixture.captures, observations: observations,
                                matchedExpectation: expected)
    }

    private static func matches(
        _ fixture: ArbiterFixture, observations: [ArbiterRehearsal.Observation], outcome: RunOutcome,
        summary: String, scenario: String
    ) -> Bool {
        let pairB = scenario == "arbitrate-hidden-b"
        let stuck = scenario == "arbitrate-hidden-stuck"
        let output = scenario != "arbitrate-hidden-direct" && !stuck
        let kinds = observations.map(\.kind)
        let role = pairB ? "B" : "A"
        let start = observations.first { $0.kind == "outputStart" }?.value ?? ""
        let progress = observations.first { $0.kind == "outputProgress" }?.value ?? ""
        let elapsed = (fixture.sinkStopTime ?? 0) - (fixture.sinkStartTime ?? 0)
        let outputOrder: Bool
        if let startIndex = kinds.firstIndex(of: "outputStart"),
           let progressIndex = kinds.firstIndex(of: "outputProgress"),
           let stopIndex = kinds.firstIndex(of: "outputStop"),
           let cleanupIndex = kinds.firstIndex(of: "cleanup"),
           let leaveIndex = kinds.firstIndex(of: "leave") {
            outputOrder = startIndex < progressIndex && progressIndex < stopIndex
                && stopIndex < cleanupIndex && cleanupIndex < leaveIndex
        } else {
            outputOrder = false
        }
        let outputMatches = output
            ? fixture.sinkIDs == [pairB ? 22 : 12] && fixture.sinkStarts == 1 && fixture.sinkStops == 1
                && fixture.sinkReleases == 1 && !fixture.sinkRunning && elapsed <= 5.000_001
                && start.contains(role) && outputOrder
                && (fixture.leaveTime ?? 0) - (fixture.sinkStopTime ?? 0) >= 0.5
                && progress.contains(pairB ? "frames: 960" : "frames: 0")
            : fixture.sinkIDs.isEmpty && fixture.sinkStarts == 0 && fixture.sinkStops == 0
        return outcome == (stuck ? .pending : .passed) && fixture.submitted == 1 && fixture.left == 1
            && fixture.captures == 0 && outputMatches && kinds.filter { $0 == "completion" }.count == 1
            && kinds.contains("arbitration") && kinds.contains("leave") && kinds.contains("routes")
            && observations.filter { $0.kind == "defaults" }.allSatisfy {
                $0.value == (pairB ? "Input: A; playback: A; alert: A." : "Input: B; playback: B; alert: B.")
            }
            && kinds.contains("defaults") && kinds.contains("cleanup") == !stuck
            && !kinds.contains("capture") && !kinds.contains("finding")
            && (!stuck || (kinds.contains("heartbeat") && summary.contains("Bluetooth")))
            && fixture.time <= 10.000_001
            && observations.filter { $0.kind == "completion" }.allSatisfy {
                $0.value.contains("changed flag yes") && $0.value.contains("error no")
            }
    }

    private static func routes(pairB: Bool, virtual: Bool) -> RouteSnapshot {
        RouteSnapshot(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
                      bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
                      aProfile: virtual && !pairB ? .virtual : .media,
                      bProfile: virtual && pairB ? .virtual : .media, bIsDefaultOutput: !pairB)
    }
}
