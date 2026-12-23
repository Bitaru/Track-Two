import Foundation
import Testing

@testable import LabControl

private func t40WakeAlertFallbackValue() -> RecoveryMeasurement {
    var value = physicalRestored(.sleepWake)
    value.defaultsBeforeSleep = .init(microphone: .pairB, playback: .pairB, alerts: .pairA)
    value.defaultsAfterWake = .init(microphone: .pairB, playback: .pairB, alerts: .builtIn)
    value.wakePolicy = .alertFallback
    return value
}

private func t40WakeAlertFallbackMatches(_ value: RecoveryMeasurement) -> [RecoveryRoleMatch] {
    zip(value.beforeIDs, value.afterIDs).map { .init(beforeID: $0.0, afterID: $0.1) }
}

@Test func t40WakeAlertFallbackMirrorRoundTripAndMarkdown() throws {
    let value = t40WakeAlertFallbackValue()
    try RecoveryEvidence.validate(value)
    let data = try JSONEncoder().encode(value)
    let decoded = try JSONDecoder().decode(RecoveryMeasurement.self, from: data)
    #expect(decoded.wakeRoleMatches == nil)
    try RecoveryEvidence.validate(decoded)
    let markdown = ReportRenderer.recoveryDefaultsMarkdown(decoded).joined(separator: "\n")
    #expect(markdown.contains("microphone and playback remained on B; alerts moved from A to built-in output"))
}

@Test func t40WakeAlertFallbackRemappedProofRoundTrip() throws {
    var value = t40WakeAlertFallbackValue()
    value.afterIDs = [6, value.beforeIDs[0], 7, value.beforeIDs[2]]
    value.wakeRoleMatches = t40WakeAlertFallbackMatches(value)
    try RecoveryEvidence.validate(value)
    let decoded = try JSONDecoder().decode(RecoveryMeasurement.self, from: JSONEncoder().encode(value))
    #expect(decoded.wakeRoleMatches == value.wakeRoleMatches)
    try RecoveryEvidence.validate(decoded)
}

@Test func t40WakeAlertFallbackRejectsForgedProof() throws {
    var value = t40WakeAlertFallbackValue()
    value.afterIDs = [6, value.beforeIDs[0], 7, value.beforeIDs[2]]
    let matches = t40WakeAlertFallbackMatches(value)
    for proof in [[], Array(matches.dropLast()), [matches[1], matches[0], matches[2], matches[3]],
                  [matches[0], matches[0], matches[2], matches[3]],
                  [.init(beforeID: 99, afterID: matches[0].afterID)] + Array(matches.dropFirst()),
                  [.init(beforeID: matches[0].beforeID, afterID: 99)] + Array(matches.dropFirst())] {
        value.wakeRoleMatches = proof
        #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    }
    value.wakeRoleMatches = matches
    value.afterIDs = [8, value.beforeIDs[0], 7, value.beforeIDs[2]]
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.afterIDs = value.beforeIDs
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.wakePolicy = .original
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40WakeAlertFallbackMirrorRequiresCorrectLabel() throws {
    var value = t40WakeAlertFallbackValue()
    let policies: [RecoveryWakePolicy?] = [nil, .original, .allToB, .splitAlerts]
    for policy in policies {
        value.wakePolicy = policy
        #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    }
    value.wakePolicy = .alertFallback
    value.defaultsBeforeSleep = .init(microphone: .pairB, playback: .pairB, alerts: .pairB)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.defaultsBeforeSleep = .init(microphone: .pairB, playback: .pairB, alerts: .pairA)
    value.defaultsAfterWake = .init(microphone: .pairA, playback: .pairB, alerts: .builtIn)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40WakeAlertFallbackMirrorPendingAndLegacy() throws {
    var value = t40WakeAlertFallbackValue()
    value.finding = .unavailable
    value.second = nil
    value.verifiedReady = false
    value.afterIDs = []
    value.afterIdle = nil
    value.returnSeconds = nil
    value.wakePolicy = nil
    try RecoveryEvidence.validate(value)
    value.wakeRoleMatches = []
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    let legacy = physicalRestored(.sleepWake)
    let data = try JSONEncoder().encode(legacy)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["wakeRoleMatches"] == nil)
    try RecoveryEvidence.validate(JSONDecoder().decode(RecoveryMeasurement.self, from: data))
}
