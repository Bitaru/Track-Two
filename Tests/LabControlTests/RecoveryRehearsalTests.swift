import ConversationCore
import CoreAudio
import Testing

@testable import LabControl

@Test func stagedRecoveryRehearsalReportsWitnessAndMutedGenerations() throws {
    let rehearsal = try RecoveryRehearsal.run(scenario: .reconnect)
    #expect(rehearsal.matchedExpectation)
    #expect(rehearsal.measurement.finding == .restored)
    #expect(rehearsal.measurement.lostA && rehearsal.measurement.verifiedReady)
    #expect(rehearsal.measurement.beforeIDs == [10, 11, 12, 13])
    #expect(rehearsal.measurement.afterIDs == [23, 22, 21, 20])
    #expect(rehearsal.voiceAttachments == 0 && rehearsal.audibleSamples == 0)
    let reads = rehearsal.events.filter { $0.hasPrefix("recoveryRead:phase=loss role=aInput ") }
    #expect(reads.count == 7)
    #expect(
        reads.allSatisfy {
            $0.contains("selector=\(kAudioDevicePropertyTransportType)")
                && $0.contains("status=\(kAudioHardwareBadObjectError)")
        })
    let presence = rehearsal.events.filter { $0.hasPrefix("recoveryPresence:") }
    let defaults = rehearsal.events.filter { $0.hasPrefix("recoveryDefaults:") }
    #expect(defaults.contains("recoveryDefaults:changed"))
    #expect(defaults.filter { $0 == "recoveryDefaults:accepted" }.count >= 2)
    #expect(
        defaults.allSatisfy {
            ["recoveryDefaults:changed", "recoveryDefaults:unavailable", "recoveryDefaults:accepted"].contains($0)
        })
    #expect(
        presence.allSatisfy {
            [
                "recoveryPresence:idle", "recoveryPresence:unreadable", "recoveryPresence:partial",
                "recoveryPresence:missingA", "recoveryPresence:missingOther", "recoveryPresence:busy"
            ].contains($0)
        })
    #expect(rehearsal.events.contains { $0.hasPrefix("recoveryRead:phase=monitor role=aInput ") })
    #expect(rehearsal.events.contains { $0.hasPrefix("recoveryRead:phase=loss role=aInput ") })
    #expect(rehearsal.events.contains { $0.hasPrefix("recoveryRead:phase=return role=aOutput ") })
    #expect(rehearsal.events.contains("recoveryIdle:unavailable"))
    #expect(rehearsal.events.contains("recoveryIdle:confirmed"))
}

@Test func t40PhysicalStagedDefaultTransitionsRespectProofAndBounds() throws {
    for fault in ["lossUnknown", "lossChanged", "returnUnknown", "returnChanged"] {
        let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
        fixture.stagedReconnect = true
        fixture.stagedFailure = fault
        let result = try fixture.run()
        let interruption = try #require(fixture.interruptionAt)
        let elapsed = fixture.clock - interruption
        let reason = fault.hasSuffix("Unknown") ? "unavailable" : "changed"
        #expect(result.finding == .unavailable)
        #expect(fixture.generations == 1 && result.second == nil && !result.verifiedReady)
        #expect(result.lostA && fixture.waiting)
        #expect(fixture.lossDefaultReads == 0)
        #expect(fixture.verificationAt == nil)
        #expect(!fixture.events.contains("recoveryIdle:confirmed"))
        #expect(abs(elapsed - 45) < 0.0001)
        #expect(fixture.events.last { $0.hasPrefix("recoveryDefaults:") } == "recoveryDefaults:\(reason)")
        #expect(fixture.events.contains("recoveryPresence:idle"))
        #expect(fixture.voiceAttachments == 0 && fixture.audibleSamples == 0)
        #expect(!fixture.matched)
    }
}

@Test func t40PhysicalStagedLateDefaultGapResetsIdleAndApprovalRechecks() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.stagedReconnect = true
    let result = try fixture.run()
    #expect(result.finding == .restored && fixture.matched)
    #expect(fixture.busyBRoles == ["bInput", "bOutput"])
    #expect(fixture.busyBAbsentRoles == ["bInput", "bOutput"])
    #expect(fixture.lossReadTimes.count == 7)
    #expect(fixture.lossDefaultReads == 0)
    for (first, second) in zip(fixture.lossReadTimes, fixture.lossReadTimes.dropFirst()) {
        #expect(abs(second - first - 0.05) < 0.0001)
    }
    let rejected = try #require(fixture.lastRejectedReturn)
    let approved = try #require(fixture.verificationAt)
    #expect(approved - rejected >= 0.5)

    let changed = RecoveryRehearsalFixture(scenario: .reconnect)
    changed.stagedReconnect = true
    changed.stagedFailure = "afterApproval"
    let rejectedResult = try changed.run()
    #expect(rejectedResult.finding == .unexpectedChange)
    #expect(rejectedResult.lostA && rejectedResult.verifiedReady)
    #expect(changed.generations == 1 && rejectedResult.second == nil)
    #expect(!changed.matched)
}

