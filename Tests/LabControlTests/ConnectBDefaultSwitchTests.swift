import Foundation
import Testing

@testable import LabControl

private let original = AudioDefaults(input: 2, output: 3, systemOutput: 3)
private let switched = AudioDefaults(input: 4, output: 5, systemOutput: 5)

private func switchFixture() -> ConnectBFixture {
    let fixture = ConnectBFixture()
    fixture.defaultsOverride = { $0 < 0.723 ? original : switched }
    return fixture
}

@Test func t40ConnectBDefaultSwitchRehearsalReportsEvidence() throws {
    let report = try ConnectBRehearsal.run(defaultSwitch: true)
    #expect(report.synthetic && report.matchedExpectation && report.requests == 1)
    #expect(report.scenario == "connect-b-default-switch")
    #expect(report.outcome == .failed && report.reason == ConnectBReason.defaultsChanged.rawValue)
    #expect(
        report.observation
            == ConnectBSummary(
                inputChanged: true, outputChanged: true, systemOutputChanged: true, routesStable: true,
                defaultsStable: true))
    let events = report.events
    let callback = events.firstIndex { $0.hasPrefix("callback:") && $0.contains("success") }
    let drift = events.firstIndex { $0.contains("input=true output=true systemOutput=true") }
    let input = events.firstIndex { $0.contains("bInput=true bOutput=false") }
    let output = events.firstIndex { $0.contains("bInput=true bOutput=true") }
    #expect(callback != nil && drift != nil && input != nil && output != nil)
    if let callback, let drift, let input, let output {
        #expect(callback < drift && drift < input && input < output)
    }
    #expect(events.contains { $0.contains("input=true output=true systemOutput=false") })
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any]
    #expect(json?["reason"] as? String == ConnectBReason.defaultsChanged.rawValue)
    #expect((json?["observation"] as? [String: Any])?["defaultsStable"] as? Bool == true)
}

@Test func t40ConnectBDefaultSlotsAreIndependentAndSticky() throws {
    let variants = [
        AudioDefaults(input: 4, output: 3, systemOutput: 3),
        AudioDefaults(input: 2, output: 5, systemOutput: 3),
        AudioDefaults(input: 2, output: 3, systemOutput: 5), switched
    ]
    for (index, value) in variants.enumerated() {
        let fixture = ConnectBFixture()
        fixture.defaultsOverride = { time in time < 1 ? original : value }
        let result = try fixture.run()
        #expect(result.outcome == .failed && result.reason == .defaultsChanged)
        #expect(
            result.observation
                == ConnectBSummary(
                    inputChanged: index == 0 || index == 3, outputChanged: index == 1 || index == 3,
                    systemOutputChanged: index == 2 || index == 3, routesStable: true, defaultsStable: true))
    }
    let unchanged = try ConnectBFixture().run()
    #expect(unchanged.outcome == .passed && unchanged.reason == .restored)
    #expect(
        unchanged.observation
            == ConnectBSummary(
                inputChanged: false, outputChanged: false, systemOutputChanged: false, routesStable: true,
                defaultsStable: true))
}

@Test func t40ConnectBTransientRollbackAndLateDefaultChange() throws {
    let reverted = ConnectBFixture()
    reverted.defaultsOverride = { time in time >= 1 && time < 2 ? switched : original }
    let result = try reverted.run()
    #expect(result.outcome == .failed && result.reason == .defaultsChanged)
    #expect(result.observation?.defaultsChanged == true)
    #expect(result.observation?.routesStable == true && result.observation?.defaultsStable == true)
    let changed = reverted.events.firstIndex { $0.contains("input=true output=true systemOutput=true") }
    let restored = reverted.events.lastIndex { $0.contains("input=false output=false systemOutput=false") }
    #expect(changed != nil && restored != nil)
    if let changed, let restored { #expect(changed < restored) }
    #expect(reverted.time >= 10)

    let late = ConnectBFixture()
    late.defaultsOverride = { time in time < 9.7 ? original : switched }
    let lateResult = try late.run()
    #expect(lateResult.outcome == .timedOut && lateResult.reason == .defaultsUnstable)
    #expect(
        lateResult.observation
            == ConnectBSummary(
                inputChanged: true, outputChanged: true, systemOutputChanged: true, routesStable: true,
                defaultsStable: false))
}

