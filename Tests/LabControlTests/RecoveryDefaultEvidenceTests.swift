import Foundation
import Testing

@testable import LabControl

private func t40SplitRoles(
    _ microphone: RecoveryDefaultRole, _ playback: RecoveryDefaultRole, _ alerts: RecoveryDefaultRole
) -> RecoveryDefaultRoles {
    .init(microphone: microphone, playback: playback, alerts: alerts)
}

private func t40SplitMeasurement(fromA: Bool = true) -> RecoveryMeasurement {
    var value = physicalRestored(.sleepWake)
    value.defaultsBeforeSleep = fromA
        ? t40SplitRoles(.pairA, .pairA, .pairB) : t40SplitRoles(.pairB, .pairB, .pairA)
    value.defaultsAfterWake = fromA
        ? t40SplitRoles(.pairB, .pairB, .builtIn) : t40SplitRoles(.pairA, .pairA, .builtIn)
    value.wakePolicy = .splitAlerts
    return value
}

@Test func t40SplitLegacyRoundTripOmitsDiagnostics() throws {
    let original = physicalRestored(.sleepWake)
    let data = try JSONEncoder().encode(original)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["defaultsBeforeSleep"] == nil)
    #expect(object["defaultsAfterWake"] == nil)
    #expect(object["wakePolicy"] == nil)
    let decoded = try JSONDecoder().decode(RecoveryMeasurement.self, from: data)
    #expect(decoded.defaultsBeforeSleep == nil)
    #expect(decoded.defaultsAfterWake == nil)
    #expect(decoded.wakePolicy == nil)
    try RecoveryEvidence.validate(decoded)
    let replay = try JSONEncoder().encode(decoded)
    let replayObject = try #require(JSONSerialization.jsonObject(with: replay) as? [String: Any])
    #expect(replayObject["defaultsBeforeSleep"] == nil)
    #expect(replayObject["defaultsAfterWake"] == nil)
    #expect(replayObject["wakePolicy"] == nil)
}

@Test func t40SplitAcceptsBothDirectionsAndRoundTrips() throws {
    for fromA in [true, false] {
        let value = t40SplitMeasurement(fromA: fromA)
        try RecoveryEvidence.validate(value)
        let decoded = try JSONDecoder().decode(RecoveryMeasurement.self, from: JSONEncoder().encode(value))
        #expect(decoded.defaultsBeforeSleep == value.defaultsBeforeSleep)
        #expect(decoded.defaultsAfterWake == value.defaultsAfterWake)
        #expect(decoded.wakePolicy == .splitAlerts)
        try RecoveryEvidence.validate(decoded)
    }
}

@Test func t40SplitRejectsForgedRolesAndNoNumericSwitch() throws {
    var value = t40SplitMeasurement()
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairB, .pairA)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .other)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairA)
    value.defaultsAfterWake = t40SplitRoles(.pairB, .pairB, .other)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.defaultsAfterWake = t40SplitRoles(.pairB, .pairB, .builtIn)
    value.afterIDs = [3, 2, 4, 5]
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.afterIDs = [2, 3, 5, 4]
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = t40SplitMeasurement(fromA: false)
    value.afterIDs = [3, 2, 4, 5]
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40SplitPoliciesRequireMatchingEvidence() throws {
    var value = t40SplitMeasurement()
    value.wakePolicy = .allToB
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairA)
    value.defaultsAfterWake = t40SplitRoles(.pairB, .pairB, .pairB)
    try RecoveryEvidence.validate(value)
    value.defaultsBeforeSleep = t40SplitRoles(.pairB, .pairB, .pairB)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.wakePolicy = .original
    value.defaultsBeforeSleep = t40SplitRoles(.other, .pairB, .builtIn)
    value.defaultsAfterWake = t40SplitRoles(.other, .pairB, .builtIn)
    try RecoveryEvidence.validate(value)
    value.defaultsAfterWake = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40SplitDiagnosticsRequireOrderedWitnesses() throws {
    var value = physicalRestored(.reconnect)
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairA)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = RecoveryMeasurement(scenario: .sleepWake, synthetic: false)
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairA)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = t40SplitMeasurement()
    value.returnSeconds = 46
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = t40SplitMeasurement()
    value.defaultsBeforeSleep = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = t40SplitMeasurement()
    value.wakePolicy = nil
    value.defaultsAfterWake = t40SplitRoles(.unavailable, .other, .builtIn)
    try RecoveryEvidence.validate(value)
}

