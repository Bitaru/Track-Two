import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func t40WakeAlertFallbackSessionRunsRealMutedVerification() throws {
    for sameIDs in [false, true] {
        let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
        fixture.base.sameIDs = sameIDs
        let result = try fixture.run()
        #expect(result.finding == .restored && result.armed && result.willSleep && result.didWake)
        #expect(result.verifiedReady && result.wakePolicy == .alertFallback)
        #expect(result.defaultsBeforeSleep == .init(microphone: .pairA, playback: .pairA, alerts: .pairB))
        #expect(result.defaultsAfterWake == .init(microphone: .pairA, playback: .pairA, alerts: .builtIn))
        #expect(fixture.returnStages == ["missing", "partial", "full"])
        #expect(fixture.base.launchedIDs == [result.beforeIDs, result.afterIDs])
        #expect((result.beforeIDs == result.afterIDs) == sameIDs)
        #expect(fixture.base.startStopCounts == [[2, 2, 2, 2], [2, 2, 2, 2]])
        #expect(result.first?.localStopSucceeded == true && result.second?.localStopSucceeded == true)
        #expect(!fixture.startsWithLiveOwner && fixture.base.references.allSatisfy { $0.value == nil })
        #expect(fixture.base.voiceAttachments == 0 && fixture.base.audibleSamples == 0)
        let accepted = try #require(fixture.events.firstIndex(of: "recoveryDefaults:acceptedAlertFallback"))
        let ready = try #require(fixture.events.firstIndex(of: "recoveryStage:verificationReady"))
        #expect(accepted < ready && fixture.base.rechecked)
        #expect(!fixture.events.contains("recoveryDefaults:acceptedSplitAlerts"))
        #expect(!fixture.events.contains("recoveryDefaults:acceptedAtoB"))
        #expect(!fixture.events.contains("recoveryDefaults:accepted"))
        #expect(!fixture.events.contains { $0.contains("original-built-in") })
    }
}

@Test func t40WakeAlertFallbackSessionRequiresFreshApproval() throws {
    let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
    fixture.base.approveSecond = false
    let result = try fixture.run()
    #expect(result.finding == .recheckDeclined && !result.verifiedReady)
    #expect(result.wakePolicy == .alertFallback && fixture.base.generations == 1)
    #expect(fixture.base.references.allSatisfy { $0.value == nil })
}

@Test func t40WakeAlertFallbackSessionAdmitsOnlySanitizedEvent() {
    var state = VoiceRunState()
    let detail = "acceptedAlertFallback"
    #expect(state.admitRecoveryEvent(name: "recoveryDefaults", detail: detail) == detail)
    #expect(VoiceRunState.sanitizedRecoveryEvent(
        name: "recoveryDefaults", detail: "acceptedAlertFallback uid=original-built-in") == nil)
    #expect(!state.recoveryDetail("Stopped.").contains("original-built-in"))
}

@Test func t40WakeAlertFallbackSessionRestartPinsIdentity() throws {
    for drift in [false, true] {
        let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
        fixture.restartB = true
        fixture.driftAtRestart = drift
        let result = try fixture.run()
        #expect(fixture.events.contains("recoveryRestartB:rechecking"))
        if drift {
            #expect(result.finding != .restored && fixture.base.generations == 2)
            #expect(!fixture.events.contains("recoveryRestartB:reopening"))
        } else {
            #expect(result.finding == .restored && fixture.base.generations == 3, "Events: \(fixture.events)")
            #expect(fixture.events.contains("recoveryRestartB:verified"), "Events: \(fixture.events)")
            #expect(fixture.base.startStopCounts.count == 3 && !fixture.startsWithLiveOwner)
            let final = try #require(result.second, "Events: \(fixture.events)")
            #expect(final.issue == nil && final.recovered && final.localStopSucceeded == true,
                    "Events: \(fixture.events)")
            #expect(final.starts.map(\.destinationA) == [false, true], "Events: \(fixture.events)")
            let stages = try #require(final.inputStages, "Events: \(fixture.events)")
            #expect(stages.count == 3 && stages.allSatisfy { $0.bNonzeroSamples > 0 && $0.bFrames > 0 },
                    "Events: \(fixture.events)")
        }
        #expect(fixture.base.references.allSatisfy { $0.value == nil })
        #expect(fixture.base.voiceAttachments == 0 && fixture.base.audibleSamples == 0)
    }
}

@Test func t40WakeAlertFallbackSessionRejectsPostReadyIdentityDrift() throws {
    let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
    fixture.driftAfterReady = true
    let result = try fixture.run()
    #expect(result.finding != .restored && result.verifiedReady)
    #expect(result.wakePolicy == .alertFallback && fixture.base.generations == 1)
    #expect(fixture.base.references.allSatisfy { $0.value == nil })
}

@Test func t40WakeAlertFallbackSessionRejectsFalseStabilityAcrossGaps() throws {
    let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
    fixture.gapOnReturn = true
    let result = try fixture.run()
    #expect(result.finding == .unavailable && !result.verifiedReady)
    #expect(fixture.base.generations == 1)
    #expect(!fixture.events.contains("recoveryDefaults:acceptedAlertFallback"))
    #expect(fixture.base.references.allSatisfy { $0.value == nil })
}

