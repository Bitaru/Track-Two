import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func t40ArbiterRehearsalsExposeScopedEvidence() throws {
    for scenario in ["arbitrate-audio", "arbitrate-audio-hidden", "arbitrate-audio-silent"] {
        let rehearsal = try ArbiterRehearsal.run(scenario: scenario)
        #expect(rehearsal.matchedExpectation)
        #expect(rehearsal.requestCount == 1 && rehearsal.leaveCount == 1)
        let expectedCaptures = scenario == "arbitrate-audio-hidden" ? 0 : 1
        #expect(rehearsal.captureCount == expectedCaptures)
        let json = try #require(String(data: JSONEncoder().encode(rehearsal), encoding: .utf8))
        #expect(!json.contains("11-22-33-44-55-66"))
        #expect(!json.contains("AA-BB-CC-DD-EE-FF"))
        #expect(!json.contains("Private synthetic payload"))
        #expect(json.contains("completion"))
        #expect(json.contains("leave"))
        if scenario == "arbitrate-audio-hidden" {
            #expect(!json.contains("\"kind\":\"cleanup\""))
        }
    }
    #expect(throws: AudioSimulation.Problem.self) { try ArbiterRehearsal.run(scenario: "invalid") }
}

@Test func t40ArbiterReportsOnlyChangedDefaultRoles() throws {
    let fixture = try ArbiterFixture()
    #expect(try fixture.run().0 == .passed)
    let defaults = fixture.events.filter { $0.0 == "defaults" }.map(\.1)
    #expect(defaults == ["Input: A; playback: A; alert: A.", "Input: B; playback: B; alert: B."])

    let delayed = try ArbiterFixture()
    delayed.defaultsAt = 0.1
    delayed.returnAt = 0.5
    #expect(try delayed.run().0 == .passed)
    let delayedDefaults = delayed.events.filter { $0.0 == "defaults" }.map(\.1)
    #expect(delayedDefaults == [
        "Input: A; playback: A; alert: A.",
        "Input: other; playback: other; alert: other.",
        "Input: B; playback: B; alert: B."
    ])

    let unrelated = try ArbiterFixture()
    unrelated.defaultsAt = 0.1
    unrelated.returnAt = 0.5
    unrelated.defaultsAfter = .init(input: 999, output: 22, systemOutput: 22)
    unrelated.onPump = { fixture in
        if fixture.time >= 0.3 {
            fixture.defaultsAfter = .init(input: 998, output: 22, systemOutput: 22)
        }
    }
    #expect(try unrelated.run().0 == .failed)
    let unrelatedDefaults = unrelated.events.filter { $0.0 == "defaults" }.map(\.1)
    #expect(unrelatedDefaults == [
        "Input: A; playback: A; alert: A.",
        "Input: other; playback: other; alert: other.",
        "Input: other; playback: other; alert: other.",
        "Input: other; playback: B; alert: B."
    ])
}

@Test func t40ArbiterSupportsEitherHiddenPairAndVirtualRoutes() throws {
    let mirror = try ArbiterFixture()
    mirror.initial = ArbiterFixture.hiddenA
    mirror.defaultsBefore = .init(input: 21, output: 22, systemOutput: 22)
    mirror.defaultsAfter = .init(input: 11, output: 12, systemOutput: 12)
    #expect(try mirror.run().0 == .passed)
    #expect(mirror.submitted == 1 && mirror.left == 1 && mirror.captures == 1)
    #expect(mirror.events.contains { $0.0 == "defaults" && $0.1.contains("Input: A") })

    let virtual = try ArbiterFixture()
    virtual.initial = .init(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
                            bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
                            aProfile: .voice, bProfile: .virtual, bIsDefaultOutput: false)
    #expect(try virtual.run().0 == .passed)
    #expect(virtual.submitted == 1 && virtual.left == 1 && virtual.captures == 1)
}

