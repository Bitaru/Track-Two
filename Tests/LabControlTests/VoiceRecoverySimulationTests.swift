import Foundation
import Testing

@testable import LabControl

@Test func t40VoiceRecoveryCyclesUseFreshRoutesAndReleaseResources() throws {
    let report = try VoiceRecoverySimulation.run()
    #expect(report.matchedExpectation)
    #expect(report.scenario == "voice-recovery" && report.synthetic)
    #expect(report.cycles.map(\.generation) == [1, 2, 3, 4, 5])
    #expect(report.cycles.map(\.terminalCause) == ["disconnect", "format", "cancelled", "stopped", "stopped"])
    #expect(report.cycles.map(\.rate) == [48_000, 48_000, 44_100, 44_100, 44_100])
    #expect(Set(report.cycles.flatMap(\.deviceIDs)).count == 20)
    #expect(report.cycles.allSatisfy { $0.uids == report.cycles[0].uids })
    for cycle in report.cycles {
        #expect(cycle.inputStarts == 2 && cycle.inputStops == 2)
        #expect(cycle.outputStarts == 2 && cycle.outputStops == 2)
        #expect(cycle.activePaths == 0 && cycle.releaseSeconds <= 8 && cycle.released && cycle.stoppedOnce)
        #expect(cycle.observedRates == Array(repeating: cycle.rate, count: 4))
        #expect(cycle.observedChannels == [1, 1, 2, 2])
        #expect(cycle.faultStopped && cycle.lanesInvalidated)
        #expect(cycle.postStopInputRejected && cycle.postStopOutputSilent)
        #expect(cycle.audibleA > 0 && cycle.audibleB > 0)
        #expect(cycle.wrongA == 0 && cycle.wrongB == 0)
    }
    for cycle in report.cycles.dropFirst() {
        #expect(cycle.staleInputRejected && cycle.staleOutputSilent && cycle.newLanesUnaffected)
    }
}

@Test func t40VoiceRecoveryEncodingIsDeterministic() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let first = try encoder.encode(VoiceRecoverySimulation.run())
    let second = try encoder.encode(VoiceRecoverySimulation.run())
    #expect(first == second)
}
