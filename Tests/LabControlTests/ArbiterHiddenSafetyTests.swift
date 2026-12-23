import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func t40ArbiterHiddenRejectsUnsafePreconditions() throws {
    let hidden = ArbiterFixture.hidden
    let visible = ArbiterFixture.visible
    let invalid: [RouteSnapshot] = [
        ArbiterFixture.ready,
        .init(aInput: hidden, aOutput: visible(12, true), bInput: visible(21, true), bOutput: visible(22, true),
              aProfile: .unknown, bProfile: .voice, bIsDefaultOutput: true),
        .init(aInput: .init(state: .unknown), aOutput: hidden, bInput: visible(21, true), bOutput: visible(22, true),
              aProfile: .unknown, bProfile: .voice, bIsDefaultOutput: true),
        .init(aInput: hidden, aOutput: hidden, bInput: visible(0, true), bOutput: visible(22, true),
              aProfile: .unknown, bProfile: .voice, bIsDefaultOutput: true),
        .init(aInput: hidden, aOutput: hidden, bInput: visible(22, true), bOutput: visible(22, true),
              aProfile: .unknown, bProfile: .voice, bIsDefaultOutput: true),
        .init(aInput: hidden, aOutput: hidden, bInput: visible(21, false), bOutput: visible(22, true),
              aProfile: .unknown, bProfile: .voice, bIsDefaultOutput: true),
        .init(aInput: hidden, aOutput: hidden, bInput: visible(21, true), bOutput: visible(22, true),
              aProfile: .unknown, bProfile: .unknown, bIsDefaultOutput: true)
    ]
    for routes in invalid {
        let fixture = try hiddenFixture()
        fixture.initial = routes
        #expect(try fixture.run(mode: .hiddenRecovery).0 == .pending)
        #expect(fixture.submitted == 0 && fixture.left == 0 && fixture.captures == 0 && fixture.sinkIDs.isEmpty)
    }
    for missingAuthorization in [false, true] {
        let fixture = try hiddenFixture()
        fixture.isAuthorized = !missingAuthorization
        fixture.isConnected = missingAuthorization
        #expect(try fixture.run(mode: .hiddenRecovery).0 == .pending)
        #expect(fixture.submitted == 0 && fixture.left == 0 && fixture.sinkIDs.isEmpty)
    }
}

@Test func t40ArbiterHiddenRejectsUnsafeReturnedRoutes() throws {
    let bad: [RouteSnapshot] = [
        hiddenRoutes(aInput: .init(state: .unknown)),
        hiddenRoutes(aInput: ArbiterFixture.visible(0)),
        hiddenRoutes(aInput: ArbiterFixture.visible(21)),
        hiddenRoutes(aInput: ArbiterFixture.visible(11, idle: false)),
        hiddenRoutes(bInput: ArbiterFixture.visible(31)),
        hiddenRoutes(bOutput: ArbiterFixture.visible(22, idle: false))
    ]
    for routes in bad {
        let fixture = try hiddenFixture()
        fixture.returned = routes
        #expect(try fixture.run(mode: .hiddenRecovery).0 == .failed)
        expectHiddenReleased(fixture)
        #expect(fixture.sinkIDs.isEmpty)
    }
}

@Test func t40ArbiterHiddenPinsPartialPublication() throws {
    for rehidden in [false, true] {
        let fixture = try hiddenFixture()
        fixture.returned = .init(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.hidden,
                                 bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
                                 aProfile: .unknown, bProfile: .voice, bIsDefaultOutput: true)
        fixture.onPump = { fixture in
            if fixture.time >= 0.4 {
                fixture.returned = rehidden ? ArbiterFixture.hiddenA
                    : hiddenRoutes(aInput: ArbiterFixture.visible(31))
            }
        }
        #expect(try fixture.run(mode: .hiddenRecovery).0 == .failed)
        expectHiddenReleased(fixture)
        #expect(fixture.sinkIDs.isEmpty)
    }
}

