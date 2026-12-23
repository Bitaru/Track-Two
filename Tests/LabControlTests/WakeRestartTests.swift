import Testing

@testable import LabControl

@Test func t40WakeRestartRehearsalUsesFreshReleasedTransport() throws {
    let fixture = WakeRestartFixture()
    let result = try fixture.run()
    #expect(result.finding == .restored && result.verifiedReady)
    let prior = try #require(result.beforeBRestart)
    let proof = try #require(result.bRestartProof)
    #expect(proof.virtualToVoice && (3...3.35).contains(proof.silentSeconds))
    #expect(proof.voiceSeconds >= 0.5 && proof.idleSeconds >= 0.5 && proof.idleSeconds < 3)
    let voiceAt = try #require(fixture.secondVoiceAt)
    let windowAt = try #require(fixture.secondSilentWindowAt)
    #expect(abs(proof.voiceSeconds - (windowAt - voiceAt)) < 0.000_001)
    let final = try #require(result.second)
    let failure = try #require(prior.inputFailure)
    #expect(result.first?.issue == nil && result.first?.localStopSucceeded == true)
    #expect(prior.issue == .input && prior.recovered && prior.localStopSucceeded == true)
    #expect(prior.starts.isEmpty && prior.inputStages?.isEmpty == true)
    #expect(failure.stage == .inputB && failure.role == .bInput && failure.reason == .noSignal)
    #expect(failure.aInput == nil && failure.formatIssue == nil)
    #expect(failure.bInput.sampleBuffers > 0 && failure.bInput.frames > 0 && failure.bInput.nonzeroSamples == 0)
    #expect(final.issue == nil && final.recovered && final.localStopSucceeded == true)
    #expect(final.starts.map(\.destinationA) == [false, true])
    let stages = try #require(final.inputStages)
    #expect(stages.count == 3 && stages.allSatisfy { $0.bNonzeroSamples > 0 && $0.bFrames > 0 })
    #expect(fixture.base.generations == 3)
    #expect(fixture.base.launchedIDs == [result.beforeIDs, result.afterIDs, result.afterIDs])
    #expect(fixture.counts == [[2, 2, 2, 2], [1, 1, 0, 0], [2, 2, 2, 2]])
    #expect(!fixture.startsWithLiveOwner && fixture.owners.allSatisfy { $0.value == nil })
    #expect(fixture.voiceAttachments == 0 && fixture.audibleSamples == 0 && fixture.bSignalAtOutput)
    let aligned = try #require(fixture.events.firstIndex(of: "startupDefaults:builtInAligned"))
    let stop = try #require(fixture.events[aligned...].firstIndex(of: "recoveryStop:succeeded"))
    let idle = try #require(fixture.events[stop...].firstIndex(of: "recoveryIdle:confirmed"))
    let recheck = try #require(fixture.events.firstIndex(of: "recoveryRestartB:rechecking"))
    let reopen = try #require(fixture.events.firstIndex(of: "recoveryRestartB:reopening"))
    let verified = try #require(fixture.events.firstIndex(of: "recoveryRestartB:verified"))
    #expect(aligned < stop && stop < idle && idle < recheck && recheck < reopen && reopen < verified)
    #expect(fixture.events.filter { $0 == "startupDefaults:builtInAligned" }.count == 1)
    #expect(fixture.events.filter { $0.hasPrefix("recoveryRestartB:") } == [
        "recoveryRestartB:rechecking", "recoveryRestartB:reopening", "recoveryRestartB:verified"])
}

@Test func t40WakeRestartSilentReplacementNeverRetriesAgain() throws {
    let fixture = WakeRestartFixture(.replacementSilent)
    let result = try fixture.run()
    #expect(result.finding == .verificationFailed && fixture.base.generations == 3)
    #expect(result.beforeBRestart?.inputFailure?.reason == .noSignal)
    #expect(result.second?.inputFailure?.reason == .noSignal)
    #expect(result.second?.localStopSucceeded == true)
    #expect(fixture.counts == [[2, 2, 2, 2], [1, 1, 0, 0], [1, 1, 0, 0]])
    #expect(fixture.events.filter { $0 == "recoveryRestartB:reopening" }.count == 1)
    #expect(!fixture.events.contains("recoveryRestartB:verified"))
    #expect(fixture.events.filter { $0 == "startupDefaults:builtInAligned" }.count == 1)
    #expect(!fixture.startsWithLiveOwner && fixture.owners.allSatisfy { $0.value == nil })
}

@Test func t40WakeRestartRejectsRecheckDriftAndReadFailures() throws {
    for fault: WakeRestartFixture.Fault in [.busy, .identity, .format, .defaults, .read, .deadline] {
        let fixture = WakeRestartFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored && fixture.base.generations == 2)
        #expect(result.beforeBRestart == nil && result.second?.inputFailure?.reason == .noSignal)
        #expect(fixture.events.contains("recoveryRestartB:rechecking"))
        #expect(!fixture.events.contains("recoveryRestartB:reopening"))
        #expect(fixture.owners.allSatisfy { $0.value == nil })
    }
}