@Test func t40ArbiterRejectsUnsafePreflight() throws {
    let hidden = ArbiterFixture.hidden
    func visible(_ id: UInt32, _ idle: Bool = true) -> RouteEndpoint {
        ArbiterFixture.visible(id, idle: idle)
    }
    let bad: [RouteSnapshot] = [
        .init(aInput: visible(11), aOutput: visible(12), bInput: .init(state: .absent),
              bOutput: .init(state: .absent), aProfile: .voice, bProfile: .unknown, bIsDefaultOutput: false),
        .init(aInput: visible(11), aOutput: visible(12), bInput: hidden, bOutput: visible(22),
              aProfile: .voice, bProfile: .unknown, bIsDefaultOutput: false),
        .init(aInput: visible(11), aOutput: visible(12), bInput: .init(state: .unknown), bOutput: hidden,
              aProfile: .voice, bProfile: .unknown, bIsDefaultOutput: false),
        .init(aInput: visible(11, false), aOutput: visible(12), bInput: hidden, bOutput: hidden,
              aProfile: .voice, bProfile: .unknown, bIsDefaultOutput: false),
        ArbiterFixture.ready
    ]
    for snapshot in bad {
        let fixture = try ArbiterFixture()
        fixture.initial = snapshot
        #expect(try fixture.run().0 == .pending)
        #expect(fixture.submitted == 0 && fixture.left == 0 && fixture.captures == 0)
    }
    for unauthorized in [true, false] {
        let fixture = try ArbiterFixture()
        fixture.isAuthorized = !unauthorized
        fixture.isConnected = unauthorized
        #expect(try fixture.run().0 == .pending)
        #expect(fixture.submitted == 0 && fixture.left == 0)
    }
}

@Test func t40ArbiterRejectsLostPeerAndUnexpectedDefaults() throws {
    let lost = try ArbiterFixture()
    lost.onPump = { if $0.time >= 0.3 { $0.isConnected = false } }
    #expect(try lost.run().0 == .failed)
    #expect(lost.submitted == 1 && lost.left == 1 && lost.captures == 0)

    let unrelated = try ArbiterFixture()
    unrelated.defaultsAfter = .init(input: 999, output: 22, systemOutput: 22)
    #expect(try unrelated.run().0 == .failed)
    #expect(unrelated.left == 1 && unrelated.captures == 0)
    #expect(unrelated.events.contains { $0.0 == "defaults" && $0.1.contains("other") })

    let drift = try ArbiterFixture()
    drift.duringCapture = { fixture, _ in
        fixture.defaultsAfter = .init(input: 999, output: 22, systemOutput: 22)
    }
    #expect(try drift.run().0 == .failed)
    #expect(drift.left == 1 && drift.captures == 1)
    #expect(drift.events.contains { $0.0 == "defaults" && $0.1.contains("other") })

    let transient = try ArbiterFixture()
    transient.onPump = { fixture in
        if fixture.time >= 0.3 && fixture.time < 0.4 {
            fixture.defaultsAfter = fixture.defaultsBefore
        }
    }
    #expect(try transient.run().0 == .passed)
    let observations = transient.events.filter { $0.0 == "defaults" }.map(\.1)
    #expect(observations == [
        "Input: A; playback: A; alert: A.",
        "Input: B; playback: B; alert: B.",
        "Input: A; playback: A; alert: A."
    ])

    let unreadable = try ArbiterFixture()
    unreadable.defaultsError = true
    #expect(try unreadable.run().0 == .pending)
    #expect(unreadable.submitted == 0 && unreadable.left == 0)
}

@Test func t40ArbiterCompletionFailuresAndBounds() throws {
    let failure = try ArbiterFixture()
    failure.callbackFailed = true
    #expect(try failure.run().0 == .failed)
    #expect(failure.left == 1 && failure.captures == 0)
    #expect(failure.events.contains { $0.0 == "completion" && $0.1.contains("error yes") })

    let duplicate = try ArbiterFixture()
    duplicate.callbackTwice = true
    #expect(try duplicate.run().0 == .failed)
    #expect(duplicate.left == 1 && duplicate.captures == 0)

    let lateDuplicate = try ArbiterFixture()
    lateDuplicate.duringCapture = { fixture, _ in fixture.callback?(false, false) }
    #expect(try lateDuplicate.run().0 == .failed)
    #expect(lateDuplicate.submitted == 1 && lateDuplicate.left == 1 && lateDuplicate.captures == 1)

    for delayed in [false, true] {
        let missing = try ArbiterFixture()
        missing.callbackAt = delayed ? 11 : nil
        #expect(try missing.run().0 == .pending)
        #expect(missing.submitted == 1 && missing.left == 1 && missing.captures == 0)
        if delayed { missing.callback?(true, false) }
        #expect(missing.left == 1 && missing.captures == 0)
    }
}

