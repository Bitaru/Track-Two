import ConversationCore
import Testing

@testable import LabControl

@Test func t40WakeRestartRejectsUnsafeReplacementProfilesBeforeInputStart() throws {
    for fault: WakeRestartFixture.Fault in [.replacementVirtual, .replacementUnknown] {
        let fixture = WakeRestartFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored && fixture.base.generations == 3)
        #expect(result.beforeBRestart?.inputFailure?.reason == .noSignal)
        #expect(result.second?.issue == .route && result.second?.localStopSucceeded == true)
        #expect(fixture.counts.last == [0, 0, 0, 0])
        #expect(!fixture.events.contains("recoveryRestartB:verified"))
        #expect(fixture.owners.allSatisfy { $0.value == nil })
    }
}

@Test func t40WakeRestartRejectsProfileDriftDuringReplacementInputStartup() throws {
    let cases: [(WakeRestartFixture.Fault, (RouteSnapshot.Profile, [Int]))] = [
        (.replacementPreparedVirtual, (.virtual, [0, 1, 0, 0])),
        (.replacementPreparedUnknown, (.unknown, [0, 1, 0, 0])),
        (.replacementStartedVirtual, (.virtual, [1, 1, 0, 0])),
        (.replacementStartedUnknown, (.unknown, [1, 1, 0, 0]))
    ]
    for (fault, (unsafe, counts)) in cases {
        let fixture = WakeRestartFixture(fault)
        let result = try fixture.run()
        #expect(fixture.replacementProfiles.first == .voice)
        #expect(fixture.replacementProfiles.contains(unsafe))
        #expect(result.finding != .restored && fixture.base.generations == 3)
        #expect(result.beforeBRestart?.inputFailure?.reason == .noSignal)
        #expect(result.second?.issue == .route && result.second?.localStopSucceeded == true)
        #expect(fixture.counts.last == counts)
        #expect(!fixture.events.contains("recoveryRestartB:verified"))
        #expect(fixture.owners.allSatisfy { $0.value == nil })
    }
}

@Test func t40WakeRestartRejectsReplacementIdleFormatDrift() throws {
    let cases: [(WakeRestartFixture.Fault, [Int])] = [
        (.replacementIdleFormat, [0, 0, 0, 0]),
        (.replacementPreparedFormat, [0, 1, 0, 0])
    ]
    for (fault, counts) in cases {
        let fixture = WakeRestartFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored && fixture.base.generations == 3)
        #expect(result.beforeBRestart?.inputFailure?.reason == .noSignal)
        #expect(result.second?.localStopSucceeded == true)
        #expect(fixture.counts.last == counts)
        #expect(!fixture.events.contains("recoveryRestartB:verified"))
        #expect(fixture.owners.allSatisfy { $0.value == nil })
    }
}

@Test func t40WakeRestartRejectsCancellationOrDelayDuringFinalPreparedRouteRead() throws {
    for fault: WakeRestartFixture.Fault in [.replacementFinalCancel, .replacementFinalDelay] {
        let fixture = WakeRestartFixture(fault)
        if fault == .replacementFinalCancel {
            do {
                _ = try fixture.run()
                Issue.record("Expected cancellation")
            } catch IndependentCapture.Problem.cancelled {
                // Expected cancellation during the final prepared route read.
            }
        } else {
            let result = try fixture.run()
            #expect(result.finding != .restored)
            #expect(result.beforeBRestart?.inputFailure?.reason == .noSignal)
            #expect(result.second?.issue == .timing && result.second?.localStopSucceeded == true)
        }
        #expect(fixture.preparedBReads == 2)
        #expect(fixture.releasedBReads > 0)
        #expect(fixture.base.generations == 3)
        #expect(fixture.counts.last == [0, 1, 0, 0])
        #expect(!fixture.events.contains("recoveryRestartB:verified"))
        #expect(fixture.owners.allSatisfy { $0.value == nil })
    }
}

@Test func t40WakeRestartAllowsFormatNegotiationAfterActivation() throws {
    let fixture = WakeRestartFixture()
    let result = try fixture.run()
    #expect(result.finding == .restored && fixture.base.generations == 3)
    #expect(fixture.events.contains("recoveryRestartB:verified"))
    #expect(fixture.counts.last == [2, 2, 2, 2])
}

