import Foundation
import Testing
@testable import LabControl

@Test func simulationDefaultScenariosMatchAtMinimumDuration() throws {
    for scenario in ["normal", "silent-microphone", "clock-drift", "callback-gap",
                     "format-change", "disconnect", "reconnect", "startup-failure",
                     "conversation", "buffer-overflow", "starvation"] {
        let result = try AudioSimulation.run(scenario: scenario, duration: 1)
        #expect(result.matchedExpectation, "\(scenario)")
    }
}

@Test func simulationNormalUsesDistinctPCMAndBothOrders() throws {
    let result = try AudioSimulation.run(scenario: "normal", duration: 1)
    #expect(result.synthetic && result.report.synthetic && result.matchedExpectation)
    #expect(result.report.outcome == .pending)
    #expect(result.report.microphoneIndependence == .notTested)
    #expect(result.report.orders.map(\.order) == ["A->B", "B->A"])
    for order in result.report.orders {
        #expect(order.status == .pass)
        let first = try #require(order.first)
        let second = try #require(order.second)
        #expect(first.frames == first.sampleBuffers * 480)
        #expect(second.frames == second.sampleBuffers * 320)
        #expect(first.observedFormat?.contains("24000.0 Hz") == true)
        #expect(second.observedFormat?.contains("16000.0 Hz") == true)
        #expect(first.rms == 0.5 && second.rms == 0.25)
    }
}

@Test func simulationSilenceDoesNotBecomeTransportFailure() throws {
    let result = try AudioSimulation.run(scenario: "silent-microphone", duration: 1)
    #expect(result.matchedExpectation)
    #expect(result.diagnostics.secondFrames > 0 && result.diagnostics.secondNonzeroSamples == 0)
    #expect(result.report.orders.allSatisfy { $0.status == .pass && $0.signal == .inconclusive })
}

@Test func simulationFaultsAreObservedAndClassified() throws {
    for scenario in ["callback-gap", "format-change", "disconnect", "startup-failure"] {
        let result = try AudioSimulation.run(scenario: scenario, duration: 1)
        #expect(result.matchedExpectation, "\(scenario)")
        #expect(result.report.outcome == .failed)
        #expect(result.report.orders.allSatisfy { $0.status == .fail })
        switch scenario {
        case "callback-gap": #expect(result.diagnostics.callbackGaps > 0)
        case "format-change": #expect(result.diagnostics.formatChanges == 2)
        case "disconnect": #expect(result.diagnostics.disconnects == 2)
        default: #expect(result.diagnostics.startupFailures == 2)
        }
    }
}

@Test func simulationSchedulerAndBoundedQueuesExposeFaults() throws {
    let drift = try AudioSimulation.run(scenario: "clock-drift", duration: 1)
    #expect(drift.matchedExpectation && drift.diagnostics.secondBuffers > drift.diagnostics.firstBuffers)
    let reconnect = try AudioSimulation.run(scenario: "reconnect", duration: 1)
    #expect(reconnect.matchedExpectation && reconnect.diagnostics.reconnects == 2)
    #expect(reconnect.diagnostics.staleBlocks == 2)
    #expect(reconnect.diagnostics.outageCallbacks == 8)
    #expect(abs(reconnect.diagnostics.outageSeconds - 0.16) < 0.000001)
    #expect(reconnect.diagnostics.resumedFrames > 0)
    #expect(reconnect.diagnostics.secondFrames ==
            (reconnect.diagnostics.firstBuffers - reconnect.diagnostics.outageCallbacks) * 320)
    #expect(reconnect.report.orders.allSatisfy {
        $0.status == .pass && $0.second?.resolvedUniqueID == "synthetic-B"
    })
    let overflow = try AudioSimulation.run(scenario: "buffer-overflow", duration: 1)
    #expect(overflow.matchedExpectation && overflow.diagnostics.droppedBlocks > 0)
    let starvation = try AudioSimulation.run(scenario: "starvation", duration: 1)
    #expect(starvation.matchedExpectation && starvation.diagnostics.underflows > 0)
}

@Test func simulationConversationHasTurnsOverlapAndAdjustableLeak() throws {
    let isolated = try AudioSimulation.run(scenario: "conversation", duration: 1, leakLevel: 0)
    let leaking = try AudioSimulation.run(scenario: "conversation", duration: 1, leakLevel: 0.5)
    #expect(isolated.matchedExpectation && leaking.matchedExpectation)
    #expect(isolated.report.orders.allSatisfy { $0.signal == .pass })
    #expect(leaking.report.orders.allSatisfy { $0.signal == .pass })
    #expect(isolated.diagnostics.soloBlocks > 0 && isolated.diagnostics.overlapBlocks > 0)
    #expect(isolated.diagnostics.leakBlocks > 0)
    #expect(leaking.diagnostics.firstNonzeroSamples > isolated.diagnostics.firstNonzeroSamples)
    #expect(leaking.diagnostics.secondNonzeroSamples > isolated.diagnostics.secondNonzeroSamples)
    let windows = try #require(isolated.report.orders.first?.windows)
    #expect(windows.contains { $0.first.nonzeroSamples > 0 && $0.second.nonzeroSamples == 0 })
    #expect(windows.contains { $0.first.nonzeroSamples > 0 && $0.second.nonzeroSamples > 0 })
}

@Test func simulationIsDeterministicAndRejectsInvalidInputs() throws {
    let first = try AudioSimulation.run(scenario: "normal", duration: 1)
    let second = try AudioSimulation.run(scenario: "normal", duration: 1)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    #expect(try encoder.encode(first) == encoder.encode(second))
    #expect(throws: AudioSimulation.Problem.self) { try AudioSimulation.run(scenario: "Normal", duration: 1) }
    for duration in [0.0, 1801, .infinity, .nan] {
        #expect(throws: AudioSimulation.Problem.self) { try AudioSimulation.run(scenario: "normal", duration: duration) }
    }
    #expect(throws: AudioSimulation.Problem.self) {
        try AudioSimulation.run(scenario: "conversation", duration: 1, leakLevel: -0.1)
    }
}
