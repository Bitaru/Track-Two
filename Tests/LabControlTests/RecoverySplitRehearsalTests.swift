import Testing

@testable import LabControl

private func t40SplitFixture(_ fault: String = "") -> RecoveryRehearsalFixture {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.stagedWake = true
    fixture.splitWake = true
    fixture.fault = fault
    return fixture
}

private func t40SplitReleased(
    _ fixture: RecoveryRehearsalFixture, counts: [[Int]], references: Int
) {
    #expect(fixture.voiceAttachments == 0 && fixture.audibleSamples == 0)
    #expect(fixture.references.count == references)
    #expect(fixture.references.allSatisfy { $0.value == nil })
    #expect(fixture.startStopCounts == counts)
}

@Test func t40SplitRehearsalUsesRealReturningRoutes() throws {
    let report = try RecoveryRehearsal.runSleepWakeSplitAlerts()
    #expect(report.matchedExpectation)
    #expect(report.scenario == "recovery-sleep-wake-split-alerts")
    #expect(report.measurement.wakePolicy == .splitAlerts)
    for sameIDs in [false, true] {
        let fixture = t40SplitFixture()
        fixture.sameIDs = sameIDs
        let result = try fixture.run()
        #expect(fixture.splitMatched(result))
        #expect((result.beforeIDs == result.afterIDs) == sameIDs)
        #expect(fixture.wakeStages == ["missing", "partial", "full"])
        t40SplitReleased(fixture, counts: [[2, 2, 2, 2], [2, 2, 2, 2]], references: 10)
    }
}

@Test func t40SplitRehearsalRejectsUnstableAndInvalidReturns() throws {
    for fault in ["noReturn", "partialReturn", "substitution", "partialMicrophone", "partialPlayback",
                  "unrelatedAlerts", "unknownAlerts", "selectedAlerts", "churning", "inconsistent",
                  "inconsistentUID", "lateWakeNoReturn"] {
        let fixture = t40SplitFixture(fault)
        let result = try fixture.run()
        #expect(result.finding == .unavailable)
        #expect(!result.verifiedReady && fixture.generations == 1)
        #expect(!fixture.events.contains("recoveryDefaults:acceptedSplitAlerts"))
        #expect(!fixture.events.contains("recoveryDefaults:acceptedAtoB"))
        #expect(!fixture.events.contains("recoveryStage:restored"))
        let sleep = try #require(fixture.witnessedSleepAt)
        #expect(fixture.clock - sleep >= 45 && fixture.clock - sleep < 45.1)
        t40SplitReleased(fixture, counts: [[2, 2, 2, 2]], references: 5)
    }
}

@Test func t40SplitRehearsalDeclinedOrDriftingReadyNeverRestarts() throws {
    let declined = t40SplitFixture()
    declined.approveSecond = false
    let declineResult = try declined.run()
    #expect(declineResult.finding == .recheckDeclined && declined.generations == 1)
    #expect(!declineResult.verifiedReady && declineResult.second == nil)
    t40SplitReleased(declined, counts: [[2, 2, 2, 2]], references: 5)
    for fault in ["postReadyDrift", "restartSwap"] {
        let fixture = t40SplitFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored && result.verifiedReady)
        #expect(fixture.generations == 1 && result.second == nil)
        #expect(!fixture.events.contains("recoveryStage:restored"))
        #expect(fixture.events.filter { $0 == "recoveryDefaults:acceptedSplitAlerts" }.count == 1)
        t40SplitReleased(fixture, counts: [[2, 2, 2, 2]], references: 5)
    }
}

@Test func t40SplitRehearsalDetectsIdentityDriftDuringWarmupAndCleanup() throws {
    for fault in ["warmupSwap", "cleanupDrift"] {
        let fixture = t40SplitFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored && result.verifiedReady)
        #expect(fixture.generations == 2 && fixture.pinnedDefaultReads > 0)
        #expect(!fixture.events.contains("recoveryStage:restored"))
        #expect(result.second?.localStopSucceeded == true)
        if fault == "warmupSwap" {
            t40SplitReleased(fixture, counts: [[2, 2, 2, 2], [1, 1, 1, 1]], references: 8)
        } else {
            t40SplitReleased(fixture, counts: [[2, 2, 2, 2], [2, 2, 2, 2]], references: 10)
        }
    }
}