@Test func t40ConnectBFlappingChangedValuesDoNotSettle() throws {
    let fixture = ConnectBFixture()
    fixture.defaultsOverride = { time in
        if time < 1 { return original }
        return Int(time * 10) % 2 == 0 ? switched : AudioDefaults(input: 6, output: 7, systemOutput: 7)
    }
    let result = try fixture.run()
    #expect(result.outcome == .timedOut && result.reason == .defaultsUnstable)
    #expect(
        result.observation
            == ConnectBSummary(
                inputChanged: true, outputChanged: true, systemOutputChanged: true, routesStable: true,
                defaultsStable: false))
}

@Test func t40ConnectBUnresolvedDefaultsReportTheirOwnInstability() throws {
    for reserved in [UInt32(0), 1] {
        let variants = [
            AudioDefaults(input: reserved, output: 3, systemOutput: 3),
            AudioDefaults(input: 2, output: reserved, systemOutput: 3),
            AudioDefaults(input: 2, output: 3, systemOutput: reserved)
        ]
        for (index, value) in variants.enumerated() {
            let fixture = ConnectBFixture()
            fixture.defaultsOverride = { $0 < 1 ? original : value }
            let result = try fixture.run()
            #expect(result.outcome == .timedOut && result.reason == .defaultsUnstable)
            #expect(result.reason.rawValue == "Audio defaults were unstable; audio was not tested.")
            #expect(
                result.observation
                    == ConnectBSummary(
                        inputChanged: index == 0, outputChanged: index == 1, systemOutputChanged: index == 2,
                        routesStable: true, defaultsStable: false))
        }
    }

    let route = switchFixture()
    route.callbackAt = 9.8
    let result = try route.run()
    #expect(result.outcome == .timedOut && result.reason == .instability)
    #expect(
        result.observation
            == ConnectBSummary(
                inputChanged: true, outputChanged: true, systemOutputChanged: true, routesStable: false,
                defaultsStable: true))
}

@Test func t40ConnectBFirstSampleDriftSurvivesAFailure() throws {
    for busy in [false, true] {
        let fixture = ConnectBFixture()
        let input = fixture.selection.participantA.inputUID
        fixture.defaultsOverride = { _ in fixture.requests == 0 ? original : switched }
        fixture.routeOverride = { _, routes in
            fixture.requests > 0 && !busy ? routes.filter { $0.uid != input } : routes
        }
        fixture.idleOverride = { endpoint in
            !(busy && fixture.requests > 0 && endpoint.uid == input)
        }
        let result = try fixture.run()
        #expect(result.outcome == .failed && result.reason == .instability)
        #expect(
            result.observation
                == ConnectBSummary(
                    inputChanged: true, outputChanged: true, systemOutputChanged: true, routesStable: false,
                    defaultsStable: false))
    }
}

@Test func t40ConnectBFirstSampleReadFailureHasNoObservation() throws {
    struct ReadError: Error {}
    let fixture = ConnectBFixture()
    fixture.defaultsOverride = { _ in
        if fixture.requests > 0 { throw ReadError() }
        return original
    }
    let result = try fixture.run()
    #expect(result.outcome == .failed && result.reason == .inspection)
    #expect(result.observation == nil)
}

@Test func t40ConnectBDriftDoesNotMaskMissingRoutesOrCallback() throws {
    let delayed = switchFixture()
    delayed.inputAt = 3
    delayed.outputAt = 4
    let delayedResult = try delayed.run()
    #expect(delayedResult.reason == .defaultsChanged && delayedResult.observation?.routesStable == true)

    let missing = switchFixture()
    missing.inputAt = 20
    missing.outputAt = 20
    let missingResult = try missing.run()
    #expect(missingResult.reason == .missingAudio && missingResult.observation?.defaultsChanged == true)
    #expect(missingResult.observation?.routesStable == false)

    let partial = switchFixture()
    partial.outputAt = 20
    let partialResult = try partial.run()
    #expect(partialResult.reason == .missingAudio && partialResult.observation?.defaultsChanged == true)

    let callback = switchFixture()
    callback.callbackAt = 11
    let callbackResult = try callback.run()
    #expect(callbackResult.reason == .missingCallback && callbackResult.observation?.defaultsChanged == true)
}

