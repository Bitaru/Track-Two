import Testing
@testable import LabControl

@Test func transitionSimulationFollowsPeerLifecycle() throws {
    for (scenario, signals) in [("persistent", [true, true, true]), ("recovered", [true, false, true]),
                                ("not-recovered", [true, false, false])] {
        let result = try TransitionSimulation.run(scenario: "transition-\(scenario)")
        #expect(result.matchedExpectation && result.synthetic && result.report.outcome == .pending)
        #expect(result.report.finding == scenario)
        #expect(result.report.stages.map(\.name) == ["before", "together", "after"])
        for (stage, audible) in zip(result.report.stages, signals) {
            let frames = stage.windows.reduce(0) { $0 + $1.second.frames }
            #expect(frames == 160_000)
            if audible {
                #expect(stage.windows.allSatisfy { abs($0.second.rms - 0.25) < 1e-12 })
            } else {
                #expect(stage.windows.allSatisfy { $0.second.rms == 0 })
            }
            if stage.name == "together" {
                #expect(stage.windows.allSatisfy { $0.first?.rms == 0.5 })
            } else {
                #expect(stage.windows.allSatisfy { $0.first == nil })
            }
        }
    }
}

@Test func transitionSimulationDoesNotCountMissedCallbacksAsSilence() throws {
    let result = try TransitionSimulation.run(scenario: "transition-gap")
    #expect(result.matchedExpectation && result.missedCallbacks > 0)
    #expect(result.report.finding == "transport-failure" && result.report.outcome == .failed)
    #expect(result.report.stages.allSatisfy { stage in stage.windows.allSatisfy { $0.second.zeroSamples == 0 } })
    #expect(throws: AudioSimulation.Problem.self) { try TransitionSimulation.run(scenario: "transition-unknown") }
}
