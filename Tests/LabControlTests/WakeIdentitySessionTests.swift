import Foundation
import Testing

@testable import LabControl

@Test func t40WakeAlertFallbackIdentitySessionsPreserveRolesAndProof() throws {
    for selectedB in [false, true] {
        for ids: [UInt32] in [[10, 11, 12, 13], [20, 21, 22, 23], [20, 10, 22, 12], [11, 10, 13, 12]] {
            let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
            fixture.selectedB = selectedB
            fixture.wakeIDs = ids
            let result = try fixture.run()
            let selected: RecoveryDefaultRole = selectedB ? .pairB : .pairA
            let opposite: RecoveryDefaultRole = selectedB ? .pairA : .pairB
            #expect(result.finding == .restored && result.verifiedReady && result.wakePolicy == .alertFallback)
            #expect(result.defaultsBeforeSleep == .init(microphone: selected, playback: selected, alerts: opposite))
            #expect(result.defaultsAfterWake == .init(microphone: selected, playback: selected, alerts: .builtIn))
            #expect(result.beforeIDs == [10, 11, 12, 13] && result.afterIDs == ids)
            let matches = zip(result.beforeIDs, ids).map { RecoveryRoleMatch(beforeID: $0.0, afterID: $0.1) }
            #expect(result.wakeRoleMatches == (ids == [10, 11, 12, 13] || ids == [20, 21, 22, 23]
                                              ? nil : matches))
            #expect(fixture.returnStages == ["missing", "partial", "full"])
            #expect(fixture.base.launchedIDs == [result.beforeIDs, ids])
            #expect(fixture.base.startStopCounts == [[2, 2, 2, 2], [2, 2, 2, 2]])
            #expect(result.first?.localStopSucceeded == true && result.second?.localStopSucceeded == true)
            #expect(!fixture.startsWithLiveOwner && fixture.base.references.allSatisfy { $0.value == nil })
            #expect(fixture.base.voiceAttachments == 0 && fixture.base.audibleSamples == 0)
            #expect(fixture.events.contains("recoveryDefaults:acceptedAlertFallback"))
            try t40WakeAlertFallbackValidateDecoded(result)
        }
    }
}

private func t40WakeAlertFallbackValidateDecoded(_ result: RecoveryMeasurement) throws {
    let encoded = try JSONEncoder().encode(result)
    var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    object["synthetic"] = false
    for key in ["first", "second"] {
        var preflight = try #require(object[key] as? [String: Any])
        preflight["synthetic"] = false
        object[key] = preflight
    }
    if var preflight = object["beforeBRestart"] as? [String: Any] {
        preflight["synthetic"] = false
        object["beforeBRestart"] = preflight
    }
    let data = try JSONSerialization.data(withJSONObject: object)
    let decoded = try JSONDecoder().decode(RecoveryMeasurement.self, from: data)
    #expect(decoded.wakeRoleMatches == result.wakeRoleMatches)
    try RecoveryEvidence.validate(decoded)
}

@Test func t40WakeAlertFallbackIdentityRejectsDriftAndCleanup() throws {
    for fault in 0..<4 {
        let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
        fixture.selectedB = true
        fixture.wakeIDs = [20, 10, 22, 12]
        if fault == 0 { fixture.driftAfterReady = true }
        if fault == 1 { fixture.injectCleanupViolation = true }
        if fault == 2 { fixture.base.approveSecond = false }
        if fault == 3 { fixture.driftAtRestart = true; fixture.restartB = true }
        let result = try fixture.run()
        #expect(result.finding != .restored)
        #expect(fixture.events.contains("recoveryDefaults:acceptedAlertFallback"))
        if fault == 1 { #expect(fixture.cleanupViolationObserved) }
        if fault == 2 { #expect(result.finding == .recheckDeclined && !result.verifiedReady) }
        if fault == 3 { #expect(!fixture.events.contains("recoveryRestartB:reopening")) }
        #expect(fixture.base.references.allSatisfy { $0.value == nil })
        #expect(fixture.base.voiceAttachments == 0 && fixture.base.audibleSamples == 0)
    }
}

@Test func t40WakeAlertFallbackIdentityRestartAndCancellation() throws {
    for cancel in [false, true] {
        let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
        fixture.selectedB = true
        fixture.wakeIDs = [20, 10, 22, 12]
        fixture.restartB = true
        fixture.cancelAtAcceptance = cancel
        if cancel {
            #expect(throws: (any Error).self) { try fixture.run() }
            #expect(fixture.base.generations == 1)
        } else {
            let result = try fixture.run()
            #expect(result.finding == .restored && fixture.base.generations == 3)
            #expect(fixture.events.contains("recoveryRestartB:verified"))
            #expect(result.second?.localStopSucceeded == true)
            #expect(result.wakeRoleMatches == zip(result.beforeIDs, result.afterIDs).map {
                RecoveryRoleMatch(beforeID: $0.0, afterID: $0.1)
            })
            try t40WakeAlertFallbackValidateDecoded(result)
        }
        #expect(!fixture.startsWithLiveOwner && fixture.base.references.allSatisfy { $0.value == nil })
        #expect(fixture.base.voiceAttachments == 0 && fixture.base.audibleSamples == 0)
    }
}
