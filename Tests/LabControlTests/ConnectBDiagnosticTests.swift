import Foundation
import Testing

@testable import LabControl

@Test func t40ConnectBCallbackStateReconcilesSubmissionAndLateCallbacks() {
    let synchronous = ConnectBCallbackState()
    synchronous.complete(matches: true, status: 0)
    #expect(synchronous.state == .waiting)
    synchronous.submit(0)
    #expect(synchronous.state == .success)
    synchronous.complete(matches: true, status: 0)
    #expect(synchronous.state == .invalid)

    let wrong = ConnectBCallbackState()
    wrong.submit(0)
    wrong.complete(matches: false, status: 0)
    #expect(wrong.state == .invalid)

    let rejected = ConnectBCallbackState()
    rejected.complete(matches: true, status: 0)
    rejected.submit(-1)
    #expect(rejected.state == .failure(-1))
    rejected.complete(matches: true, status: 0)
    #expect(rejected.state == .failure(-1))

    let late = ConnectBCallbackState()
    late.submit(0)
    #expect(late.state == .waiting)
    late.complete(matches: true, status: -2)
    #expect(late.state == .failure(-2))
}

@Test func t40ConnectBObservationReasonsAndTiming() throws {
    let callback = ConnectBFixture()
    callback.callbackAt = 11
    #expect(try callback.run().reason == .missingCallback)

    let baseband = ConnectBFixture()
    baseband.connectedOverride = { _ in false }
    #expect(try baseband.run().reason == .missingBaseband)

    let audio = ConnectBFixture()
    audio.outputAt = 11
    #expect(try audio.run().reason == .missingAudio)

    let pump = ConnectBFixture()
    pump.pumpOverride = { _ in 11 }
    #expect(try pump.run().outcome != .passed)

    let gap = ConnectBFixture()
    gap.pumpOverride = { _ in 0.3 }
    #expect(try gap.run().reason == .instability)

    let deadline = ConnectBFixture()
    #expect(try deadline.run(deadline: 2).reason == .deadline)

    let cancelled = ConnectBFixture()
    cancelled.cancelledAt = 2
    #expect(try cancelled.run().outcome == .cancelled)

    let drift = ConnectBFixture()
    let originalDefaults = drift.defaults
    drift.defaultsOverride = { time in
        time < 9 ? originalDefaults : AudioDefaults(input: 2, output: 9, systemOutput: 3)
    }
    #expect(try drift.run().reason == .defaultsChanged)
    #expect(drift.events.contains { $0.contains("output=true") })
}

@Test func t40ConnectBRejectsInvalidAndReplacingPartialRoutes() throws {
    let invalid = ConnectBFixture()
    invalid.routeOverride = { _, routes in
        routes.enumerated().map { index, route in
            index == 0
                ? Endpoint(
                    uid: route.uid, deviceID: 1, name: route.name, transport: route.transport,
                    inputChannels: route.inputChannels, outputChannels: route.outputChannels) : route
        }
    }
    #expect(try invalid.run().outcome == .pending)
    #expect(invalid.requests == 0)

    let replacing = ConnectBFixture()
    replacing.outputAt = 5
    let replacingInput = replacing.selection.participantB.inputUID
    replacing.routeOverride = { time, routes in
        routes.map { route in
            guard route.uid == replacingInput, time >= 2 else { return route }
            return Endpoint(
                uid: route.uid, deviceID: 20, name: route.name, transport: route.transport,
                inputChannels: route.inputChannels, outputChannels: route.outputChannels)
        }
    }
    #expect(try replacing.run().reason == .instability)
}

@Test func t40ConnectBRejectsBusyAndMalformedPartialRoutes() throws {
    let busy = ConnectBFixture()
    busy.outputAt = 5
    let busyInput = busy.selection.participantB.inputUID
    busy.idleOverride = { $0.uid != busyInput }
    #expect(try busy.run().reason == .instability)

    let wrongDirection = ConnectBFixture()
    wrongDirection.outputAt = 5
    let wrongInput = wrongDirection.selection.participantB.inputUID
    wrongDirection.routeOverride = { _, routes in
        routes.map { route in
            guard route.uid == wrongInput else { return route }
            return Endpoint(
                uid: route.uid, deviceID: route.deviceID, name: route.name, transport: route.transport,
                inputChannels: 0, outputChannels: 2)
        }
    }
    #expect(try wrongDirection.run().reason == .instability)

    let duplicate = ConnectBFixture()
    duplicate.outputAt = 5
    let duplicateInput = duplicate.selection.participantB.inputUID
    duplicate.routeOverride = { _, routes in
        guard let input = routes.first(where: { $0.uid == duplicateInput }) else {
            return routes
        }
        return routes + [input]
    }
    #expect(try duplicate.run().reason == .instability)
}