@Test func t40ArbiterHiddenRejectsLostAccessAndUnrelatedDefaults() throws {
    for fault in ["authorization", "link", "defaults", "read"] {
        let fixture = try hiddenFixture()
        fixture.onPump = { fixture in
            if fixture.time >= 0.1 {
                if fault == "authorization" { fixture.isAuthorized = false }
                if fault == "link" { fixture.isConnected = false }
                if fault == "defaults" {
                    fixture.defaultsAfter = .init(input: 999, output: 22, systemOutput: 22)
                    fixture.defaultsAt = 0
                }
                if fault == "read" { fixture.defaultsError = true }
            }
        }
        #expect(try fixture.run(mode: .hiddenRecovery).0 == .failed)
        expectHiddenReleased(fixture)
        #expect(fixture.sinkIDs.isEmpty)
    }
}

@Test func t40ArbiterHiddenCancellationAndDeadlines() throws {
    let cancelled = try hiddenFixture()
    cancelled.isCancelled = true
    #expect(try cancelled.run(mode: .hiddenRecovery).0 == .cancelled)
    #expect(cancelled.submitted == 0 && cancelled.left == 0)
    let expired = try hiddenFixture()
    #expect(try expired.run(mode: .hiddenRecovery, deadline: 0).0 == .timedOut)
    #expect(expired.submitted == 0 && expired.left == 0)
    let slowPreflight = try hiddenFixture()
    slowPreflight.onSample = { $0.time += 0.2 }
    #expect(try slowPreflight.run(mode: .hiddenRecovery, deadline: 0.1).0 == .timedOut)
    #expect(slowPreflight.submitted == 0 && slowPreflight.left == 0)
    for cancel in [false, true] {
        let fixture = try hiddenFixture()
        fixture.returnAt = .infinity
        fixture.onPump = { if cancel { $0.isCancelled = true } }
        #expect(try fixture.run(mode: .hiddenRecovery, deadline: 0.3).0 == (cancel ? .cancelled : .timedOut))
        expectHiddenReleased(fixture)
    }
    let slowRead = try hiddenFixture()
    slowRead.onDefaults = { if $0.submitted > 0 { $0.time += 1 } }
    #expect(try slowRead.run(mode: .hiddenRecovery, deadline: 0.5).0 == .timedOut)
    expectHiddenReleased(slowRead)
}

@Test func t40ArbiterHiddenPublicationBetweenReadsWaitsForCompletion() throws {
    for pairB in [false, true] {
        let fixture = try hiddenFixture(pairB)
        fixture.returnAt = 0
        fixture.callbackAt = 0.4
        fixture.returned = fixture.initial
        var postBeginSamples = 0
        fixture.onSample = { fixture in
            if fixture.submitted > 0 {
                postBeginSamples += 1
                if postBeginSamples == 2 { fixture.returned = hiddenRoutes(pairB: pairB) }
            }
        }
        #expect(try fixture.run(mode: .hiddenRecovery).0 == .passed)
        expectHiddenReleased(fixture)
        #expect(fixture.sinkIDs.isEmpty && fixture.time >= 0.899_999)
        #expect(fixture.events.filter { $0.0 == "completion" }.count == 1)
    }
}

@Test func t40ArbiterHiddenStopsDuringSinkCreation() throws {
    for cancel in [false, true] {
        let fixture = try hiddenFixture()
        fixture.returned = hiddenRoutes(virtual: true)
        fixture.onSinkCreate = {
            if cancel {
                $0.isCancelled = true
            } else {
                $0.time = 1
            }
        }
        #expect(try fixture.run(mode: .hiddenRecovery, deadline: 0.5).0 == (cancel ? .cancelled : .timedOut))
        expectHiddenReleased(fixture)
        #expect(fixture.sinkIDs == [12] && fixture.sinkStarts == 0 && fixture.sinkReleases == 1)
    }
}

