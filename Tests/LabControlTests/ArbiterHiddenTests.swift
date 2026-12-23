import ConversationCore
import Foundation
import Testing

@testable import LabControl

func hiddenFixture(_ pairB: Bool = false) throws -> ArbiterFixture {
    let fixture = try ArbiterFixture(hidden: true)
    fixture.initial = pairB ? ArbiterFixture.hiddenB : ArbiterFixture.hiddenA
    fixture.defaultsBefore = pairB ? .init(input: 11, output: 12, systemOutput: 12)
        : .init(input: 21, output: 22, systemOutput: 22)
    fixture.defaultsAfter = fixture.defaultsBefore
    fixture.returned = hiddenRoutes(pairB: pairB)
    return fixture
}

func hiddenRoutes(pairB: Bool = false, virtual: Bool = false,
                  aInput: RouteEndpoint = ArbiterFixture.visible(11),
                  aOutput: RouteEndpoint = ArbiterFixture.visible(12),
                  bInput: RouteEndpoint = ArbiterFixture.visible(21),
                  bOutput: RouteEndpoint = ArbiterFixture.visible(22)) -> RouteSnapshot {
    RouteSnapshot(aInput: aInput, aOutput: aOutput, bInput: bInput, bOutput: bOutput,
                  aProfile: virtual && !pairB ? .virtual : .media,
                  bProfile: virtual && pairB ? .virtual : .media, bIsDefaultOutput: !pairB)
}

func expectHiddenReleased(_ fixture: ArbiterFixture) {
    #expect(fixture.submitted == 1 && fixture.left == 1 && fixture.captures == 0)
    #expect(!fixture.sinkRunning)
    #expect(!fixture.events.contains { $0.0 == "capture" || $0.0 == "finding" })
}

@Test func t40ArbiterHiddenRehearsalsAreScoped() throws {
    for scenario in ["arbitrate-hidden", "arbitrate-hidden-b", "arbitrate-hidden-direct", "arbitrate-hidden-stuck"] {
        let rehearsal = try ArbiterRehearsal.run(scenario: scenario)
        #expect(rehearsal.matchedExpectation)
        #expect(rehearsal.requestCount == 1 && rehearsal.leaveCount == 1 && rehearsal.captureCount == 0)
        let json = try #require(String(data: JSONEncoder().encode(rehearsal), encoding: .utf8))
        #expect(!json.contains("11-22-33-44-55-66") && !json.contains("AA-BB-CC-DD-EE-FF"))
        #expect(!json.contains("Private synthetic payload"))
    }
}

@Test func t40ArbiterHiddenDirectReturnAndCallbackOrdering() throws {
    for pairB in [false, true] {
        for callbackAt in [0.1, 0.4] {
            let fixture = try hiddenFixture(pairB)
            fixture.callbackAt = callbackAt
            let (outcome, _) = try fixture.run(mode: .hiddenRecovery)
            #expect(outcome == .passed)
            expectHiddenReleased(fixture)
            #expect(fixture.sinkIDs.isEmpty)
            #expect(fixture.time >= max(callbackAt, fixture.returnAt) + 0.5)
            #expect(fixture.events.filter { $0.0 == "completion" }.count == 1)
            #expect(fixture.events.contains { $0.0 == "cleanup" })
        }
    }
}

@Test func t40ArbiterHiddenVirtualRecoveryUsesCorrectOutput() throws {
    for pairB in [false, true] {
        for progress in [false, true] {
            let fixture = try hiddenFixture(pairB)
            fixture.returned = hiddenRoutes(pairB: pairB, virtual: true)
            fixture.onSinkStart = { fixture in
                if progress { fixture.sinkCallbacks = 1; fixture.sinkFrames = 960 }
                fixture.returned = hiddenRoutes(pairB: pairB)
            }
            #expect(try fixture.run(mode: .hiddenRecovery).0 == .passed)
            expectHiddenReleased(fixture)
            #expect(fixture.sinkIDs == [pairB ? 22 : 12])
            #expect(fixture.sinkStarts == 1 && fixture.sinkStops == 1 && fixture.sinkReleases == 1)
            #expect((fixture.sinkStopTime ?? 0) - (fixture.sinkStartTime ?? 0) <= 5.000_001)
            #expect((fixture.leaveTime ?? 0) - (fixture.sinkStopTime ?? 0) >= 0.5)
            #expect(fixture.events.contains {
                $0.0 == "outputProgress" && $0.1.contains(progress ? "frames: 960" : "frames: 0")
            })
        }
    }
}