@Test func t40WakeRestartGapRestartsIdleInterval() throws {
    let fixture = WakeRestartFixture(.gap)
    let result = try fixture.run()
    #expect(result.finding == .restored && fixture.base.generations == 3)
    #expect(fixture.recheckSamples >= 14)
    let proof = try #require(result.bRestartProof)
    #expect(proof.idleSeconds >= 0.5 && proof.idleSeconds < 3)
}

@Test func t40WakeRestartCancellationAndPowerPreventReopening() throws {
    let cancelled = WakeRestartFixture(.cancel)
    #expect(throws: IndependentCapture.Problem.self) { try cancelled.run() }
    #expect(cancelled.base.generations == 2 && !cancelled.events.contains("recoveryRestartB:reopening"))
    let power = WakeRestartFixture(.power)
    let result = try power.run()
    #expect(result.finding == .unexpectedChange && power.base.generations == 2)
    #expect(!power.events.contains("recoveryRestartB:reopening"))
}

@Test func t40WakeRestartNeverRetriesUnqualifiedWarmup() throws {
    for fault: WakeRestartFixture.Fault in [
        .noProgress, .voiceOnly, .virtualOnly, .unknown, .staleVoice
    ] {
        let fixture = WakeRestartFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored && fixture.base.generations == 2)
        #expect(result.beforeBRestart == nil)
        #expect(!fixture.events.contains { $0.hasPrefix("recoveryRestartB:") })
        #expect(fixture.owners.allSatisfy { $0.value == nil })
    }
}

@Test func t40WakeRestartInjectedPreflightFailuresNeverReopen() throws {
    for fault: WakeRestartFixture.Fault in [.idleFailure, .formatFailure, .counterReset] {
        let fixture = WakeRestartFixture(fault)
        let result = try fixture.run()
        let second = try #require(result.second)
        switch fault {
        case .idleFailure:
            #expect(!second.recovered)
        case .formatFailure:
            #expect(second.issue == .format && second.inputFailure?.reason == .formatChanged)
        case .counterReset:
            #expect(second.inputFailure?.reason == .invalidCounters)
        default:
            Issue.record("Unexpected fixture fault")
        }
        #expect(result.finding == .verificationFailed && fixture.base.generations == 2)
        #expect(result.beforeBRestart == nil && !fixture.events.contains("recoveryRestartB:reopening"))
        #expect(fixture.owners.allSatisfy { $0.value == nil })
    }
}

@Test func t40WakeRestartFailedBStopNeverReopens() throws {
    let fixture = WakeRestartFixture(.stop)
    let result = try fixture.run()
    #expect(result.finding == .stopFailed && fixture.base.generations == 2)
    #expect(result.second?.inputFailure?.reason == .noSignal)
    #expect(result.second?.localStopSucceeded == false && result.beforeBRestart == nil)
    #expect(!fixture.events.contains("recoveryRestartB:reopening"))
    #expect(fixture.owners.allSatisfy { $0.value == nil })
}

@Test func t40WakeRestartPendingAlertDriftNeverReopens() throws {
    let fixture = WakeRestartFixture(.pendingAlertDrift)
    let result = try fixture.run()
    #expect(result.finding != .restored && fixture.base.generations == 2)
    #expect(result.second?.inputFailure?.reason == .noSignal && result.beforeBRestart == nil)
    let aligned = try #require(fixture.events.lastIndex(of: "startupDefaults:builtInAligned"))
    let changing = try #require(fixture.events.lastIndex(of: "startupDefaults:changing"))
    #expect(aligned < changing)
    #expect(!fixture.events.contains("recoveryRestartB:reopening"))
    #expect(fixture.owners.allSatisfy { $0.value == nil })
}

@Test func t40WakeRestartNeverAppliesToInitialOrReconnectRuns() throws {
    let initial = RecoveryRehearsalFixture(scenario: .sleepWake)
    initial.fault = "stopFailure"
    let failed = try initial.run()
    #expect(failed.finding == .stopFailed && initial.generations == 1)
    #expect(!initial.events.contains { $0.hasPrefix("recoveryRestartB:") })
    let reconnect = RecoveryRehearsalFixture(scenario: .reconnect)
    reconnect.stagedReconnect = true
    let restored = try reconnect.run()
    #expect(restored.finding == .restored && reconnect.generations == 2)
    #expect(!reconnect.events.contains { $0.hasPrefix("recoveryRestartB:") })
}

@Test func t40WakeRestartHealthyWakeDoesNotRestart() throws {
    let fixture = WakeRestartFixture(.healthy)
    let result = try fixture.run()
    #expect(result.finding == .restored && result.beforeBRestart == nil)
    #expect(fixture.base.generations == 2 && result.second?.issue == nil)
    #expect(!fixture.events.contains { $0.hasPrefix("recoveryRestartB:") })
}