@Test func t40WakeAlertFallbackSessionDeadlineRunsFromSleep() throws {
    let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
    fixture.base.fault = "lateWakeNoReturn"
    fixture.gapOnReturn = true
    let result = try fixture.run()
    let sleep = try #require(fixture.base.witnessedSleepAt)
    let wake = try #require(fixture.base.witnessedWakeAt)
    #expect(wake - sleep >= 44)
    #expect(fixture.base.clock - sleep >= 45)
    #expect(result.finding == .unavailable && !result.verifiedReady)
    #expect(fixture.base.generations == 1)
}

@Test func t40WakeAlertFallbackSessionCancellationStopsBeforeFreshTransport() throws {
    let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
    fixture.cancelAtAcceptance = true
    #expect(throws: (any Error).self) { try fixture.run() }
    #expect(fixture.base.generations == 1)
    #expect(fixture.base.references.allSatisfy { $0.value == nil })
}

@Test func t40WakeAlertFallbackSessionRejectsCleanupDrift() throws {
    let fixture = StartupAlertFallbackSessionFixture(wakeOnly: true)
    fixture.injectCleanupViolation = true
    let result = try fixture.run()
    #expect(fixture.cleanupViolationObserved)
    #expect(result.finding != .restored)
    #expect(fixture.base.references.allSatisfy { $0.value == nil })
    #expect(fixture.base.voiceAttachments == 0 && fixture.base.audibleSamples == 0)
}

@Test func t40WakeAlertFallbackSessionRejectsChangingIdentity() throws {
    let fixture = StartupAlertFallbackSessionFixture(identityChanges: true, wakeOnly: true)
    let result = try fixture.run()
    #expect(result.finding != .restored)
    #expect(fixture.base.generations == 1)
    #expect(fixture.base.references.allSatisfy { $0.value == nil })
}

@Test func t40StartupAlertFallbackSessionCommitsAndSurvivesWake() throws {
    let fixture = StartupAlertFallbackSessionFixture()
    let result = try fixture.run()
    #expect(result.finding == .restored && result.armed && result.willSleep && result.didWake && result.verifiedReady)
    #expect(result.wakePolicy == .original)
    let roles = RecoveryDefaultRoles(microphone: .pairA, playback: .pairA, alerts: .builtIn)
    #expect(result.defaultsBeforeSleep == roles && result.defaultsAfterWake == roles)
    #expect(result.first?.issue == nil && result.second?.issue == nil)
    #expect(result.first?.localStopSucceeded == true && result.second?.localStopSucceeded == true)
    #expect(result.beforeIDs == [10, 11, 12, 13] && result.afterIDs == [20, 21, 22, 23])
    #expect(fixture.base.launchedIDs == [result.beforeIDs, result.afterIDs])
    #expect(fixture.base.startStopCounts == [[2, 2, 2, 2], [2, 2, 2, 2]])
    #expect(!fixture.startsWithLiveOwner && fixture.base.references.allSatisfy { $0.value == nil })
    #expect(fixture.base.voiceAttachments == 0 && fixture.base.audibleSamples == 0)
    let start = try #require(fixture.bStartedAt)
    let moved = try #require(fixture.movedAt)
    let committed = try #require(fixture.committedAt)
    #expect((0.455...0.56).contains(moved - start) && fixture.bAloneAtMove)
    #expect(committed - moved >= 0.5 && committed - start <= 3)
    let commit = try #require(fixture.events.firstIndex(of: "startupDefaults:builtInFallback"))
    let output = try #require(fixture.events.firstIndex(of: "voiceStage:outputB"))
    let armed = try #require(fixture.events.firstIndex(of: "recoveryStage:armed"))
    #expect(commit < output && output < armed)
    #expect(!fixture.events.contains("recoveryDefaults:acceptedAtoB"))
    #expect(!fixture.events.contains("recoveryDefaults:acceptedSplitAlerts"))
    #expect(fixture.fallbackReads > 0)
    // Evidence accepts physical measurements only; preserve the rehearsal's observed fields.
    let encoded = try JSONEncoder().encode(result)
    var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    object["synthetic"] = false
    for key in ["first", "second"] {
        var preflight = try #require(object[key] as? [String: Any])
        preflight["synthetic"] = false
        object[key] = preflight
    }
    let data = try JSONSerialization.data(withJSONObject: object)
    let physical = try JSONDecoder().decode(RecoveryMeasurement.self, from: data)
    try RecoveryEvidence.validate(physical)
}

@Test func t40StartupAlertFallbackSessionRejectsRestoredCleanupViolation() throws {
    let fixture = StartupAlertFallbackSessionFixture()
    fixture.injectCleanupViolation = true
    let result = try fixture.run()
    #expect(fixture.committedAt != nil && fixture.cleanupViolationObserved)
    #expect(result.finding != .restored && !result.verifiedReady)
    #expect(fixture.base.generations == 1)
}

@Test func t40StartupAlertFallbackSessionRejectsCandidateIdentityChange() throws {
    let fixture = StartupAlertFallbackSessionFixture(identityChanges: true)
    let result = try fixture.run()
    #expect(result.finding != .restored && !result.armed)
    #expect(fixture.movedAt != nil && fixture.fallbackReads > 1 && fixture.committedAt == nil)
    #expect(!fixture.events.contains("voiceStage:outputB"))
    #expect(!fixture.events.contains("recoveryStage:armed"))
    #expect(fixture.base.generations == 1 && fixture.base.startStopCounts.first?[2] == 0)
    #expect(fixture.base.references.allSatisfy { $0.value == nil })
    #expect(fixture.base.voiceAttachments == 0 && fixture.base.audibleSamples == 0)
}