@Test func t40ConnectBPropagatesObservationEventErrors() {
    struct EventError: Error {}
    let fixture = ConnectBFixture()
    fixture.eventOverride = { kind, _ in
        if kind == "defaults" { throw EventError() }
    }
    #expect(throws: EventError.self) { try fixture.run() }
}

@Test func t40ConnectBRejectsSharedDeviceAndUnreadyLink() throws {
    let shared = ConnectBFixture()
    let sharedInput = shared.selection.participantB.inputUID
    shared.routeOverride = { _, routes in
        routes.map { route in
            guard route.uid == sharedInput else { return route }
            return Endpoint(
                uid: route.uid, deviceID: 2, name: route.name, transport: route.transport,
                inputChannels: route.inputChannels, outputChannels: route.outputChannels)
        }
    }
    #expect(try shared.run().reason == .instability)

    let notReady = ConnectBFixture()
    notReady.readyOverride = { false }
    #expect(try notReady.run().outcome == .pending)
    #expect(notReady.requests == 0)
}

@Test func t40ConnectBRehearsalUsesDelayedPublication() throws {
    let rehearsal = try ConnectBRehearsal.run()
    #expect(rehearsal.synthetic && rehearsal.matchedExpectation)
    #expect(rehearsal.scenario == "connect-b" && rehearsal.requests == 1 && rehearsal.outcome == .passed)
    #expect(rehearsal.events.contains { $0.contains("bInput=true bOutput=false") })
    #expect(rehearsal.events.contains { $0.contains("bInput=true bOutput=true") })
    #expect(rehearsal.events.contains { $0.hasPrefix("submission:") })
    #expect(rehearsal.events.contains { $0.hasPrefix("callback:") })
}

@Test func t40ConnectBPreconditionsPreventSubmission() throws {
    let unauthorized = ConnectBFixture()
    unauthorized.authorized = false
    #expect(try unauthorized.run().outcome == .pending)
    #expect(unauthorized.requests == 0)
    let unpaired = ConnectBFixture()
    unpaired.paired = false
    #expect(try unpaired.run().outcome == .pending)
    #expect(unpaired.requests == 0)
    let busy = ConnectBFixture()
    busy.idleOverride = { _ in false }
    #expect(try busy.run().outcome == .pending)
    #expect(busy.requests == 0)
    let duplicate = ConnectBFixture()
    duplicate.routeOverride = { _, routes in routes + [routes[0]] }
    #expect(try duplicate.run().outcome == .pending)
    #expect(duplicate.requests == 0)
    let missing = ConnectBFixture()
    missing.routeOverride = { _, routes in Array(routes.dropFirst()) }
    #expect(try missing.run().outcome == .pending)
    #expect(missing.requests == 0)
}

@Test func t40ConnectBSubmissionAndCallbackFailures() throws {
    let rejected = ConnectBFixture()
    rejected.submission = -1
    #expect(try rejected.run().outcome == .failed)
    #expect(rejected.requests == 1)
    let failed = ConnectBFixture()
    failed.callback = .failure(-2)
    #expect(try failed.run().outcome == .failed)
    let invalid = ConnectBFixture()
    invalid.callback = .invalid
    #expect(try invalid.run().outcome == .failed)
    let late = ConnectBFixture()
    late.callbackAt = 11
    #expect(try late.run().outcome == .timedOut)
    let synchronous = ConnectBFixture()
    synchronous.callbackAt = 0
    #expect(try synchronous.run().outcome == .passed)
    #expect(synchronous.requests == 1)
}

@Test func t40ConnectBStopsOnDriftAndBounds() throws {
    let drift = ConnectBFixture()
    let originalDefaults = drift.defaults
    drift.defaultsOverride = { time in
        time < 2 ? originalDefaults : AudioDefaults(input: 9, output: 2, systemOutput: 2)
    }
    #expect(try drift.run().outcome == .failed)
    #expect(drift.events.contains { $0.contains("input=true") })
    let lost = ConnectBFixture()
    lost.routeOverride = { time, routes in time < 2 ? routes : Array(routes.dropFirst()) }
    #expect(try lost.run().outcome == .failed)
    let cancelled = ConnectBFixture()
    cancelled.cancelledAt = 0.3
    #expect(try cancelled.run().outcome == .cancelled)
    let deadline = ConnectBFixture()
    #expect(try deadline.run(deadline: 0.3).outcome == .timedOut)
    let missingB = ConnectBFixture()
    missingB.outputAt = 20
    #expect(try missingB.run().outcome == .timedOut)
}