@Test func t40ConnectBDriftDoesNotMaskLinkLoss() throws {
    let fixture = switchFixture()
    fixture.connectedOverride = { $0 >= 0.2 && $0 < 2 }
    let result = try fixture.run()
    #expect(result.reason == .instability && result.observation?.defaultsChanged == true)
}

@Test func t40ConnectBDriftDoesNotMaskALossReplacementOrBusy() throws {
    for mode in 0..<3 {
        let fixture = switchFixture()
        let aInput = fixture.selection.participantA.inputUID
        fixture.routeOverride = { time, routes in
            guard time >= 2 else { return routes }
            if mode == 0 { return routes.filter { $0.uid != aInput } }
            if mode == 1 {
                return routes.map { route in
                    guard route.uid == aInput else { return route }
                    return Endpoint(
                        uid: route.uid, deviceID: 20, name: route.name, transport: route.transport,
                        inputChannels: route.inputChannels, outputChannels: route.outputChannels)
                }
            }
            return routes
        }
        if mode == 2 {
            var afterDrift = false
            fixture.defaultsOverride = { time in
                afterDrift = time >= 0.723
                return afterDrift ? switched : original
            }
            fixture.idleOverride = { endpoint in !(afterDrift && endpoint.uid == aInput) }
        }
        let result = try fixture.run()
        #expect(result.reason == .instability && result.observation?.defaultsChanged == true)
    }
}

@Test func t40ConnectBDriftDoesNotMaskCancellationDeadlineOrStall() throws {
    let cancelled = switchFixture()
    cancelled.cancelledAt = 2
    let cancelledResult = try cancelled.run()
    #expect(cancelledResult.reason == .cancelled && cancelledResult.observation?.defaultsChanged == true)

    let deadline = switchFixture()
    let deadlineResult = try deadline.run(deadline: 2)
    #expect(deadlineResult.reason == .deadline && deadlineResult.observation?.defaultsChanged == true)

    let stalled = switchFixture()
    var pumps = 0
    stalled.pumpOverride = { duration in
        pumps += 1
        return pumps > 10 ? 0.3 : duration
    }
    let stalledResult = try stalled.run()
    #expect(stalledResult.reason == .instability && stalledResult.observation?.defaultsChanged == true)
}

@Test func t40ConnectBDriftDoesNotMaskFailedRead() throws {
    struct ReadError: Error {}
    let fixture = ConnectBFixture()
    fixture.defaultsOverride = { time in
        if time >= 2 { throw ReadError() }
        return time < 0.723 ? original : switched
    }
    let result = try fixture.run()
    #expect(result.reason == .inspection && result.observation?.defaultsChanged == true)
}

@Test func t40ConnectBRejectsPreSubmissionDefaultMutation() throws {
    let fixture = ConnectBFixture()
    var reads = 0
    fixture.defaultsOverride = { _ in
        reads += 1
        return reads == 1 ? original : switched
    }
    let result = try fixture.run()
    #expect(result.outcome == .pending && result.reason == .preconditions)
    #expect(result.observation == nil && fixture.requests == 0)
}

@Test func t40ConnectBDriftCannotTurnLateOrFailedCompletionIntoSuccess() throws {
    let late = switchFixture()
    late.callbackAt = 9.8
    let lateResult = try late.run()
    #expect(lateResult.outcome == .timedOut && lateResult.reason == .instability)
    #expect(lateResult.observation?.defaultsChanged == true && lateResult.observation?.routesStable == false)

    let failed = switchFixture()
    failed.callbackAt = 2
    failed.callback = .failure(-2)
    let failedResult = try failed.run()
    #expect(failedResult.reason == .callbackFailure && failedResult.observation?.defaultsChanged == true)
}
