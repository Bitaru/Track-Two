import Testing

@testable import LabControl

private func t40WakeAlertFixture(_ fault: String = "") -> RecoveryRehearsalFixture {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.stagedWake = true
    fixture.splitWake = true
    fixture.alertAlignment = true
    fixture.fault = fault
    return fixture
}

private func t40WakeAlertReleased(_ fixture: RecoveryRehearsalFixture) {
    #expect(fixture.voiceAttachments == 0 && fixture.audibleSamples == 0)
    #expect(fixture.references.allSatisfy { $0.value == nil })
    for counts in fixture.startStopCounts {
        #expect(counts[0] == counts[1] && counts[2] == counts[3])
        #expect(counts[0] <= 2 && counts[2] <= 2)
    }
}

@Test func t40WakeAlertRehearsalAlignsDuringSecondBWarmup() throws {
    let fixture = t40WakeAlertFixture()
    let result = try fixture.run()
    #expect(result.finding == .restored && result.verifiedReady)
    #expect(result.first?.issue == nil && result.second?.issue == nil)
    #expect(result.first?.localStopSucceeded == true && result.second?.localStopSucceeded == true)
    #expect(result.beforeIDs != result.afterIDs)
    #expect(fixture.launchedIDs == [result.beforeIDs, result.afterIDs])
    #expect(fixture.startStopCounts == [[2, 2, 2, 2], [2, 2, 2, 2]])
    #expect(fixture.pinnedDefaultReads > 0 && fixture.wakeStages == ["missing", "partial", "full"])
    #expect(result.defaultsBeforeSleep == .init(microphone: .pairA, playback: .pairA, alerts: .pairB))
    #expect(result.defaultsAfterWake == .init(microphone: .pairB, playback: .pairB, alerts: .builtIn))
    #expect(result.wakePolicy == .splitAlerts)
    let start = try #require(fixture.alertBStartedAt)
    let moved = try #require(fixture.alertMovedAt)
    let committed = try #require(fixture.alertCommittedAt)
    #expect(moved - start >= 0.44 && moved - start < 0.55)
    #expect(committed - moved >= 0.5 && committed - start <= 3)
    let accepted = try #require(fixture.events.firstIndex(of: "recoveryDefaults:acceptedSplitAlerts"))
    let ready = try #require(fixture.events.firstIndex(of: "recoveryStage:verificationReady"))
    let warmup = try #require(fixture.events.firstIndex(of: "recoveryStage:verificationWarmup"))
    let changing = try #require(fixture.events.firstIndex(of: "startupDefaults:changing"))
    let aligned = try #require(fixture.events.firstIndex(of: "startupDefaults:builtInAligned"))
    let output = try #require(fixture.events[aligned...].firstIndex(of: "voiceStage:outputB"))
    let stopped = try #require(fixture.events[output...].firstIndex(of: "recoveryStop:succeeded"))
    let idle = try #require(fixture.events[stopped...].firstIndex(of: "recoveryIdle:confirmed"))
    let restored = try #require(fixture.events.firstIndex(of: "recoveryStage:restored"))
    #expect(accepted < ready && ready < warmup && warmup < changing && changing < aligned)
    #expect(aligned < output && output < stopped && stopped < idle && idle < restored)
    #expect(fixture.events.filter { $0 == "recoveryDefaults:acceptedSplitAlerts" }.count == 1)
    t40WakeAlertReleased(fixture)
}

@Test func t40WakeAlertRejectsUnsafeBWarmupChanges() throws {
    let cases: [(String, RecoveryRouteFault)] = [
        ("alertMicDrift", .defaults(microphone: .changed, playback: nil, alerts: nil)),
        ("alertMediaDrift", .defaults(microphone: nil, playback: .changed, alerts: nil)),
        ("alertCombinedDrift", .defaults(microphone: .changed, playback: .changed, alerts: nil)),
        ("alertZero", .defaults(microphone: nil, playback: nil, alerts: .missing)),
        ("alertUnrelated", .defaults(microphone: nil, playback: nil, alerts: .changed)),
        ("alertMissing", .alertUnverified), ("alertChanged", .alertIdentity),
        ("alertRead", .alertRead(selector: 42, status: -7))
    ]
    for (fault, reason) in cases {
        let fixture = t40WakeAlertFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored && result.verifiedReady)
        #expect(result.second?.localStopSucceeded == true)
        #expect(fixture.events.contains("routeFailure:\(reason.detail)"))
        #expect(fixture.startStopCounts.last == [1, 1, 0, 0])
        #expect(!fixture.events.contains("startupDefaults:builtInAligned"))
        #expect(!fixture.events.contains("recoveryStage:restored"))
        t40WakeAlertReleased(fixture)
    }
}

@Test func t40WakeAlertRejectsLateChurningAndCancellation() throws {
    for fault in ["alertLate", "alertChurning"] {
        let fixture = t40WakeAlertFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored)
        #expect(!fixture.events.contains("recoveryStage:restored"))
        #expect(fixture.startStopCounts.last?[2] == 0)
        t40WakeAlertReleased(fixture)
    }
}

