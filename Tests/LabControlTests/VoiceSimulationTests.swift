import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func voiceSimulationNormalAndDeterminism() throws {
    let first = try VoiceSimulation.run(scenario: "voice-normal", duration: 1)
    let second = try VoiceSimulation.run(scenario: "voice-normal", duration: 1)
    #expect(first.matchedExpectation)
    #expect(first.synthetic)
    #expect(first.aToB.overflows == 0 && first.bToA.overflows == 0)
    #expect(first.aToB.underflows == 0 && first.bToA.underflows == 0)
    #expect(first.phases.count == 3)
    #expect(first.phases[0].destinationA.nonzeroSamples == 0)
    #expect(first.phases[1].destinationB.nonzeroSamples == 0)
    #expect(first.phases[2].destinationA.sourceBPower > first.phases[2].destinationA.sourceAPower)
    #expect(first.phases[2].destinationB.sourceAPower > first.phases[2].destinationB.sourceBPower)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    #expect(try encoder.encode(first) == encoder.encode(second))
}

@Test func voiceSimulationScaledDriftAndFaults() throws {
    let drift = try VoiceSimulation.run(scenario: "voice-drift", duration: 10)
    #expect(drift.matchedExpectation)
    #expect(drift.aToB.correctionPPM > 0 && drift.aToB.correctionPPM <= 2000)
    #expect(drift.bToA.correctionPPM < 0 && drift.bToA.correctionPPM >= -2000)
    #expect(drift.aToB.overflows == 0 && drift.bToA.overflows == 0)
    #expect(drift.aToB.underflows == 0 && drift.bToA.underflows == 0)
    #expect(drift.maxSoftwareQueueDelaySeconds <= 0.13)
    for name in ["voice-unequal", "voice-gap", "voice-overflow", "voice-format", "voice-disconnect", "voice-restart"] {
        let result = try VoiceSimulation.run(scenario: name, duration: 1)
        #expect(result.matchedExpectation, "\(name): \(result.reason)")
        if name != "voice-unequal" { #expect(result.recovery) }
        if name == "voice-unequal" {
            #expect(result.aToB.overflows == 0 && result.bToA.overflows == 0)
            #expect(result.aToB.underflows == 0 && result.bToA.underflows == 0)
        }
        if name == "voice-restart" { #expect(result.generations == 6) }
        if name == "voice-overflow" { #expect(result.aToB.overflows > 0) }
        if name == "voice-gap" { #expect(result.aToB.underflows > 0) }
    }
}

@Test func voiceSimulationRejectsInvalidDurationsAndNames() {
    for duration in [0.0, -1, 0.5, 301, Double.infinity, Double.nan] {
        #expect(throws: VoiceProgram.Problem.self) {
            try VoiceSimulation.run(scenario: "voice-normal", duration: duration)
        }
    }
    #expect(throws: VoiceSimulation.Problem.self) {
        try VoiceSimulation.run(scenario: "unknown", duration: 1)
    }
}

@Test func voicePatchCrossRoutesBothRoleOrdersAndKeepsStableLane() throws {
    for swapped in [false, true] {
        let formatA = SilentRoutes.Format(rate: swapped ? 16_000 : 24_000, channels: 1)
        let formatB = SilentRoutes.Format(rate: swapped ? 24_000 : 16_000, channels: 2)
        let routes = SilentRoutes.Snapshot(aInput: formatA, bInput: formatB, aOutput: formatA, bOutput: formatB)
        let patch = try VoicePatch(routes: routes, limitSeconds: 2)
        #expect(patch.input(sourceA: true) === patch.output(destinationA: false))
        #expect(patch.input(sourceA: false) === patch.output(destinationA: true))
        #expect(patch.aToB.inputRate == formatA.rate && patch.aToB.outputRate == formatB.rate)
        #expect(patch.bToA.inputRate == formatB.rate && patch.bToA.outputRate == formatA.rate)
        patch.select(.aToB)
        let samples = [Float](repeating: 0.2, count: Int(formatA.rate * 0.05))
        #expect(samples.withUnsafeBytes { patch.aToB.push($0.baseAddress!, frames: samples.count, float32: true) })
        patch.select(.both)
        var output = [Float](repeating: 0, count: 100)
        _ = output.withUnsafeMutableBufferPointer {
            patch.output(destinationA: false).render($0.baseAddress!, frames: $0.count, channels: 1)
        }
        #expect(output.contains { $0 != 0 })
        patch.invalidate()
        patch.select(.both)
        #expect(!samples.withUnsafeBytes { patch.aToB.push($0.baseAddress!, frames: samples.count, float32: true) })
        _ = output.withUnsafeMutableBufferPointer {
            patch.output(destinationA: false).render($0.baseAddress!, frames: $0.count, channels: 1)
        }
        #expect(output.allSatisfy { $0 == 0 })
    }
}
