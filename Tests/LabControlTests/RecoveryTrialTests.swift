import ConversationCore
import Testing

@testable import LabControl

@Test func t40PhysicalRehearsalUsesTwoSilentGenerations() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        let rehearsal = try RecoveryRehearsal.run(scenario: scenario)
        #expect(rehearsal.matchedExpectation)
        #expect(rehearsal.measurement.synthetic)
        #expect(rehearsal.measurement.finding == .restored)
        #expect(rehearsal.measurement.armed)
        #expect(rehearsal.measurement.verifiedReady)
        #expect(rehearsal.measurement.first?.localStopSucceeded == true)
        #expect(rehearsal.measurement.second?.localStopSucceeded == true)
    }
}

@Test func t40PhysicalFreshAndReusedIDsOpenTheResolvedBindings() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        for sameIDs in [false, true] {
            let fixture = RecoveryRehearsalFixture(scenario: scenario)
            fixture.sameIDs = sameIDs
            let result = try fixture.run()
            #expect(result.finding == .restored)
            #expect(fixture.matched)
            #expect(fixture.launchedIDs == [result.beforeIDs, result.afterIDs])
            #expect((result.beforeIDs == result.afterIDs) == sameIDs)
            #expect(result.beforeIdle?.aOutput.rate == 44_100)
            #expect(result.first?.starts.last?.routes.aOutput.rate == 48_000)
        }
    }
}

@Test func t40PhysicalOrderedSleepWakeCanArriveTogether() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.fault = "raceWake"
    let result = try fixture.run()
    #expect(result.finding == .restored)
    #expect(result.willSleep && result.didWake)
    #expect(fixture.matched)
}

@Test func t40PhysicalSleepTransportLossStillUsesSleepNotification() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.fault = "sleepLoss"
    let result = try fixture.run()
    #expect(result.finding == .restored)
    #expect(result.willSleep && result.didWake)
}

@Test func t40PhysicalFailedSecondWarmupNeverRestores() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        let fixture = RecoveryRehearsalFixture(scenario: scenario)
        fixture.fault = "secondFailure"
        let result = try fixture.run()
        #expect(result.finding == .verificationFailed)
        #expect(result.verifiedReady)
        #expect(fixture.generations == 2)
        #expect(result.second?.issue != nil)
    }
}

@Test func t40PhysicalUnarmedSleepStopsTheWarmup() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.fault = "earlySleep"
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange)
    #expect(!result.armed)
    #expect(fixture.generations == 1)
}

@Test func t40PhysicalPowerChangeStopsVerificationWarmup() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.fault = "sleepDuringRecheck"
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange)
    #expect(result.verifiedReady)
    #expect(fixture.generations == 2)
}

@Test func t40PhysicalReadyAtDeadlineDoesNotOpenStreams() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "readyAtDeadline"
    let result = try fixture.run()
    #expect(result.finding == .notReady)
    #expect(fixture.generations == 0)
}

@Test func t40PhysicalLossOfBWhileWaitingNeverRestores() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "returnWrongLoss"
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange)
    #expect(result.lostA)
    #expect(fixture.generations == 1)
}

@Test func t40PhysicalIdleGapRestartsTheStabilityWindow() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "sampleGap"
    let result = try fixture.run()
    #expect(result.finding == .restored)
    #expect(fixture.gapInjected)
    #expect((result.returnSeconds ?? 0) >= 3.4)
}

@Test func t40PhysicalMissingActionNeverRestores() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        let fixture = RecoveryRehearsalFixture(scenario: scenario)
        fixture.fault = "noAction"
        let result = try fixture.run()
        #expect(result.finding == .noAction)
        #expect(!result.lostA && !result.willSleep && !result.didWake)
        #expect(fixture.generations == 1)
    }
}

@Test func t40PhysicalWrongLossDoesNotInviteReconnect() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "wrongLoss"
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange)
    #expect(!result.lostA)
    #expect(!fixture.waiting)
    #expect(fixture.generations == 1)
}

@Test func t40PhysicalEarlyReturnDoesNotProveDisconnect() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "earlyReturn"
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange)
    #expect(!result.lostA)
    #expect(!fixture.waiting)
}

@Test func t40PhysicalSleepRequiresWakeNotification() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.fault = "noWake"
    let result = try fixture.run()
    #expect(result.finding == .noWake)
    #expect(result.willSleep && !result.didWake)
    #expect(fixture.generations == 1)
}

@Test func t40PhysicalSecondApprovalIsRequired() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        let fixture = RecoveryRehearsalFixture(scenario: scenario)
        fixture.approveSecond = false
        let result = try fixture.run()
        #expect(result.finding == .recheckDeclined)
        #expect(!result.verifiedReady)
        #expect(fixture.generations == 1)
    }
}

@Test func t40PhysicalLossWithoutMissingInventoryDoesNotRestore() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "unwitnessedLoss"
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange)
    #expect(!result.lostA)
    #expect(!fixture.waiting)
}

@Test func t40PhysicalWakeWithoutSleepDoesNotRestore() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.fault = "earlyWake"
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange)
    #expect(!result.willSleep && !result.didWake)
}

@Test func t40PhysicalBackwardClockDoesNotRestore() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "clockError"
    let result = try fixture.run()
    #expect(result.finding == .timing)
    #expect(fixture.generations == 0)
}

@Test func t40PhysicalCancellationDuringRecheckPropagates() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "cancelRecheck"
    #expect(throws: IndependentCapture.Problem.self) { try fixture.run() }
    #expect(fixture.generations == 1)
}

@Test func t40PhysicalLocalStopFailureNeverRestores() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "stopFailure"
    let result = try fixture.run()
    #expect(result.finding == .stopFailed)
    #expect(result.first?.localStopSucceeded == false)
    #expect(fixture.generations == 1)
}

@Test func t40PhysicalFormatChangeNeverRestores() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "format"
    let result = try fixture.run()
    #expect(result.finding != .restored)
    #expect(fixture.generations == 1)
}

@Test func t40PhysicalRejectsChangedBindingAfterSecondApproval() throws {
    for fault in ["staleBinding", "defaultChange"] {
        let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
        fixture.fault = fault
        let result = try fixture.run()
        #expect(result.finding == .unexpectedChange)
        #expect(result.verifiedReady)
        #expect(fixture.generations == 1)
    }
}

@Test func t40PhysicalReturnDeadlineDoesNotProveRecovery() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "noReturn"
    let result = try fixture.run()
    #expect(result.finding == .unavailable)
    #expect(result.lostA)
    #expect(!result.verifiedReady)
    #expect(fixture.generations == 1)
}

@Test func t40PhysicalRejectsEarlyPowerNotification() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.power = .invalid
    let result = try fixture.run()
    #expect(result.finding == .unexpectedChange)
    #expect(!result.armed)
    #expect(fixture.generations == 0)
}

@Test func t40PhysicalCancellationPropagates() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.cancelled = true
    #expect(throws: IndependentCapture.Problem.self) { try fixture.run() }
    #expect(fixture.generations == 0)
}