@Test func t40ArbiterHiddenProbeFailuresReleaseAndLeave() throws {
    for fault in ["create", "start", "snapshot", "stop"] {
        let fixture = try hiddenFixture()
        fixture.returned = hiddenRoutes(virtual: true)
        fixture.sinkFault = fault
        #expect(try fixture.run(mode: .hiddenRecovery).0 == .failed)
        expectHiddenReleased(fixture)
        #expect(fixture.sinkIDs == [12])
        if fault != "create" { #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1) }
    }
    let cancelled = try hiddenFixture()
    cancelled.returned = hiddenRoutes(virtual: true)
    cancelled.onSinkStart = { $0.isCancelled = true }
    #expect(try cancelled.run(mode: .hiddenRecovery).0 == .cancelled)
    expectHiddenReleased(cancelled)
    #expect(cancelled.sinkStops == 1 && cancelled.sinkReleases == 1)
    let eventError = try hiddenFixture()
    eventError.returned = hiddenRoutes(virtual: true)
    eventError.onEvent = { kind, _ in if kind == "outputStart" { throw ArbiterFixture.Fault.injected } }
    #expect(throws: ArbiterFixture.Fault.self) { try eventError.run(mode: .hiddenRecovery) }
    expectHiddenReleased(eventError)
    #expect(eventError.sinkStops == 1 && eventError.sinkReleases == 1)
}

@Test func t40ArbiterHiddenCompletionArrivingDuringLeaveIsNotTimely() throws {
    let fixture = try hiddenFixture()
    fixture.callbackAt = nil
    fixture.returnAt = .infinity
    var injected = false
    fixture.onEvent = { [weak fixture] kind, _ in
        if kind == "leave", let fixture {
            injected = true
            fixture.callback?(true, false)
        }
    }

    let (outcome, summary) = try fixture.run(mode: .hiddenRecovery)
    #expect(injected && outcome == .pending)
    #expect(summary.lowercased().contains("completion"))
    expectHiddenReleased(fixture)
    #expect(fixture.sinkIDs.isEmpty)
    #expect(!fixture.events.contains { $0.0 == "completion" })
    #expect(fixture.events.last?.0 == "leave")
}

@Test func t40ArbiterHiddenDuplicateCompletionDuringFinalizationInvalidatesPass() throws {
    for event in ["cleanup", "leave"] {
        let fixture = try hiddenFixture()
        var injected = false
        fixture.onEvent = { [weak fixture] kind, _ in
            if kind == event, let fixture {
                injected = true
                fixture.callback?(true, false)
            }
        }

        #expect(try fixture.run(mode: .hiddenRecovery).0 == .failed)
        #expect(injected)
        expectHiddenReleased(fixture)
        #expect(fixture.sinkIDs.isEmpty)
        #expect(fixture.events.filter { $0.0 == "completion" }.count == 1)
        #expect(fixture.events.last?.0 == "leave")
    }
}

@Test func t40ArbiterHiddenVirtualOutputNearLocalDeadlineRemainsPending() throws {
    let fixture = try hiddenFixture()
    fixture.returnAt = 9.8
    fixture.returned = hiddenRoutes(virtual: true)

    let (outcome, summary) = try fixture.run(mode: .hiddenRecovery)
    #expect(outcome == .pending)
    expectHiddenReleased(fixture)
    #expect(fixture.sinkIDs == [12] && fixture.sinkStarts == 1)
    #expect(fixture.sinkStops == 1 && fixture.sinkReleases == 1)
    #expect((fixture.sinkStartTime ?? 0) >= 9.8 && fixture.time <= 10.000_001)
    #expect(summary.components(separatedBy: "Reconnect the headset in Bluetooth settings.").count == 2)
    #expect(fixture.events.last?.0 == "leave")
}

@Test func t40ArbiterHiddenRevalidatesStableDefaults() throws {
    let fixture = try hiddenFixture()
    fixture.onPump = { fixture in
        if fixture.time >= 0.4 && fixture.time < 0.6 {
            fixture.defaultsAfter = .init(input: 11, output: 12, systemOutput: 12)
        } else if fixture.time >= 0.6 {
            fixture.defaultsAfter = fixture.defaultsBefore
        }
    }
    #expect(try fixture.run(mode: .hiddenRecovery).0 == .passed)
    expectHiddenReleased(fixture)
    #expect(fixture.time >= 1.1)
    #expect(fixture.events.contains { $0.0 == "cleanup" })
}