@Test func t40SplitPendingWakeRetainsOnlyAvailableDiagnostics() throws {
    var value = physicalRestored(.sleepWake)
    value.finding = .noWake
    value.didWake = false
    value.verifiedReady = false
    value.second = nil
    value.afterIDs = []
    value.afterIdle = nil
    value.returnSeconds = nil
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairB)
    try RecoveryEvidence.validate(value)
    value.defaultsAfterWake = t40SplitRoles(.pairB, .pairB, .builtIn)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.defaultsAfterWake = nil
    value.finding = .lateWake
    value.wakeSeconds = 46
    try RecoveryEvidence.validate(value)
    value.wakePolicy = .splitAlerts
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40WakeAlertFallbackRoundTripAndMarkdown() throws {
    var value = physicalRestored(.sleepWake)
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairB)
    value.defaultsAfterWake = t40SplitRoles(.pairA, .pairA, .builtIn)
    value.wakePolicy = .alertFallback
    try RecoveryEvidence.validate(value)
    let data = try JSONEncoder().encode(value)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["wakePolicy"] as? String == "alertFallback")
    let decoded = try JSONDecoder().decode(RecoveryMeasurement.self, from: data)
    #expect(decoded.wakePolicy == .alertFallback)
    #expect(decoded.defaultsBeforeSleep == value.defaultsBeforeSleep)
    #expect(decoded.defaultsAfterWake == value.defaultsAfterWake)
    try RecoveryEvidence.validate(decoded)
    let markdown = ReportRenderer.recoveryDefaultsMarkdown(decoded).joined(separator: "\n")
    #expect(markdown.contains("microphone and playback remained on A; alerts moved from B to built-in output"))
}

@Test func t40WakeAlertFallbackRejectsIncorrectEvidence() throws {
    var value = physicalRestored(.sleepWake)
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairB)
    value.defaultsAfterWake = t40SplitRoles(.pairA, .pairA, .builtIn)
    value.wakePolicy = .alertFallback
    for before in [
        t40SplitRoles(.pairB, .pairA, .pairB), t40SplitRoles(.pairA, .pairB, .pairB),
        t40SplitRoles(.pairA, .pairA, .pairA), t40SplitRoles(.pairA, .pairA, .builtIn)
    ] {
        value.defaultsBeforeSleep = before
        #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    }
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairB)
    for after in [
        t40SplitRoles(.pairB, .pairA, .builtIn), t40SplitRoles(.pairA, .pairB, .builtIn),
        t40SplitRoles(.pairA, .pairA, .pairB), t40SplitRoles(.pairA, .pairA, .other)
    ] {
        value.defaultsAfterWake = after
        #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    }
    value.defaultsAfterWake = t40SplitRoles(.pairA, .pairA, .builtIn)
    value.returnSeconds = 2.99
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.returnSeconds = 46
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.returnSeconds = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40WakeAlertFallbackRejectsCrossRoleIDReuse() throws {
    var value = physicalRestored(.sleepWake)
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairB)
    value.defaultsAfterWake = t40SplitRoles(.pairA, .pairA, .builtIn)
    value.wakePolicy = .alertFallback
    for returnedRole in value.beforeIDs.indices {
        for oldRole in value.beforeIDs.indices where oldRole != returnedRole {
            value.afterIDs = [6, 7, 8, 9]
            value.afterIDs[returnedRole] = value.beforeIDs[oldRole]
            #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
        }
    }
}

@Test func t40WakeAlertFallbackAcceptsSameAndNewRoleIDs() throws {
    var value = physicalRestored(.sleepWake)
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairB)
    value.defaultsAfterWake = t40SplitRoles(.pairA, .pairA, .builtIn)
    value.wakePolicy = .alertFallback
    for ids in [value.beforeIDs, [6, 7, 8, 9], [2, 7, 4, 9]] {
        value.afterIDs = ids
        try RecoveryEvidence.validate(value)
    }
}

@Test func t40WakeAlertFallbackRequiresPolicyForSettledTransition() throws {
    var value = physicalRestored(.sleepWake)
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairB)
    value.defaultsAfterWake = t40SplitRoles(.pairA, .pairA, .builtIn)
    value.wakePolicy = .original
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value.wakePolicy = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40WakeAlertFallbackPendingTransitionNeedsNoPolicy() throws {
    var value = physicalRestored(.sleepWake)
    value.finding = .unavailable
    value.second = nil
    value.verifiedReady = false
    value.afterIDs = []
    value.afterIdle = nil
    value.returnSeconds = nil
    value.defaultsBeforeSleep = t40SplitRoles(.pairA, .pairA, .pairB)
    value.defaultsAfterWake = t40SplitRoles(.pairA, .pairA, .builtIn)
    value.wakePolicy = nil
    try RecoveryEvidence.validate(value)
}

@Test func t40SplitUnknownRoleAndPolicyCannotDecode() throws {
    let data = try JSONEncoder().encode(t40SplitMeasurement())
    var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    object["wakePolicy"] = "acceptedSplitAlerts"
    let badPolicy = try JSONSerialization.data(withJSONObject: object)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(RecoveryMeasurement.self, from: badPolicy) }
    object["wakePolicy"] = "splitAlerts"
    object["defaultsAfterWake"] = ["microphone": "device name", "playback": "b", "alerts": "builtIn"]
    let badRole = try JSONSerialization.data(withJSONObject: object)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(RecoveryMeasurement.self, from: badRole) }
}