@Test func t40ArbiterHiddenSequentialPublicationDoesNotProbeEarly() throws {
    for pairB in [false, true] {
        for outputFirst in [false, true] {
            let fixture = try hiddenFixture(pairB)
            let input = outputFirst ? ArbiterFixture.hidden : ArbiterFixture.visible(pairB ? 21 : 11)
            let output = outputFirst ? ArbiterFixture.visible(pairB ? 22 : 12) : ArbiterFixture.hidden
            let targetProfile: RouteSnapshot.Profile = outputFirst ? .virtual : .unknown
            fixture.returned = RouteSnapshot(
                aInput: pairB ? ArbiterFixture.visible(11) : input,
                aOutput: pairB ? ArbiterFixture.visible(12) : output,
                bInput: pairB ? input : ArbiterFixture.visible(21),
                bOutput: pairB ? output : ArbiterFixture.visible(22),
                aProfile: pairB ? .media : targetProfile,
                bProfile: pairB ? targetProfile : .media, bIsDefaultOutput: !pairB)
            fixture.onPump = { fixture in
                if fixture.time >= 0.5 && fixture.sinkStarts == 0 {
                    fixture.returned = hiddenRoutes(pairB: pairB, virtual: true)
                }
            }
            fixture.onSinkStart = { fixture in fixture.returned = hiddenRoutes(pairB: pairB) }
            #expect(try fixture.run(mode: .hiddenRecovery).0 == .passed)
            expectHiddenReleased(fixture)
            #expect((fixture.sinkStartTime ?? 0) >= 0.5)
            #expect(fixture.sinkIDs == [pairB ? 22 : 12])
        }
    }
}

@Test func t40ArbiterHiddenStuckAndPersistentVirtualAreBounded() throws {
    let stuck = try hiddenFixture()
    stuck.returnAt = .infinity
    let (outcome, summary) = try stuck.run(mode: .hiddenRecovery)
    #expect(outcome == .pending && summary.contains("Bluetooth"))
    #expect(stuck.time <= 10.000_001 && stuck.sinkIDs.isEmpty)
    expectHiddenReleased(stuck)
    let virtual = try hiddenFixture()
    virtual.returned = hiddenRoutes(virtual: true)
    #expect(try virtual.run(mode: .hiddenRecovery).0 == .pending)
    expectHiddenReleased(virtual)
    #expect(virtual.sinkIDs == [12] && virtual.sinkStops == 1 && virtual.sinkReleases == 1)
    #expect((virtual.sinkStopTime ?? 0) - (virtual.sinkStartTime ?? 0) <= 5.000_001)
}

@Test func t40ArbiterHiddenDuplicateCompletionDuringOutputStopsProbe() throws {
    let fixture = try hiddenFixture()
    fixture.returned = hiddenRoutes(virtual: true)
    fixture.onSinkStart = { $0.callback?(true, false) }
    #expect(try fixture.run(mode: .hiddenRecovery).0 == .failed)
    expectHiddenReleased(fixture)
    #expect(fixture.sinkIDs == [12] && fixture.sinkStops == 1 && fixture.sinkReleases == 1)
}

@Test func t40ArbiterHiddenMissingCompletionDiffersFromHiddenRoutes() throws {
    let missing = try hiddenFixture()
    missing.callbackAt = nil
    let (missingOutcome, missingSummary) = try missing.run(mode: .hiddenRecovery)
    let hidden = try hiddenFixture()
    hidden.returnAt = .infinity
    let (hiddenOutcome, hiddenSummary) = try hidden.run(mode: .hiddenRecovery)
    #expect(missingOutcome == .pending && hiddenOutcome == .pending)
    #expect(missingSummary != hiddenSummary && missingSummary.lowercased().contains("completion"))
    for fixture in [missing, hidden] {
        expectHiddenReleased(fixture)
        #expect(fixture.sinkIDs.isEmpty)
        #expect(!fixture.events.contains { $0.0 == "signal" })
    }
}

@Test func t40ArbiterHiddenCompletionFailuresAndLateCallback() throws {
    for fault in ["missing", "late", "duplicate", "failed"] {
        let fixture = try hiddenFixture()
        fixture.callbackAt = fault == "missing" ? nil : fault == "late" ? 11 : 0.1
        fixture.callbackTwice = fault == "duplicate"
        fixture.callbackFailed = fault == "failed"
        let outcome = try fixture.run(mode: .hiddenRecovery).0
        #expect(outcome == (fault == "duplicate" || fault == "failed" ? .failed : .pending))
        expectHiddenReleased(fixture)
        #expect(fixture.sinkIDs.isEmpty)
        if fault == "late" { fixture.callback?(true, false); #expect(fixture.left == 1) }
    }
}
