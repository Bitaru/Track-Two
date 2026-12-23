import Foundation
import Testing

@testable import LabControl

private func shutdownPending(_ source: OutputPreflight) -> OutputPreflight {
    OutputPreflight(
        synthetic: source.synthetic, starts: source.starts, issue: source.issue ?? .cleanup,
        recovered: false, inputStages: source.inputStages, localStopSucceeded: nil,
        inputFailure: source.inputFailure)
}

private func shutdownFirst(_ scenario: RecoveryScenario) -> RecoveryMeasurement {
    var value = physicalRestored(scenario)
    value.finding = .shutdownTimedOut
    value.first = shutdownPending(value.first!)
    value.second = nil
    value.afterIDs = []
    value.afterIdle = nil
    value.returnSeconds = nil
    value.verifiedReady = false
    value.shutdown = .init(phase: .outputA, elapsedSeconds: 2)
    return value
}

@Test func t40ShutdownFirstAndSecondEvidence() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        var first = shutdownFirst(scenario)
        try RecoveryEvidence.validate(first)
        first.armed = false
        first.lostA = false
        first.willSleep = false
        first.didWake = false
        first.actionSeconds = nil
        first.beforeIDs = []
        first.beforeIdle = nil
        try RecoveryEvidence.validate(first)

        var second = physicalRestored(scenario)
        second.finding = .shutdownTimedOut
        second.second = shutdownPending(second.second!)
        second.shutdown = .init(phase: .release, elapsedSeconds: 0)
        try RecoveryEvidence.validate(second)
        second.first = shutdownPending(second.first!)
        #expect(throws: (any Error).self) { try RecoveryEvidence.validate(second) }
    }
}

@Test func t40ShutdownRejectsContradictoryEvidence() throws {
    var value = shutdownFirst(.sleepWake)
    value.shutdown = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.shutdown = .init(phase: .idle, elapsedSeconds: .infinity)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.shutdown = .init(phase: .idle, elapsedSeconds: -1)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.shutdown = .init(phase: .idle, elapsedSeconds: 1)
    value.first = physicalPreflight(issue: .cleanup, recovered: false)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored(.sleepWake)
    value.shutdown = .init(phase: .queued, elapsedSeconds: 45)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40ShutdownWakeBoundariesAndOrdering() throws {
    var value = physicalRestored(.sleepWake)
    value.returnSeconds = 45
    value.wakeSeconds = 45
    try RecoveryEvidence.validate(value)
    value.wakeSeconds = 45.01
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.wakeSeconds = 4
    value.returnSeconds = 3
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.wakeSeconds = -.infinity
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = shutdownFirst(.sleepWake)
    value.finding = .lateWake
    value.shutdown = nil
    value.first = physicalPreflight(issue: .route, recovered: false)
    value.didWake = false
    value.wakeSeconds = 45.01
    try RecoveryEvidence.validate(value)
    value.wakeSeconds = 45
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.finding = .noWake
    value.wakeSeconds = 46
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40ShutdownLegacyOptionalRoundTrip() throws {
    let legacy = physicalRestored(.sleepWake)
    let data = try JSONEncoder().encode(legacy)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["wakeSeconds"] == nil)
    #expect(object["shutdown"] == nil)
    let decoded = try JSONDecoder().decode(RecoveryMeasurement.self, from: data)
    #expect(decoded.wakeSeconds == nil)
    #expect(decoded.shutdown == nil)
    try RecoveryEvidence.validate(decoded)
}