@Test func t40WakeAlertCancellationStopsBeforeOutput() throws {
    let fixture = t40WakeAlertFixture("cancelAfterAlignment")
    do {
        _ = try fixture.run()
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {}
    #expect(fixture.events.contains("startupDefaults:builtInAligned"))
    #expect(fixture.startStopCounts.last == [1, 1, 0, 0])
    #expect(!fixture.events.contains("recoveryStage:restored"))
    t40WakeAlertReleased(fixture)
}

@Test func t40WakeAlertRejectsDriftAtReadyBeforeRestart() throws {
    let fixture = t40WakeAlertFixture("postReadyDrift")
    let result = try fixture.run()
    let reason = RecoveryRouteFault.defaults(microphone: .changed, playback: .changed, alerts: .changed)
    #expect(result.finding == .unexpectedChange && result.verifiedReady)
    #expect(result.second == nil && fixture.generations == 1)
    #expect(fixture.events.contains("recoveryStage:verificationWarmup"))
    #expect(fixture.events.contains("routeFailure:\(reason.detail)"))
    #expect(!fixture.events.contains("startupDefaults:builtInAligned"))
    #expect(!fixture.events.contains("recoveryStage:restored"))
    #expect(fixture.events.filter { $0 == "recoveryDefaults:acceptedSplitAlerts" }.count == 1)
    t40WakeAlertReleased(fixture)
}

@Test func t40WakeAlertRejectsPostCommitDriftBeforeOutput() throws {
    let fixture = t40WakeAlertFixture("alertPostCommit")
    let result = try fixture.run()
    let reason = RecoveryRouteFault.defaults(microphone: nil, playback: nil, alerts: .changed)
    #expect(result.finding == .verificationFailed && fixture.generations == 2)
    #expect(result.second?.issue == .route && result.second?.localStopSucceeded == true)
    #expect(fixture.events.contains("startupDefaults:builtInAligned"))
    #expect(fixture.events.contains("routeFailure:\(reason.detail)"))
    #expect(fixture.startStopCounts.last == [1, 1, 0, 0])
    #expect(!fixture.events.contains("recoveryStage:restored"))
    t40WakeAlertReleased(fixture)
}

@Test func t40WakeAlertRejectsCleanupDriftAfterCompleteWarmup() throws {
    let fixture = t40WakeAlertFixture("alertCleanup")
    let result = try fixture.run()
    let reason = RecoveryRouteFault.defaults(microphone: nil, playback: nil, alerts: .changed)
    #expect(result.finding == .verificationFailed && fixture.generations == 2)
    #expect(result.second?.issue == .cleanup && result.second?.localStopSucceeded == true)
    #expect(fixture.events.contains("startupDefaults:builtInAligned"))
    #expect(fixture.events.contains("cleanupRouteFailure:\(reason.detail)"))
    #expect(fixture.events.lastIndex(of: "recoveryIdle:unavailable") != nil)
    #expect(fixture.startStopCounts.last == [2, 2, 2, 2])
    #expect(!fixture.events.contains("recoveryStage:restored"))
    t40WakeAlertReleased(fixture)
}

@Test func t40WakeAlertRejectsFinalOnlyDriftAfterIdle() throws {
    let fixture = t40WakeAlertFixture("alertFinal")
    let result = try fixture.run()
    let reason = RecoveryRouteFault.defaults(microphone: nil, playback: nil, alerts: .changed)
    #expect(result.finding == .unexpectedChange && fixture.generations == 2)
    #expect(result.second?.issue == nil && result.second?.localStopSucceeded == true)
    #expect(fixture.events.contains("startupDefaults:builtInAligned") && fixture.alertFinalCheck)
    let idle = try #require(fixture.events.lastIndex(of: "recoveryIdle:confirmed"))
    let failure = try #require(fixture.events.firstIndex(of: "routeFailure:\(reason.detail)"))
    #expect(idle < failure)
    #expect(fixture.startStopCounts.last == [2, 2, 2, 2])
    #expect(!fixture.events.contains("recoveryStage:restored"))
    t40WakeAlertReleased(fixture)
}

@Test func t40WakeAlertFailedStopNeverRestores() throws {
    let fixture = t40WakeAlertFixture("secondStopFailure")
    let result = try fixture.run()
    #expect(result.finding == .stopFailed && fixture.generations == 2)
    #expect(result.second?.localStopSucceeded == false)
    #expect(fixture.events.contains("startupDefaults:builtInAligned"))
    #expect(fixture.events.contains("recoveryStop:failed"))
    #expect(fixture.startStopCounts.last == [2, 2, 2, 2])
    #expect(!fixture.events.contains("recoveryStage:restored"))
    t40WakeAlertReleased(fixture)
}

@Test func t40WakeAlertKeepsPrimaryAndCleanupIdentityFailuresDistinct() throws {
    let fixture = t40WakeAlertFixture("alertIdentityAndCleanup")
    let result = try fixture.run()
    #expect(result.finding != .restored)
    #expect(fixture.events.contains("routeFailure:\(RecoveryRouteFault.alertIdentity.detail)"))
    #expect(fixture.events.contains("cleanupRouteFailure:\(RecoveryRouteFault.alertUnverified.detail)"))
    #expect(fixture.startStopCounts.last == [1, 1, 0, 0])
    #expect(!fixture.events.contains("recoveryStage:restored"))
    t40WakeAlertReleased(fixture)
}
