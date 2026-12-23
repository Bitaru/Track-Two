import CoreAudio
import Foundation
import Testing
@testable import LabControl

private let aacpSelection = Selection(
    schemaVersion: 1,
    participantA: .init(inputUID: "AA-BB-CC-DD-EE-01:input", outputUID: "AA-BB-CC-DD-EE-01:output"),
    participantB: .init(inputUID: "AA-BB-CC-DD-EE-02:input", outputUID: "AA-BB-CC-DD-EE-02:output")
)

private enum EventFailure: Error { case failed }

private final class AACPFixture {
    var time: TimeInterval = 0
    var permission = true
    var started = false
    var starts = 0
    var closes = 0
    var closeAt: TimeInterval = 0
    var closeAdvance: TimeInterval = 0
    var cancelledAt: TimeInterval = .infinity
    var openAt: TimeInterval = 0.2
    var stateOverride: ((TimeInterval) -> AACPLinkState)?
    var routesOverride: ((TimeInterval, Bool) -> [Endpoint])?
    var defaultsOverride: ((TimeInterval) -> AudioDefaults)?
    var busy = false
    var events: [String] = []
    var failEvent = false
    var mode: AACPStart = .disconnected
    var submittedMode: AACPStart?
    var routeReads = 0
    var idleOverride: ((Endpoint) -> Bool)?
    var replacementA = false
    let defaults = AudioDefaults(input: 1, output: 2, systemOutput: 3)

    func devices(_ includeA: Bool) -> [Endpoint] {
        func device(_ uid: String, _ id: UInt32, _ input: Bool) -> Endpoint {
            Endpoint(uid: uid, deviceID: id, name: "redacted", transport: kAudioDeviceTransportTypeBluetooth,
                     inputChannels: input ? 1 : 0, outputChannels: input ? 0 : 2)
        }
        let participantB = [device(aacpSelection.participantB.inputUID, 3, true),
                            device(aacpSelection.participantB.outputUID, 4, false)]
        if !includeA { return participantB }
        return participantB + [device(aacpSelection.participantA.inputUID, replacementA ? 9 : 1, true),
                               device(aacpSelection.participantA.outputUID, 2, false)]
    }

    func run(deadline: TimeInterval = 20) throws -> (RunOutcome, String) {
        let environment = AACPEnvironment(
            now: { self.time }, pump: { self.time += $0 }, authorized: { self.permission },
            routes: {
                self.routeReads += 1
                return self.routesOverride?(self.time, self.started)
                    ?? self.devices(self.started || self.mode == .connected)
            },
            defaults: { self.defaultsOverride?(self.time) ?? self.defaults },
            idle: { self.idleOverride?($0) ?? !self.busy },
            start: { _, mode in self.started = true; self.starts += 1; self.submittedMode = mode; return nil },
            state: {
                if self.closes > 0 && self.time >= self.closeAt { return .closed }
                return self.stateOverride?(self.time) ?? (self.time >= self.openAt ? .open : .waiting)
            },
            close: { self.closes += 1; self.time += self.closeAdvance; return self.time >= self.closeAt }
        )
        return try AACPDiagnostic.run(selection: aacpSelection, start: mode, deadline: deadline,
                                      cancelled: { self.time >= self.cancelledAt },
                                      event: { _, message in
                                          self.events.append(message)
                                          if self.failEvent && message.contains("Requesting channel cleanup") {
                                              throw EventFailure.failed
                                          }
                                      },
                                      environment: environment)
    }
}

@Test func connectedDiagnosticHoldsAfterCallback() throws {
    let fixture = AACPFixture()
    fixture.mode = .connected
    fixture.openAt = 4
    let result = try fixture.run()
    #expect(result.0 == .passed)
    #expect(fixture.time >= 14)
    #expect(fixture.starts == 1)
    #expect(fixture.submittedMode == .connected)
}

@Test func connectedDiagnosticRequiresBothIdleRoutesBeforeSubmission() throws {
    let missing = AACPFixture()
    missing.mode = .connected
    missing.routesOverride = { [unowned missing] _, _ in missing.devices(false) }
    #expect(try missing.run().0 == .pending)
    #expect(missing.starts == 0)

    let busy = AACPFixture()
    busy.mode = .connected
    busy.idleOverride = { $0.uid != aacpSelection.participantA.inputUID }
    #expect(try busy.run().0 == .pending)
    #expect(busy.starts == 0)

    let replaced = AACPFixture()
    replaced.mode = .connected
    replaced.routesOverride = { [unowned replaced] _, _ in
        replaced.replacementA = replaced.routeReads > 1
        return replaced.devices(true)
    }
    #expect(try replaced.run().0 == .pending)
    #expect(replaced.starts == 0)

    let disappeared = AACPFixture()
    disappeared.mode = .connected
    disappeared.routesOverride = { [unowned disappeared] _, _ in
        disappeared.devices(disappeared.routeReads == 1)
    }
    #expect(try disappeared.run().0 == .pending)
    #expect(disappeared.starts == 0)

    let becameBusy = AACPFixture()
    becameBusy.mode = .connected
    becameBusy.idleOverride = { [unowned becameBusy] endpoint in
        endpoint.uid != aacpSelection.participantA.inputUID || becameBusy.routeReads == 1
    }
    #expect(try becameBusy.run().0 == .pending)
    #expect(becameBusy.starts == 0)
}