@Test func t40WakeRestartAllowsReplacementMediaToPromoteToVoice() throws {
    let fixture = WakeRestartFixture(.replacementMedia)
    let result = try fixture.run()
    #expect(result.finding == .restored && fixture.base.generations == 3)
    let reopen = try #require(fixture.events.firstIndex(of: "recoveryRestartB:reopening"))
    let media = try #require(fixture.events[reopen...].firstIndex(of: "routeProfileB:media"))
    let voice = try #require(fixture.events[media...].firstIndex(of: "routeProfileB:voice"))
    let verified = try #require(fixture.events.firstIndex(of: "recoveryRestartB:verified"))
    #expect(reopen < media && media < voice && voice < verified)
    #expect(fixture.bSignalAtOutput && fixture.counts.last == [2, 2, 2, 2])
}

@Test func t40WakeRestartRejectsRolledBackCommittedAlerts() throws {
    let fixture = WakeRestartFixture(.replacementRollback)
    let result = try fixture.run()
    #expect(result.finding != .restored && fixture.base.generations == 3)
    #expect(fixture.events.contains("startupDefaults:builtInAligned"))
    #expect(fixture.events.contains("recoveryRestartB:reopening"))
    #expect(!fixture.events.contains("recoveryRestartB:verified"))
    #expect(fixture.counts.last == [1, 1, 0, 0])
    #expect(fixture.owners.allSatisfy { $0.value == nil })
}

@Test func t40WakeRestartRejectsVoicePromotedNearSilentWindowEnd() throws {
    let fixture = WakeRestartFixture(.staleVoice)
    let result = try fixture.run()
    let voice = try #require(fixture.secondVoiceAt)
    let window = try #require(fixture.secondSilentWindowAt)
    #expect(window >= voice && window - voice < 0.5)
    #expect(result.finding != .restored && fixture.base.generations == 2)
    #expect(!fixture.events.contains("recoveryRestartB:reopening"))
}

@Test func t40WakeRestartFailsClosedOnTransientIdleDrift() throws {
    for fault: WakeRestartFixture.Fault in [.transientIdentity, .transientDefaults] {
        let fixture = WakeRestartFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored && fixture.base.generations == 2)
        #expect(fixture.recheckSamples == 4)
        #expect(!fixture.events.contains("recoveryRestartB:reopening"))
        #expect(fixture.owners.allSatisfy { $0.value == nil })
    }
}

@Test func t40WakeRestartAcceptsFirstGenerationLiveShapedSilence() throws {
    let fixture = FormatWarmupFixture(.noSignal)
    defer { fixture.clear() }
    let inputs = OutputInputs(settling: true)
    inputs.begin(.inputB)
    try inputs.prepare(first: false, uid: SimulatedAdapter.secondUID, adapter: fixture)
    try inputs.start(first: false)
    defer { inputs.stop() }
    let session = try #require(fixture.sessions.first)
    session.ingest(value: 0, rate: 48_000)
    try inputs.sampleB(requireProgress: false)
    #expect(inputs.generationB == 1)
    #expect(session.tap.accumulator.frames > 0 && session.tap.accumulator.nonzeros == 0)
    #expect(inputs.silentBWindow)
}

@Test func t40WakeRestartRejectsFirstObservedSilentLaterFormatGeneration() throws {
    let fixture = FormatWarmupFixture(.noSignal)
    defer { fixture.clear() }
    let inputs = OutputInputs(settling: true)
    inputs.begin(.inputB)
    try inputs.prepare(first: false, uid: SimulatedAdapter.secondUID, adapter: fixture)
    try inputs.start(first: false)
    defer { inputs.stop() }
    let session = try #require(fixture.sessions.first)
    session.ingest(value: 0, rate: 24_000)
    session.ingest(value: 0, rate: 48_000)
    try inputs.sampleB(requireProgress: false)
    #expect(inputs.generationB == 2)
    #expect(session.tap.accumulator.frames > 0 && session.tap.accumulator.nonzeros == 0)
    #expect(!inputs.silentBWindow)
}
