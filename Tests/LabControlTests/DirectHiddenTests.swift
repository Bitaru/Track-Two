import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func t40DirectRehearsalsUseOnlySyntheticEvidence() throws {
    for scenario in ["direct-hidden", "direct-hidden-b", "direct-hidden-stuck",
                     "direct-hidden-virtual", "direct-hidden-rejected"] {
        let result = try DirectHiddenRehearsal.run(scenario: scenario)
        #expect(result.matchedExpectation)
        #expect(result.requestCount == 0 && result.leaveCount == 0 && result.captureCount == 0)
        let json = try #require(String(data: JSONEncoder().encode(result), encoding: .utf8))
        #expect(!json.contains("11-22-33-44-55-66"))
        #expect(!json.contains("AA-BB-CC-DD-EE-FF"))
        #expect(!result.observations.contains { $0.kind == "arbitration" || $0.kind == "capture" })
    }
    #expect(throws: AudioSimulation.Problem.self) { try DirectHiddenRehearsal.run(scenario: "invalid") }
}

@Test func t40DirectRejectsUnavailableOrAmbiguousRoutes() throws {
    let unauthorized = DirectHiddenFixture()
    unauthorized.isAuthorized = false
    #expect(try unauthorized.run().0 == .failed)
    #expect(unauthorized.sinkIDs.isEmpty)

    let disconnected = DirectHiddenFixture()
    disconnected.peerConnected = false
    #expect(try disconnected.run().0 == .failed)
    #expect(disconnected.sinkIDs.isEmpty)

    let ambiguous = DirectHiddenFixture()
    ambiguous.targetOutputID = ambiguous.peerOutputID
    #expect(try ambiguous.run().0 == .failed)
    #expect(ambiguous.sinkIDs.isEmpty)

    let busy = DirectHiddenFixture()
    busy.targetIdle = false
    #expect(try busy.run().0 == .failed)
    #expect(busy.sinkIDs.isEmpty)

    let physicalHidden = DirectHiddenFixture()
    physicalHidden.profile = .media
    #expect(try physicalHidden.run().0 == .failed)
    #expect(physicalHidden.sinkIDs.isEmpty)
}

@Test func t40DirectRejectsIdentityAndDefaultDrift() throws {
    let beforeBind = DirectHiddenFixture()
    beforeBind.onSample = { fixture in
        if fixture.samples == 2 { fixture.targetOutputID = 99 }
    }
    #expect(try beforeBind.run().0 == .failed)
    #expect(beforeBind.sinkIDs.isEmpty)

    let afterBind = DirectHiddenFixture()
    afterBind.onBind = { $0.targetOutputID = 99 }
    #expect(try afterBind.run().0 == .failed)
    #expect(afterBind.disposals == 1)

    let during = DirectHiddenFixture()
    during.onPump = { $0.peerInputID = 99 }
    #expect(try during.run().0 == .failed)
    #expect(during.stops == 1 && during.disposals == 1)

    let defaults = DirectHiddenFixture()
    defaults.onPump = { $0.defaults = AudioDefaults(input: 11, output: 12, systemOutput: 12) }
    #expect(try defaults.run().0 == .failed)
    #expect(defaults.stops == 1 && defaults.disposals == 1)

    let lost = DirectHiddenFixture()
    lost.onPump = { $0.peerConnected = false }
    #expect(try lost.run().0 == .failed)
    #expect(lost.stops == 1 && lost.disposals == 1)
}

@Test func t40DirectRejectsFormatAndCounterChanges() throws {
    let format = DirectHiddenFixture()
    format.onPump = { $0.format = DirectOutputFormat(rate: 44_100, channels: 2) }
    #expect(try format.run().0 == .failed)
    #expect(format.stops == 1 && format.disposals == 1)

    let readback = DirectHiddenFixture()
    readback.snapshotChannels = 1
    #expect(try readback.run().0 == .failed)
    #expect(readback.disposals == 1)

    let counters = DirectHiddenFixture()
    counters.onStart = { fixture in
        fixture.callbacks = 10
        fixture.frames = 4_800
    }
    counters.onPump = { fixture in
        fixture.callbacks = 1
        fixture.frames = 480
    }
    #expect(try counters.run().0 == .failed)
    #expect(counters.stops == 1 && counters.disposals == 1)
}

@Test func t40DirectRejectsNonzeroPreStartCounters() throws {
    let fixture = DirectHiddenFixture()
    fixture.callbacks = 1
    fixture.frames = 480
    #expect(try fixture.run().0 == .failed)
    #expect(fixture.starts == 0 && fixture.stops == 0 && fixture.disposals == 1)
}