@Test func connectedDiagnosticDetectsOpeningAndHoldDrift() throws {
    let opening = AACPFixture()
    opening.mode = .connected
    opening.openAt = 4
    opening.routesOverride = { [unowned opening] time, _ in opening.devices(time < 1) }
    let openingResult = try opening.run()
    #expect(openingResult.0 != .passed)
    #expect(openingResult.1.contains("Participant A"))
    #expect(opening.starts == 1)

    let hold = AACPFixture()
    hold.mode = .connected
    hold.routesOverride = { [unowned hold] time, _ in
        hold.replacementA = time >= 2
        return hold.devices(true)
    }
    let holdResult = try hold.run()
    #expect(holdResult.0 != .passed)
    #expect(holdResult.1.contains("Participant A"))
    #expect(hold.starts == 1)
}

@Test func connectedCleanupDetectsTransientRouteLoss() throws {
    let fixture = AACPFixture()
    fixture.mode = .connected
    fixture.closeAt = 10.7
    fixture.routesOverride = { [unowned fixture] time, _ in
        fixture.devices(fixture.closes == 0 || time >= 10.6)
    }
    let result = try fixture.run()
    #expect(result.0 == .pending)
    #expect(result.1.contains("Participant A routes are absent"))
    #expect(fixture.starts == 1)
}

@Test func connectedFailedOpenPostchecksRoutesIndependently() throws {
    let fixture = AACPFixture()
    fixture.mode = .connected
    fixture.stateOverride = { _ in .failed(-1) }
    let result = try fixture.run()
    #expect(result.0 == .failed)
    #expect(result.1.contains("code -1"))
    #expect(result.1.contains("route postcheck confirmed"))
    #expect(fixture.starts == 1)
    #expect(fixture.closes > 0)

    let lost = AACPFixture()
    lost.mode = .connected
    lost.stateOverride = { _ in .failed(-1) }
    lost.routesOverride = { [unowned lost] _, _ in lost.devices(lost.closes == 0) }
    let lostResult = try lost.run()
    #expect(lostResult.0 == .pending)
    #expect(lostResult.1.contains("Participant A routes are absent"))
    #expect(!lostResult.1.contains(".."))
    #expect(lost.starts == 1)
}

@Test func aacpValidatesSavedIdentities() throws {
    try AACPDiagnostic.validate(aacpSelection)
    let bad = Selection(schemaVersion: 1, participantA: aacpSelection.participantA,
                        participantB: aacpSelection.participantA)
    #expect(throws: RunContractError.invalidIdentity) { try AACPDiagnostic.validate(bad) }
    let unsuffixed = Selection(schemaVersion: 1, participantA: .init(inputUID: "AA", outputUID: "AA"),
                               participantB: aacpSelection.participantB)
    #expect(throws: RunContractError.invalidIdentity) { try AACPDiagnostic.validate(unsuffixed) }
}

@Test func aacpSuccessAndHeartbeats() throws {
    let fixture = AACPFixture()
    fixture.closeAt = 10.5
    let result = try fixture.run()
    #expect(result.0 == .passed)
    #expect(fixture.starts == 1)
    #expect(fixture.closes > 1)
    #expect(fixture.events.count >= 10)
    #expect(!result.1.contains("AA-BB"))
}

@Test func aacpPreflightDoesNotRequest() throws {
    let noPermission = AACPFixture()
    noPermission.permission = false
    #expect(try noPermission.run().0 == .pending)
    #expect(noPermission.starts == 0)
    let missing = AACPFixture()
    missing.routesOverride = { _, _ in [] }
    #expect(try missing.run().0 == .pending)
    #expect(missing.starts == 0)
    let busy = AACPFixture()
    busy.busy = true
    #expect(try busy.run().0 == .pending)
    #expect(busy.starts == 0)
    let connected = AACPFixture()
    connected.routesOverride = { [unowned connected] _, _ in connected.devices(true) }
    #expect(try connected.run().0 == .pending)
    #expect(connected.starts == 0)
}

@Test func aacpOpeningFailureAndTimeout() throws {
    let failure = AACPFixture()
    failure.stateOverride = { _ in .failed(-1) }
    let failureResult = try failure.run()
    #expect(failureResult.0 == .pending)
    #expect(failureResult.1.contains("code -1"))
    #expect(failure.closes > 0)
    let ambiguous = AACPFixture()
    ambiguous.stateOverride = { _ in .ambiguous }
    ambiguous.closeAt = .infinity
    #expect(try ambiguous.run().0 == .pending)
    #expect(ambiguous.closes > 0)
    let absent = AACPFixture()
    absent.openAt = .infinity
    #expect(try absent.run().0 == .timedOut)
    let delayed = AACPFixture()
    delayed.openAt = 4
    #expect(try delayed.run().0 == .passed)
}