@Test func t40PhysicalStagedStaleAndCrossedDefaultsBlockReturn() throws {
    for fault in ["staleDefaults", "crossedDefaults"] {
        let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
        fixture.stagedReconnect = true
        fixture.stagedFailure = fault
        let result = try fixture.run()
        #expect(result.finding == .unavailable && result.lostA && !result.verifiedReady)
        #expect(fixture.lossDefaultReads == 0 && fixture.generations == 1 && result.second == nil)
        #expect(fixture.events.last { $0.hasPrefix("recoveryDefaults:") } == "recoveryDefaults:changed")
        #expect(fixture.events.contains("recoveryPresence:idle"))
        #expect(fixture.voiceAttachments == 0 && fixture.audibleSamples == 0)
    }
}

@Test func t40PhysicalSelectedDefaultStabilityAndApproval() throws {
    let wobble = RecoveryRehearsalFixture(scenario: .reconnect)
    wobble.stagedReconnect = true
    wobble.stagedFailure = "shortWobble"
    let restored = try wobble.run()
    let lastSwitch = try #require(wobble.lastRejectedReturn)
    let approved = try #require(wobble.verificationAt)
    #expect(restored.finding == .restored && restored.verifiedReady)
    #expect(approved - lastSwitch >= 0.5)
    #expect(wobble.generations == 2 && restored.second != nil)
    #expect(wobble.voiceAttachments == 0 && wobble.audibleSamples == 0)

    let unstable = RecoveryRehearsalFixture(scenario: .reconnect)
    unstable.stagedReconnect = true
    unstable.stagedFailure = "alternatingDefaults"
    let timedOut = try unstable.run()
    let interruption = try #require(unstable.interruptionAt)
    #expect(timedOut.finding == .unavailable && timedOut.lostA && !timedOut.verifiedReady)
    #expect(abs(unstable.clock - interruption - 45) < 0.0001)
    #expect(unstable.generations == 1 && timedOut.second == nil)
    #expect(unstable.events.contains("recoveryPresence:idle"))
    #expect(unstable.events.contains("recoveryDefaults:accepted"))
    #expect(unstable.voiceAttachments == 0 && unstable.audibleSamples == 0)

    let switched = RecoveryRehearsalFixture(scenario: .reconnect)
    switched.stagedReconnect = true
    switched.stagedFailure = "selectedAfterApproval"
    let rejected = try switched.run()
    #expect(rejected.finding == .unexpectedChange && rejected.lostA && rejected.verifiedReady)
    #expect(switched.generations == 1 && rejected.second == nil)
    #expect(switched.launchedIDs == [switched.binding.deviceIDs])
    #expect(switched.voiceAttachments == 0 && switched.audibleSamples == 0)
}

@Test func t40PhysicalStagedSixStaleReadsStillProveLoss() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.stagedReconnect = true
    fixture.staleLossReadCount = 6
    let result = try fixture.run()
    #expect(result.finding == .restored && result.lostA && result.verifiedReady)
    #expect(fixture.lossReadTimes.count == 6 && fixture.lossDefaultReads == 0)
    #expect(fixture.launchedIDs == [fixture.binding.deviceIDs, fixture.freshBinding.deviceIDs])
}

@Test func t40PhysicalStagedPartialOrNoLossTimesOut() throws {
    for fault in ["partialLoss", "noLoss"] {
        let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
        fixture.stagedReconnect = true
        fixture.stagedFailure = fault
        let result = try fixture.run()
        let interruption = try #require(fixture.interruptionAt)
        #expect(!result.lostA && !result.verifiedReady && !fixture.waiting)
        #expect(fixture.generations == 1 && result.second == nil)
        #expect(fixture.lossDefaultReads == 0)
        #expect(abs(fixture.clock - interruption - 2) < 0.0001)
    }
}

@Test func stagedRecoveryRejectsMissingBAndNontransientReads() throws {
    for fault in ["lossB", "returnB", "lossError", "returnError"] {
        let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
        fixture.stagedReconnect = true
        fixture.stagedFailure = fault
        let result = try fixture.run()
        #expect(result.finding == .unexpectedChange)
        #expect(fixture.generations == 1)
        #expect(result.second == nil && !result.verifiedReady)
        #expect(!fixture.matched)
        #expect(fixture.clock < 40)
        #expect(fixture.voiceAttachments == 0 && fixture.audibleSamples == 0)
    }
}

@Test func stagedRecoveryAcceptsReusedIDsAndPreservesSimpleFixtures() throws {
    let staged = RecoveryRehearsalFixture(scenario: .reconnect)
    staged.stagedReconnect = true
    staged.sameIDs = true
    let stagedResult = try staged.run()
    #expect(stagedResult.finding == .restored && staged.matched)
    #expect(stagedResult.beforeIDs == stagedResult.afterIDs)
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        let fixture = RecoveryRehearsalFixture(scenario: scenario)
        fixture.sameIDs = true
        let result = try fixture.run()
        #expect(result.finding == .restored && fixture.matched)
        #expect(fixture.clock < 90)
    }
}
