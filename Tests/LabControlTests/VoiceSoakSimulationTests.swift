import Foundation
import Testing

@testable import LabControl

@Test func t50SoakBaselineAndDeterminism() throws {
    let first = try VoiceSoakSimulation.run(scenario: "voice-soak", duration: 2)
    let second = try VoiceSoakSimulation.run(scenario: "voice-soak", duration: 2)
    #expect(first.matchedExpectation && first.synthetic && first.stable && first.stopped)
    #expect(first.aToB.stable && first.bToA.stable)
    #expect(first.aToB.finishedWithSignal && first.bToA.finishedWithSignal)
    #expect(first.aToB.validSignalAndBounds && first.bToA.validSignalAndBounds)
    #expect(first.aToB.wrongFrames == 0 && first.bToA.wrongFrames == 0)
    #expect(first.aToB.stats.acceptedFrames == 48_024 && first.bToA.stats.acceptedFrames == 47_976)
    #expect(first.aToB.stats.renderedFrames == 47_976 && first.bToA.stats.renderedFrames == 48_024)
    #expect(first.aToB.maxCorrectionPPM <= 2_000 && first.bToA.maxCorrectionPPM <= 2_000)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    #expect(try encoder.encode(first) == encoder.encode(second))
}

@Test func t50SoakFaultsAffectOnlyTheirDirection() throws {
    let gap = try VoiceSoakSimulation.run(scenario: "voice-soak-gap", duration: 1)
    #expect(gap.matchedExpectation && !gap.stable && gap.stopped)
    #expect(!gap.aToB.stable && gap.bToA.stable)
    #expect(gap.aToB.gapOver100ms && gap.aToB.stats.underflows > 0)
    #expect(gap.aToB.stats.overflows == 0)
    #expect(gap.aToB.stats.discontinuities == gap.aToB.stats.underflows)
    #expect(gap.aToB.stats.acceptedFrames == 16_808 && gap.bToA.stats.acceptedFrames == 23_988)
    #expect(gap.aToB.stats.renderedFrames == 23_988 && gap.bToA.stats.renderedFrames == 24_012)
    #expect(gap.aToB.validSignalAndBounds && gap.bToA.validSignalAndBounds)
    #expect(gap.aToB.finishedWithSignal && gap.bToA.finishedWithSignal)
    let overflow = try VoiceSoakSimulation.run(scenario: "voice-soak-overflow", duration: 1)
    #expect(overflow.matchedExpectation && !overflow.stable && overflow.stopped)
    #expect(overflow.aToB.stable && !overflow.bToA.stable)
    #expect(overflow.bToA.stats.overflows == 1 && overflow.bToA.stats.droppedFrames > 0)
    #expect(overflow.bToA.stats.discontinuities == 1 && overflow.bToA.stats.underflows == 0)
    #expect(overflow.aToB.stats.acceptedFrames == 24_012 && overflow.bToA.stats.acceptedFrames == 23_988)
    #expect(overflow.aToB.stats.renderedFrames == 23_988 && overflow.bToA.stats.renderedFrames == 24_012)
    #expect(overflow.aToB.validSignalAndBounds && overflow.bToA.validSignalAndBounds)
    #expect(overflow.aToB.finishedWithSignal && overflow.bToA.finishedWithSignal)
}

@Test func t50SoakRejectsInvalidInputs() {
    for duration in [0.0, -1, 0.5, 1801, Double.infinity, Double.nan] {
        #expect(throws: VoiceSoakSimulation.Problem.self) {
            try VoiceSoakSimulation.run(scenario: "voice-soak", duration: duration)
        }
    }
    #expect(throws: VoiceSoakSimulation.Problem.self) {
        try VoiceSoakSimulation.run(scenario: "unknown", duration: 1)
    }
}