@Test func aacpStopsOnDriftLossCancellationAndDeadline() throws {
    let drift = AACPFixture()
    drift.defaultsOverride = { [unowned drift] time in
        time < 2 ? drift.defaults : AudioDefaults(input: 7, output: 2, systemOutput: 3)
    }
    #expect(try drift.run().0 == .pending) // The fresh postcheck also detects the drift.
    let loss = AACPFixture()
    loss.routesOverride = { [unowned loss] time, started in time < 2 ? loss.devices(started) : [] }
    #expect(try loss.run().0 == .pending)
    let cancelled = AACPFixture()
    cancelled.cancelledAt = 2
    #expect(try cancelled.run().0 == .cancelled)
    #expect(cancelled.closes > 0)
    let deadline = AACPFixture()
    #expect(try deadline.run(deadline: 3).0 == .timedOut)
    #expect(deadline.closes > 0)
}

@Test func aacpEventFailureStillCloses() {
    let fixture = AACPFixture()
    fixture.failEvent = true
    #expect(throws: EventFailure.self) { try fixture.run() }
    #expect(fixture.closes > 0)
}

@Test func aacpCleanupMustBeConfirmed() throws {
    let fixture = AACPFixture()
    fixture.closeAt = .infinity
    #expect(try fixture.run().0 == .pending)
    #expect(fixture.closes > 1)
}

@Test func aacpPostcheckRequiresParticipantARoutes() throws {
    let fixture = AACPFixture()
    fixture.routesOverride = { [unowned fixture] _, started in
        fixture.devices(started && fixture.closes == 0)
    }
    let result = try fixture.run()
    #expect(result.0 != .passed)
    #expect(result.1.contains("Participant A routes are absent"))
    #expect(result.1.contains("remained stable"))
}

@Test func aacpNoRoutesWithoutOpenIsReported() throws {
    let fixture = AACPFixture()
    fixture.openAt = .infinity
    fixture.routesOverride = { [unowned fixture] _, _ in fixture.devices(false) }
    let result = try fixture.run()
    #expect(result.0 == .timedOut)
    #expect(result.1.contains("No participant A routes were ever observed"))
    #expect(result.1.contains("No channel-open callback"))
}

@Test func aacpOpenObservationDoesNotRequireRoutes() throws {
    let fixture = AACPFixture()
    fixture.routesOverride = { [unowned fixture] _, _ in fixture.devices(false) }
    let result = try fixture.run()
    #expect(result.0 == .timedOut)
    #expect(result.1.contains("Participant A routes are absent"))
    #expect(fixture.events.contains { $0.contains("Channel-open completion observed") })
    #expect(!fixture.events.contains { $0.contains("All four idle") })
}

@Test func aacpCleanupCannotHideCancellationOrDeadline() throws {
    let cancelled = AACPFixture()
    cancelled.cancelledAt = 10.3
    cancelled.closeAdvance = 0.3
    let cancelledResult = try cancelled.run()
    #expect(cancelledResult.0 == .cancelled)
    #expect(cancelledResult.1.contains("remained stable"))

    let deadline = AACPFixture()
    deadline.closeAdvance = 10
    let deadlineResult = try deadline.run()
    #expect(deadlineResult.0 == .timedOut)
    #expect(deadlineResult.1.contains("remained stable"))
}

@Test func aacpLateOpenAndEarlyCloseCannotPass() throws {
    let late = AACPFixture()
    late.openAt = 5.2
    late.closeAt = 5.4
    let lateResult = try late.run()
    #expect(lateResult.0 == .timedOut)
    #expect(late.events.contains { $0.contains("Late channel-open completion observed") })

    let early = AACPFixture()
    early.stateOverride = { time in time < 0.2 ? .waiting : (time < 2 ? .open : .closed) }
    let earlyResult = try early.run()
    #expect(earlyResult.0 != .passed)
    #expect(earlyResult.1.contains("closed unexpectedly"))
}

@Test func aacpStopsPromptlyOnDefaultChange() throws {
    let fixture = AACPFixture()
    fixture.defaultsOverride = { [unowned fixture] time in
        time < 2 ? fixture.defaults : AudioDefaults(input: 9, output: 2, systemOutput: 3)
    }
    let result = try fixture.run()
    #expect(result.0 != .passed)
    #expect(result.1.contains("default changed"))
    #expect(fixture.time < 2.2)
}

@Test func aacpPostcheckRejectsChangedDefaults() throws {
    let fixture = AACPFixture()
    fixture.defaultsOverride = { [unowned fixture] _ in
        fixture.closes == 0 ? fixture.defaults : AudioDefaults(input: 9, output: 2, systemOutput: 3)
    }
    let result = try fixture.run()
    #expect(result.0 != .passed)
    #expect(result.1.contains("Audio defaults changed"))
    #expect(result.1.contains("remained stable"))
}