@Test func t40ArbiterCancellationAndDeadlineReleaseOnlySubmittedRequest() throws {
    let cancelled = try ArbiterFixture()
    cancelled.isCancelled = true
    #expect(try cancelled.run().0 == .cancelled)
    #expect(cancelled.submitted == 0 && cancelled.left == 0)
    let expired = try ArbiterFixture()
    #expect(try expired.run(deadline: 0).0 == .timedOut)
    #expect(expired.submitted == 0 && expired.left == 0)

    let later = try ArbiterFixture()
    later.onPump = { $0.isCancelled = true }
    #expect(try later.run().0 == .cancelled)
    #expect(later.submitted == 1 && later.left == 1 && later.captures == 0)
    let timeout = try ArbiterFixture()
    timeout.returnAt = .infinity
    timeout.defaultsAt = .infinity
    #expect(try timeout.run(deadline: 0.3).0 == .timedOut)
    #expect(timeout.submitted == 1 && timeout.left == 1 && timeout.captures == 0)

    let captureCancelled = try ArbiterFixture()
    captureCancelled.duringCapture = { fixture, _ in fixture.isCancelled = true }
    #expect(try captureCancelled.run().0 == .cancelled)
    #expect(captureCancelled.left == 1 && captureCancelled.captures == 1)

    let captureTimeout = try ArbiterFixture()
    captureTimeout.duringCapture = { fixture, _ in fixture.time = 70 }
    #expect(try captureTimeout.run().0 == .timedOut)
    #expect(captureTimeout.left == 1 && captureTimeout.captures == 1)
}

@Test func t40ArbiterCaptureFailuresAndCleanup() throws {
    let silent = try ArbiterFixture(silent: true)
    #expect(try silent.run().0 == .failed)
    #expect(silent.left == 1 && silent.captures == 1)
    #expect(silent.events.contains { $0.0 == "finding" && $0.1.contains("silentPeer") })
    #expect(silent.events.contains { $0.0 == "cleanup" })

    for recovered in [false, true] {
        let bad = try ArbiterFixture()
        let original = bad.report
        bad.report = .init(synthetic: true, windows: original.windows,
                           finding: recovered ? .stalled : .sustained,
                           sustainedSeconds: original.sustainedSeconds, recovered: recovered)
        #expect(try bad.run().0 == .failed)
        #expect(bad.left == 1 && bad.captures == 1)
        #expect(bad.events.contains { $0.0 == "finding" })
    }

    let thrown = try ArbiterFixture()
    thrown.duringCapture = { _, _ in throw ArbiterFixture.Fault.injected }
    #expect(try thrown.run().0 == .failed)
    #expect(thrown.left == 1 && thrown.captures == 1)

    let eventError = try ArbiterFixture()
    eventError.onEvent = { kind, _ in if kind == "arbitration" { throw ArbiterFixture.Fault.injected } }
    #expect(throws: ArbiterFixture.Fault.self) { try eventError.run() }
    #expect(eventError.submitted == 1 && eventError.left == 1 && eventError.captures == 0)

    let unstable = try ArbiterFixture()
    unstable.duringCapture = { fixture, _ in
        fixture.returned = .init(aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
                                 bInput: ArbiterFixture.visible(21, idle: false), bOutput: ArbiterFixture.visible(22),
                                 aProfile: .voice, bProfile: .voice, bIsDefaultOutput: true)
    }
    #expect(try unstable.run().0 == .failed)
    #expect(unstable.left == 1 && unstable.captures == 1)
    #expect(!unstable.events.contains { $0.0 == "cleanup" })
}

