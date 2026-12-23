import Testing

@testable import LabControl

private func switchedWakeFixture(_ fault: String = "") -> RecoveryRehearsalFixture {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.stagedWake = true
    fixture.wakeDefaultSwitch = true
    fixture.fault = fault
    return fixture
}

private func expectSilentAndReleased(_ fixture: RecoveryRehearsalFixture) {
    #expect(fixture.voiceAttachments == 0)
    #expect(fixture.audibleSamples == 0)
    #expect(fixture.references.allSatisfy { $0.value == nil })
    for counts in fixture.startStopCounts {
        #expect(counts[0] == counts[1])
        #expect(counts[2] == counts[3])
        #expect(counts[0] <= 2 && counts[2] <= 2)
    }
}

@Test func t40PhysicalSwitchedWakeSimulationUsesPinnedFreshRoutes() throws {
    let fixture = switchedWakeFixture()
    let result = try fixture.run()
    #expect(result.finding == .restored)
    #expect(result.willSleep && result.didWake && result.verifiedReady)
    #expect(result.first?.localStopSucceeded == true && result.second?.localStopSucceeded == true)
    #expect(fixture.switchedBeforeFull && fixture.pinnedDefaultReads > 0)
    #expect(fixture.wakeStages == ["missing", "partial", "full"])
    #expect(fixture.launchedIDs == [result.beforeIDs, result.afterIDs])
    #expect(result.beforeIDs != result.afterIDs)
    #expect(fixture.startStopCounts == [[2, 2, 2, 2], [2, 2, 2, 2]])
    #expect(fixture.matched)
    expectSilentAndReleased(fixture)
    let report = try RecoveryRehearsal.runSleepWakeDefaultSwitch()
    #expect(report.matchedExpectation)
    #expect(report.scenario == "recovery-sleep-wake-default-switch")
    #expect(report.measurement.scenario == .sleepWake)
}

@Test func t40PhysicalSwitchedWakeIncompleteOrUnstableTimesOut() throws {
    for fault in ["noReturn", "partialReturn", "fallback", "mixed", "churning"] {
        let fixture = switchedWakeFixture(fault)
        let result = try fixture.run()
        #expect(result.finding == .unavailable)
        #expect(!result.verifiedReady && fixture.generations == 1)
        #expect(!fixture.events.contains("recoveryDefaults:acceptedAtoB"))
        expectSilentAndReleased(fixture)
    }
}

@Test func t40PhysicalLateSwitchRestartsWakeStability() throws {
    let fixture = switchedWakeFixture("lateSwitch")
    let result = try fixture.run()
    #expect(result.finding == .restored)
    #expect((result.returnSeconds ?? 0) >= 3.3)
    #expect(fixture.generations == 2 && fixture.pinnedDefaultReads > 0)
    let full = try #require(fixture.firstFullWakeAt)
    let switched = try #require(fixture.wakeSwitchAt)
    let ready = try #require(fixture.readyEventAt)
    #expect(switched > full && switched - full < 0.5)
    #expect(ready - switched >= 0.5)
    #expect(fixture.events.contains("recoveryDefaults:acceptedAtoB"))
    #expect(fixture.matched)
    #expect(result.first?.localStopSucceeded == true && result.first?.issue == nil)
    #expect(result.second?.localStopSucceeded == true && result.second?.issue == nil)
    #expect(fixture.startStopCounts == [[2, 2, 2, 2], [2, 2, 2, 2]])
    expectSilentAndReleased(fixture)
}

@Test func t40PhysicalSwitchedWakeRequiresSecondApproval() throws {
    let declined = switchedWakeFixture()
    declined.approveSecond = false
    let result = try declined.run()
    #expect(result.finding == .recheckDeclined && !result.verifiedReady)
    #expect(declined.generations == 1)
    expectSilentAndReleased(declined)

    let cancelled = switchedWakeFixture("cancelRecheck")
    #expect(throws: IndependentCapture.Problem.self) { try cancelled.run() }
    #expect(cancelled.generations == 1)
    expectSilentAndReleased(cancelled)
}

@Test func t40PhysicalSwitchedWakeRevertAfterApprovalDoesNotStart() throws {
    let fixture = switchedWakeFixture("revertAfterReady")
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange && result.verifiedReady)
    #expect(fixture.generations == 1)
    #expect(result.second == nil)
    #expect(fixture.wakeWarmupDriftAt == nil)
    expectSilentAndReleased(fixture)
}

@Test func t40PhysicalSwitchedWakeChangeDuringWarmupStopsAndReleases() throws {
    let fixture = switchedWakeFixture("changeDuringWarmup")
    let result = try fixture.run()
    #expect(result.finding == .verificationFailed && result.verifiedReady)
    #expect(fixture.generations == 2 && fixture.pinnedDefaultReads > 0)
    #expect(fixture.wakeWarmupDriftAt != nil)
    let counts = try #require(fixture.startStopCounts.last)
    #expect(counts[0] > 0 && counts[2] > 0)
    #expect(result.second?.issue != nil && result.second?.localStopSucceeded == true)
    #expect(fixture.events.contains("incident:route"))
    expectSilentAndReleased(fixture)
}

@Test func t40PhysicalSwitchedWakePendingDeadlineStartsAtSleep() throws {
    let fixture = switchedWakeFixture("lateWakeNoReturn")
    let result = try fixture.run()
    let sleep = try #require(fixture.witnessedSleepAt)
    let wake = try #require(fixture.witnessedWakeAt)
    #expect(result.finding == .unavailable && result.outcome == .pending)
    #expect(result.willSleep && result.didWake && !result.verifiedReady)
    #expect(wake - sleep >= 44)
    #expect(fixture.clock - sleep >= 45 && fixture.clock - sleep < 45.1)
    #expect(fixture.clock - wake < 2)
    #expect(result.returnSeconds == nil && fixture.generations == 1)
    expectSilentAndReleased(fixture)
}

@Test func t40PhysicalSwitchedWakeFailedSecondStopNeverRestores() throws {
    let fixture = switchedWakeFixture("secondStopFailure")
    let result = try fixture.run()
    #expect(result.finding == .stopFailed)
    #expect(result.second?.localStopSucceeded == false)
    #expect(fixture.generations == 2)
    expectSilentAndReleased(fixture)
}
