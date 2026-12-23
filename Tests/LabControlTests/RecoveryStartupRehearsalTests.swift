import Testing

@testable import LabControl

private func startupFixture(_ fault: String = "") -> RecoveryRehearsalFixture {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.stagedWake = true
    fixture.startupAlignment = true
    fixture.fault = fault
    return fixture
}

private func expectStartupReleased(_ fixture: RecoveryRehearsalFixture) {
    #expect(fixture.voiceAttachments == 0 && fixture.audibleSamples == 0)
    #expect(fixture.references.allSatisfy { $0.value == nil })
    for counts in fixture.startStopCounts {
        #expect(counts[0] == counts[1] && counts[2] == counts[3])
    }
}

@Test func t40StartupRehearsalAlignsBeforeArmingAndPinsWake() throws {
    let fixture = startupFixture()
    let result = try fixture.run()
    #expect(result.finding == .restored && result.armed)
    #expect(result.willSleep && result.didWake && result.verifiedReady)
    #expect(result.first?.localStopSucceeded == true && result.second?.localStopSucceeded == true)
    #expect(result.beforeIDs != result.afterIDs)
    #expect(fixture.launchedIDs == [result.beforeIDs, result.afterIDs])
    #expect(fixture.wakeStages == ["missing", "partial", "full"])
    #expect(fixture.startupEventsMatched && fixture.matched)
    #expect(fixture.startStopCounts == [[2, 2, 2, 2], [2, 2, 2, 2]])
    expectStartupReleased(fixture)
    let report = try RecoveryRehearsal.runStartupAlignment()
    #expect(report.matchedExpectation && report.synthetic)
    #expect(report.scenario == "recovery-startup-alignment")
    #expect(report.events.contains("startupDefaults:builtInAligned"))
    #expect(!report.events.contains("recoveryDefaults:acceptedAtoB"))
}

@Test func t40StartupRehearsalRefusesUnsafeDrift() throws {
    for fault in ["unknownOrigin", "inputDrift", "outputDrift", "postAlignmentDrift", "wakeDrift",
                  "secondGenerationDrift"] {
        let fixture = startupFixture(fault)
        let result = try fixture.run()
        #expect(result.finding != .restored)
        #expect(!fixture.startupEventsMatched)
        if fault == "unknownOrigin" || fault == "inputDrift" || fault == "outputDrift" {
            #expect(!result.armed)
        }
        if fault == "secondGenerationDrift" {
            #expect(fixture.generations == 2 && fixture.pinnedDefaultReads > 4)
        }
        expectStartupReleased(fixture)
    }
}

@Test func t40StartupRehearsalCancellationReleasesEveryGeneration() throws {
    for fault in ["cancelAfterAlignment", "cancelWake", "cancelSecond"] {
        let fixture = startupFixture(fault)
        #expect(throws: IndependentCapture.Problem.self) { try fixture.run() }
        if fault == "cancelSecond" { #expect(fixture.generations == 2) }
        if fault == "cancelAfterAlignment" { #expect(fixture.generations == 1) }
        expectStartupReleased(fixture)
    }
}