@Test func t40ArbiterCaptureProfileTransitionsAndRefusal() throws {
    let transitioned = try ArbiterFixture()
    transitioned.returned = .init(
        aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
        bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
        aProfile: .media, bProfile: .media, bIsDefaultOutput: true)
    let original = transitioned.returned
    transitioned.duringCapture = { fixture, checkpoint in
        fixture.time += 0.2
        fixture.returned = .init(
            aInput: ArbiterFixture.visible(11, idle: false), aOutput: ArbiterFixture.visible(12),
            bInput: ArbiterFixture.visible(21, idle: false), bOutput: ArbiterFixture.visible(22),
            aProfile: .voice, bProfile: .voice, bIsDefaultOutput: true)
        #expect(!checkpoint())
        fixture.time += 0.2
        fixture.returned = original
        #expect(!checkpoint())
    }
    #expect(try transitioned.run().0 == .passed)
    #expect(transitioned.events.contains { $0.0 == "cleanup" })

    let virtual = try ArbiterFixture()
    virtual.duringCapture = { fixture, checkpoint in
        fixture.time += 0.2
        fixture.returned = .init(
            aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
            bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
            aProfile: .voice, bProfile: .virtual, bIsDefaultOutput: true)
        #expect(checkpoint())
    }
    #expect(try virtual.run().0 == .failed)
    #expect(virtual.left == 1 && virtual.captures == 1)
    #expect(!virtual.events.contains { $0.0 == "cleanup" })
}

@Test func t40ArbiterRequiresStableRoutesAndDefaultsTogether() throws {
    let changing = try ArbiterFixture()
    changing.onPump = { fixture in
        if fixture.time >= 0.2 {
            fixture.defaultsAfter = fixture.defaultsAfter == fixture.defaultsBefore
                ? .init(input: 21, output: 22, systemOutput: 22) : fixture.defaultsBefore
        }
        if fixture.time >= 0.8 {
            fixture.returned = .init(
                aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
                bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
                aProfile: .media, bProfile: .media, bIsDefaultOutput: true)
        }
    }
    #expect(try changing.run(deadline: 2).0 == .timedOut)
    #expect(changing.captures == 0 && changing.left == 1)

    let publishedLater = try ArbiterFixture()
    publishedLater.defaultsAt = 0.1
    publishedLater.returnAt = 0.5
    #expect(try publishedLater.run().0 == .passed)
    #expect(publishedLater.captures == 1 && publishedLater.left == 1)

    let early = try ArbiterFixture()
    early.defaultsAt = 0.1
    early.returnAt = 0.5
    early.defaultsAfter = .init(input: 999, output: 22, systemOutput: 22)
    early.onPump = { fixture in
        if fixture.time >= 0.3 {
            fixture.defaultsAfter = .init(input: 21, output: 22, systemOutput: 22)
        }
    }
    #expect(try early.run().0 == .failed)
    #expect(early.captures == 0 && early.left == 1)
    #expect(early.events.contains { $0.0 == "defaults" && $0.1.contains("other") })
}

@Test func t40ArbiterCleanupRequiresSamplesAcrossTheInterval() throws {
    let fixture = try ArbiterFixture()
    fixture.onPump = { fixture in
        if fixture.captures > 0 {
            fixture.time += 2
        }
    }
    #expect(try fixture.run().0 == .failed)
    #expect(fixture.left == 1 && fixture.captures == 1)
    #expect(!fixture.events.contains { $0.0 == "cleanup" })
}

@Test func t40ArbiterDistinguishesMissingCallbackAndHiddenReturn() throws {
    let missing = try ArbiterFixture()
    missing.callbackAt = nil
    let missingResult = try missing.run()
    #expect(missingResult.0 == .pending)
    #expect(missing.captures == 0 && missing.left == 1)

    let hidden = try ArbiterFixture()
    hidden.returnAt = .infinity
    hidden.defaultsAt = .infinity
    let hiddenResult = try hidden.run()
    #expect(hiddenResult.0 == .pending)
    #expect(hiddenResult.1 != missingResult.1)
    #expect(hidden.captures == 0 && hidden.left == 1)
    #expect(hidden.events.contains { $0.0 == "leave" })
    #expect(!hidden.events.contains { $0.0 == "cleanup" })
}