@Test func t40DirectReportsSinkFailuresAndReleasesResources() throws {
    for fault in ["binding", "readback", "initialization", "start", "snapshot", "stop", "dispose"] {
        let fixture = DirectHiddenFixture()
        fixture.fault = fault
        fixture.onPump = { fixture in
            fixture.state = .visible
            fixture.profile = .media
        }
        #expect(try fixture.run().0 == .failed)
        #expect(fixture.events.contains { $0.0 == "failure" && $0.1.contains(fault) && $0.1.contains("-50") })
        if ["binding", "readback", "initialization"].contains(fault) {
            #expect(fixture.starts == 0 && fixture.stops == 0 && fixture.disposals == 0)
            #expect(!fixture.events.contains { $0.0 == "readback" || $0.0 == "initialization" })
        } else {
            #expect(fixture.disposals == 1)
        }
        if fixture.starts > 0 { #expect(fixture.stops == 1) }
    }
}

@Test func t40DirectHiddenPhysicalDuringOutputRemainsPending() throws {
    let fixture = DirectHiddenFixture()
    fixture.onStart = { fixture in
        fixture.state = .hidden
        fixture.profile = .media
    }
    fixture.onPump = { fixture in
        if fixture.running {
            fixture.callbacks += 1
            fixture.frames += 480
        }
    }
    #expect(try fixture.run().0 == .pending)
    #expect(fixture.starts == 1 && fixture.stops == 1 && fixture.disposals == 1)
    #expect(!fixture.running)
    #expect(fixture.events.contains { $0.0 == "cleanup" })
    #expect(fixture.events.contains {
        $0.0 == "routes" && $0.1.contains("hidden, hidden") && $0.1.contains("A profile: media")
    })
    let disposeTime = try #require(fixture.disposeTime)
    #expect(fixture.time - disposeTime >= 0.5)
}

@Test func t40DirectCleanupRequiresStabilityAfterSampleGap() throws {
    let fixture = DirectHiddenFixture()
    var jumped = false
    var postGapSamples: [TimeInterval] = []
    fixture.onPump = { fixture in
        if fixture.running {
            fixture.callbacks += 1
            fixture.frames += 480
            fixture.state = .visible
            fixture.profile = .media
        } else if fixture.disposeTime != nil && !jumped {
            fixture.time += 0.6
            jumped = true
        }
    }
    fixture.onSample = { fixture in
        if jumped && fixture.disposeTime != nil {
            postGapSamples.append(fixture.time)
        }
    }
    #expect(try fixture.run().0 == .passed)
    #expect(fixture.stops == 1 && fixture.disposals == 1)
    let first = try #require(postGapSamples.first)
    let last = try #require(postGapSamples.last)
    #expect(last - first >= 0.5)
    #expect(fixture.events.contains { $0.0 == "cleanup" })
}

@Test func t40DirectStalledOutputDoesNotProvePlayback() throws {
    let fixture = DirectHiddenFixture()
    #expect(try fixture.run().0 == .pending)
    #expect(fixture.events.contains { $0.0 == "outputProgress" && $0.1 == "Output callbacks: 0; frames: 0." })
    #expect(fixture.stops == 1 && fixture.disposals == 1)
    #expect(fixture.time <= 10)
}

@Test func t40DirectCancellationAndDeadlineReleaseOutput() throws {
    let cancelled = DirectHiddenFixture()
    cancelled.onPump = { $0.isCancelled = true }
    #expect(try cancelled.run().0 == .cancelled)
    #expect(cancelled.stops == 1 && cancelled.disposals == 1)

    let timeout = DirectHiddenFixture()
    #expect(try timeout.run(deadline: 0.2).0 == .timedOut)
    #expect(timeout.stops == 1 && timeout.disposals == 1)

    let late = DirectHiddenFixture()
    late.onEvent = { fixture, kind, _ in
        if kind == "cleanup" { fixture.isCancelled = true }
    }
    late.onPump = { fixture in
        if fixture.running { fixture.state = .visible; fixture.profile = .media }
    }
    #expect(try late.run().0 == .cancelled)
    #expect(late.stops == 1 && late.disposals == 1)
}

@Test func t40DirectEventFailureStillReleasesOutput() throws {
    let fixture = DirectHiddenFixture()
    fixture.onEvent = { _, kind, _ in
        if kind == "outputStart" { throw DirectHiddenFixture.Fault.injected }
    }
    #expect(throws: DirectHiddenFixture.Fault.self) { try fixture.run() }
    #expect(fixture.starts == 1 && fixture.stops == 1 && fixture.disposals == 1)
}

@Test func t40DirectEventsDoNotExposeIdentityOrErrorText() throws {
    let fixture = DirectHiddenFixture()
    fixture.fault = "route"
    #expect(try fixture.run().0 == .failed)
    let evidence = fixture.events.map { $0.0 + " " + $0.1 }.joined(separator: " ")
    #expect(!evidence.contains("11-22-33-44-55-66"))
    #expect(!evidence.contains("AA-BB-CC-DD-EE-FF"))
    #expect(!evidence.contains("injected"))
    #expect(!evidence.contains("99"))
}
