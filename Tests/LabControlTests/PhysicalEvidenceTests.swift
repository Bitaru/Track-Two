import Foundation
import Testing

@testable import LabControl

private func physicalSnapshot() -> SilentRoutes.Snapshot {
    let input = SilentRoutes.Format(rate: 24_000, channels: 1)
    let output = SilentRoutes.Format(rate: 24_000, channels: 2)
    return .init(aInput: input, bInput: input, aOutput: output, bOutput: output)
}

func physicalPreflight(issue: SilentIssue? = nil, recovered: Bool = true) -> OutputPreflight {
    let routes = physicalSnapshot()
    let starts = [
        OutputStart(destinationA: false, routes: routes, seconds: 3, frames: 72_000, callbacks: 300),
        OutputStart(destinationA: true, routes: routes, seconds: 10, frames: 240_000, callbacks: 1_000)
    ]
    let stages = [
        OutputInputStage(
            withA: false, routes: routes, seconds: 3, bFrames: 72_000, bNonzeroSamples: 100,
            aFrames: nil, aNonzeroSamples: nil, outputFrames: 72_000, outputCallbacks: 300),
        OutputInputStage(
            withA: true, routes: routes, seconds: 10, bFrames: 240_000, bNonzeroSamples: 100,
            aFrames: 240_000, aNonzeroSamples: 100, outputFrames: 240_000, outputCallbacks: 1_000),
        OutputInputStage(
            withA: true, routes: routes, seconds: 10, bFrames: 240_000, bNonzeroSamples: 100,
            aFrames: 240_000, aNonzeroSamples: 100, outputFrames: 240_000, outputCallbacks: 1_000)
    ]
    return OutputPreflight(
        synthetic: false, starts: starts, issue: issue, recovered: recovered,
        inputStages: stages, localStopSucceeded: true)
}

func physicalRestored(_ scenario: RecoveryScenario = .reconnect) -> RecoveryMeasurement {
    var value = RecoveryMeasurement(scenario: scenario, synthetic: false)
    value.finding = .restored
    value.first = physicalPreflight(issue: .route, recovered: false)
    value.second = physicalPreflight()
    value.beforeIDs = [2, 3, 4, 5]
    value.afterIDs = value.beforeIDs
    value.beforeIdle = physicalSnapshot()
    value.afterIdle = physicalSnapshot()
    value.armed = true
    value.lostA = scenario == .reconnect
    value.willSleep = scenario == .sleepWake
    value.didWake = scenario == .sleepWake
    value.verifiedReady = true
    value.actionSeconds = 1
    value.returnSeconds = 3
    return value
}

@Test func t40PhysicalRestoredAllowsReusedIDsAndMissingOldIdle() throws {
    try RecoveryEvidence.validate(physicalRestored())
    try RecoveryEvidence.validate(physicalRestored(.sleepWake))
}

@Test func t40PhysicalRestoredRejectsMissingWitnessAndInvalidCleanup() throws {
    var value = physicalRestored()
    value.lostA = false
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored(.sleepWake)
    value.willSleep = false
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored()
    value.first?.localStopSucceeded = false
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored()
    value.afterIDs = [2, 2, 4, 5]
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored()
    value.returnSeconds = 2.9
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored()
    value.second = physicalPreflight(issue: .route)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40PhysicalSyntheticAndIncompletePreflightCannotPass() throws {
    var value = physicalRestored()
    value.second = OutputPreflight(
        synthetic: true, starts: [], issue: .route, recovered: true,
        inputStages: [], localStopSucceeded: true)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored()
    value.first = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored()
    value.verifiedReady = false
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = RecoveryMeasurement(scenario: .reconnect, synthetic: true)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40PhysicalRecheckAndStopFailuresNeedTheirWitnesses() throws {
    var value = physicalRestored()
    value.finding = .recheckDeclined
    value.second = nil
    value.verifiedReady = false
    try RecoveryEvidence.validate(value)
    value.afterIdle = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored()
    value.finding = .stopFailed
    value.second = nil
    value.afterIdle = nil
    value.afterIDs = []
    value.returnSeconds = nil
    value.verifiedReady = false
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.first?.localStopSucceeded = false
    try RecoveryEvidence.validate(value)
}

@Test func t40PhysicalPartialEvidenceRejectsContradictoryWitnesses() throws {
    var value = physicalRestored()
    value.actionSeconds = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored()
    value.beforeIdle = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored()
    value.finding = .recheckDeclined
    value.second = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40PhysicalActionTimeEvidenceRespectsScenarioBounds() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        let limit = scenario == .sleepWake ? 45.0 : 20.0
        for finding in [RecoveryMeasurement.Finding.restored, .recheckDeclined] {
            var value = physicalRestored(scenario)
            value.finding = finding
            if finding == .recheckDeclined {
                value.second = nil
                value.verifiedReady = false
            }
            for seconds in [0.0, limit] {
                value.actionSeconds = seconds
                let saved = try JSONEncoder().encode(value)
                let loaded = try JSONDecoder().decode(RecoveryMeasurement.self, from: saved)
                try RecoveryEvidence.validate(loaded)
            }
            for seconds in [-1.0, limit + 0.001] {
                value.actionSeconds = seconds
                let saved = try JSONEncoder().encode(value)
                let loaded = try JSONDecoder().decode(RecoveryMeasurement.self, from: saved)
                #expect(throws: (any Error).self) { try RecoveryEvidence.validate(loaded) }
            }
            for seconds in [Double.infinity, Double.nan] {
                value.actionSeconds = seconds
                #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
            }
        }
    }
}

@Test func t40PhysicalPendingKeepsPartialEvidence() throws {
    var value = RecoveryMeasurement(scenario: .reconnect, synthetic: false)
    try RecoveryEvidence.validate(value)
    #expect(value.outcome == .pending)
    value.finding = .noAction
    value.beforeIDs = [2, 3, 4, 5]
    value.beforeIdle = physicalSnapshot()
    value.first = physicalPreflight()
    value.armed = true
    try RecoveryEvidence.validate(value)
    #expect(value.outcome == .pending)
    value.finding = .unexpectedChange
    value.first = nil
    try RecoveryEvidence.validate(value)
    #expect(value.outcome == .failed)
}
