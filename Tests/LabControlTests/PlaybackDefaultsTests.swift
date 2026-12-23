import CoreAudio
import Testing

@testable import LabControl

private final class PlaybackPolicyFixture {
    var value = AudioDefaults(input: 11, output: 13, systemOutput: 13)
    var time = 0.0
    var events: [String] = []
    var identityChanged = false
    var failRead = false
    var rate = 48000.0
    var busy = false
    var reads = 0
    var onRead: (() -> Void)?
    let endpoints: [String: Endpoint] = Dictionary(uniqueKeysWithValues:
        ["aInput", "bInput", "aOutput", "bOutput"].enumerated().map { index, name in
            (name, Endpoint(uid: name, deviceID: UInt32(index + 10), name: "private-name",
                            transport: kAudioDeviceTransportTypeBluetooth,
                            inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2))
        })

    func make() throws -> (SilentRoutes, PlaybackDefaults) {
        let routes = try SilentRoutes(endpoints: endpoints, defaults: {
            if self.failRead { throw Failure.read }
            self.reads += 1
            self.onRead?()
            return self.value
        }, observe: { endpoint, input in
            SilentRoutes.Observation(uid: self.identityChanged ? "changed" : endpoint.uid, alive: true,
                                     transport: endpoint.transport, rate: self.rate,
                                     channels: input ? 1 : 2, busy: self.busy)
        })
        routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { _ in .media })
        routes.playbackHidden = { _ in false }
        let policy = PlaybackDefaults(routes: routes, now: { self.time }, event: { kind, detail in
            self.events.append("\(kind) \(detail)")
        })
        routes.playback = policy
        return (routes, policy)
    }

    func sample(_ routes: SilentRoutes, _ time: Double) throws {
        self.time = time
        try routes.checkReleaseDefaults()
    }

    enum Failure: Error { case read }
}

@Test func t60PlaybackBidirectionalMultifieldAndStrictCleanup() throws {
    let fixture = PlaybackPolicyFixture()
    let (routes, policy) = try fixture.make()
    try policy.stage("readiness")
    try policy.begin(destinationA: true)
    fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    for time in [0.0, 0.25, 0.5] { try fixture.sample(routes, time) }
    #expect(policy.ready)
    #expect(policy.observedDrift)
    try policy.finish()
    try policy.begin(destinationA: false)
    fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: 13)
    for time in [0.5, 0.75, 1.0] { try fixture.sample(routes, time) }
    try policy.finish()
    try policy.stage("active")
    policy.endWarmup()
    fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.checkReleaseDefaults() }
    #expect(routes.defaultFailure == "multiple")
    let count = fixture.events.count
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.checkReleaseDefaults() }
    #expect(fixture.events.count == count)
    let text = fixture.events.joined(separator: " ")
    #expect(text.contains("input=B->A") && text.contains("playback=A->B"))
    #expect(!text.contains("private-name") && !text.contains("aInput"))
}

@Test func t60PlaybackUnrelatedDefaultsRemainUnchanged() throws {
    let fixture = PlaybackPolicyFixture()
    fixture.value = AudioDefaults(input: 99, output: 13, systemOutput: 98)
    let (routes, policy) = try fixture.make()
    try policy.begin(destinationA: true)
    fixture.value = AudioDefaults(input: 99, output: 12, systemOutput: 98)
    for time in [0.0, 0.25, 0.5] { try fixture.sample(routes, time) }
    try policy.finish()
    fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 98)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.checkReleaseDefaults() }
}

@Test func t60PlaybackRejectsWrongAndUnknownDestinations() throws {
    for input in [UInt32(0), 12, 99] {
        let fixture = PlaybackPolicyFixture()
        let (routes, policy) = try fixture.make()
        try policy.begin(destinationA: true)
        fixture.value = AudioDefaults(input: input, output: 12, systemOutput: 12)
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.checkReleaseDefaults() }
        #expect(routes.defaultFailure == "multiple")
        #expect(fixture.events.joined().contains("status=refused"))
    }
}

@Test func t60PlaybackRejectsLateAndGappedCandidates() throws {
    let fixture = PlaybackPolicyFixture()
    let (routes, policy) = try fixture.make()
    try policy.begin(destinationA: true)
    fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    try fixture.sample(routes, 0)
    try fixture.sample(routes, 0.3)
    try fixture.sample(routes, 0.5)
    #expect(!policy.ready)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try policy.finish() }
    #expect(fixture.events.joined().contains("timeout"))
}

@Test func t60PlaybackRejectsIdentityAndVirtualEndpoints() throws {
    for failure in 0...4 {
        let fixture = PlaybackPolicyFixture()
        let (routes, policy) = try fixture.make()
        try policy.begin(destinationA: true)
        fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
        for time in [0.0, 0.25, 0.5] { try fixture.sample(routes, time) }
        switch failure {
        case 0:
            fixture.identityChanged = true
        case 1:
            routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { _ in .virtual })
        case 2:
            routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { _ in .unknown })
        case 3:
            routes.playbackHidden = { $0 == 10 }
        default:
            routes.playbackHidden = nil
        }
        #expect(throws: SilentRoutes.Blocked.deviceChanged) { try policy.finish() }
        #expect(routes.routeFailure == "identity")
    }
}

@Test func t60PlaybackOscillationAndDeadline() throws {
    let fixture = PlaybackPolicyFixture()
    let (routes, policy) = try fixture.make()
    try policy.begin(destinationA: true)
    fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    try fixture.sample(routes, 0)
    try fixture.sample(routes, 0.25)
    fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: 13)
    try fixture.sample(routes, 0.5)
    #expect(policy.observedDrift)
    fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    try fixture.sample(routes, 0.75)
    #expect(!policy.ready)
    #expect(fixture.events.joined().contains("status=restored"))
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.sample(routes, 3.01) }
}

@Test func t60PlaybackActiveDriftIsRejected() throws {
    let fixture = PlaybackPolicyFixture()
    let (routes, policy) = try fixture.make()
    try policy.stage("active")
    fixture.value = AudioDefaults(input: 10, output: 13, systemOutput: 13)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.checkReleaseDefaults() }
    #expect(fixture.events.joined().contains("stage=active status=refused"))
}

@Test func t62MatchedReleaseMoveRequiresOneCommittedTransition() throws {
    for fromA in [true, false] {
        let old = AudioDefaults(input: fromA ? 10 : 11, output: fromA ? 12 : 13, systemOutput: 12)
        let next = AudioDefaults(input: fromA ? 11 : 10, output: fromA ? 13 : 12, systemOutput: 12)
        for active in [true, false] {
            let fixture = PlaybackPolicyFixture()
            fixture.value = old
            let (routes, policy) = try fixture.make()
            if active {
                try policy.stage("active")
            } else {
                try policy.begin(destinationA: !fromA)
            }
            fixture.value = next
            try fixture.sample(routes, 0)
            #expect(!policy.matchedReleaseMove)
            for time in [0.25, 0.5] { try fixture.sample(routes, time) }
            if !active { try policy.finish() }
            #expect(policy.matchedReleaseMove)
            #expect(policy.observedDrift)
            if active {
                fixture.value = old
                #expect(throws: (any Error).self) { try fixture.sample(routes, 0.75) }
            } else {
                try policy.begin(destinationA: fromA)
                fixture.value = old
                for time in [0.5, 0.75, 1.0] { try fixture.sample(routes, time) }
                try policy.finish()
            }
            #expect(!policy.matchedReleaseMove)
            #expect(policy.observedDrift)
        }
    }
}

@Test func t62MatchedReleaseMoveRejectsIncompleteHistory() throws {
    for fromA in [true, false] {
        let old = AudioDefaults(input: fromA ? 10 : 11, output: fromA ? 12 : 13, systemOutput: 12)
        let next = AudioDefaults(input: fromA ? 11 : 10, output: fromA ? 13 : 12, systemOutput: 12)
        for scenario in 0..<5 {
            try checkIncompleteHistory(old: old, next: next, fromA: fromA, scenario: scenario)
        }
    }
}

private func checkIncompleteHistory(
    old: AudioDefaults, next: AudioDefaults, fromA: Bool, scenario: Int
) throws {
    let fixture = PlaybackPolicyFixture()
    fixture.value = old
    let (routes, policy) = try fixture.make()
    try policy.begin(destinationA: !fromA)
    switch scenario {
    case 0:
        fixture.value = AudioDefaults(input: next.input, output: old.output, systemOutput: old.systemOutput)
        try fixture.sample(routes, 0)
        fixture.value = next
        for time in [0.25, 0.5, 0.75] { try fixture.sample(routes, time) }
        try policy.finish()
    case 1:
        fixture.value = next
        try fixture.sample(routes, 0)
        fixture.value = old
        try fixture.sample(routes, 0.25)
        fixture.value = next
        for time in [0.5, 0.75, 1.0] { try fixture.sample(routes, time) }
        try policy.finish()
    case 2:
        fixture.value = AudioDefaults(input: next.input, output: next.output, systemOutput: 13)
        for time in [0.0, 0.25, 0.5] { try fixture.sample(routes, time) }
        try policy.finish()
    case 3:
        fixture.value = next
        try fixture.sample(routes, 0)
        policy.endWarmup()
    default:
        fixture.value = next
        for time in [0.0, 0.25, 0.5] { try fixture.sample(routes, time) }
        fixture.identityChanged = true
        #expect(throws: (any Error).self) { try policy.finish() }
    }
    #expect(!policy.matchedReleaseMove)
}

@Test func t62MatchedReleaseMoveRejectsCleanupOnlyDrift() throws {
    for fromA in [true, false] {
        let fixture = PlaybackPolicyFixture()
        fixture.value = AudioDefaults(input: fromA ? 10 : 11, output: fromA ? 12 : 13, systemOutput: 12)
        let (routes, policy) = try fixture.make()
        policy.endWarmup()
        fixture.value = AudioDefaults(input: fromA ? 11 : 10, output: fromA ? 13 : 12, systemOutput: 12)
        #expect(throws: (any Error).self) { try fixture.sample(routes, 0) }
        #expect(!policy.matchedReleaseMove)
        #expect(policy.observedDrift)
    }
}

@Test func t62ActiveMatchedDefaultsSettleOnceInEitherDirection() throws {
    for fromA in [true, false] {
        let fixture = PlaybackPolicyFixture()
        let old = AudioDefaults(input: fromA ? 10 : 11, output: fromA ? 12 : 13, systemOutput: 12)
        let next = AudioDefaults(input: fromA ? 11 : 10, output: fromA ? 13 : 12, systemOutput: 12)
        fixture.value = old
        let (routes, policy) = try fixture.make()
        try policy.stage("active")
        fixture.value = next
        for time in [0.0, 0.25, 0.5] { try fixture.sample(routes, time) }
        #expect(policy.committed == next && policy.observedDrift && policy.matchedReleaseMove)
        fixture.value = old
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.sample(routes, 0.75) }
        let text = fixture.events.joined(separator: " ")
        #expect(text.contains("status=accepted"))
        #expect(!text.contains("private-name") && !text.contains("aInput"))
    }
}

@Test func t62ActiveDefaultsRejectPartialAndUnrelatedMoves() throws {
    let rejected = [
        AudioDefaults(input: 10, output: 13, systemOutput: 12),
        AudioDefaults(input: 11, output: 12, systemOutput: 12),
        AudioDefaults(input: 11, output: 91, systemOutput: 12),
        AudioDefaults(input: 0, output: 13, systemOutput: 12),
        AudioDefaults(input: 11, output: 13, systemOutput: 13)
    ]
    for candidate in rejected {
        let fixture = PlaybackPolicyFixture()
        fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
        let (routes, policy) = try fixture.make()
        try policy.stage("active")
        fixture.value = candidate
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.sample(routes, 0.25) }
    }
}

@Test func t62ActiveDefaultsRejectUnsafeRoutesAndCleanup() throws {
    for failure in 0..<5 {
        let fixture = PlaybackPolicyFixture()
        fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
        let (routes, policy) = try fixture.make()
        try policy.stage("active")
        fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: 12)
        switch failure {
        case 0: routes.playbackHidden = { $0 == 10 }
        case 1: routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { _ in .virtual })
        case 2: fixture.rate = 44100
        case 3: fixture.busy = true
        default:
            try fixture.sample(routes, 0)
            policy.endWarmup()
        }
        #expect(throws: (any Error).self) { try fixture.sample(routes, 0.25) }
    }
}

@Test func t62ActiveDefaultsRejectChurnAndFreshReadChanges() throws {
    for failure in 0..<4 {
        let fixture = PlaybackPolicyFixture()
        fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
        let (routes, policy) = try fixture.make()
        try policy.stage("active")
        fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: 12)
        if failure == 3 {
            let target = fixture.reads + 2
            fixture.onRead = {
                if fixture.reads == target {
                    fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12)
                }
            }
            #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.sample(routes, 0) }
            continue
        }
        try fixture.sample(routes, 0)
        if failure == 0 { fixture.value = AudioDefaults(input: 10, output: 12, systemOutput: 12) }
        if failure == 1 { fixture.value = AudioDefaults(input: 11, output: 13, systemOutput: 13) }
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
            try fixture.sample(routes, failure == 2 ? 0.3 : 0.25)
        }
    }
}

@Test func t60PlaybackReadFailureIsDiagnostic() throws {
    let fixture = PlaybackPolicyFixture()
    let (routes, _) = try fixture.make()
    fixture.failRead = true
    #expect(throws: PlaybackPolicyFixture.Failure.self) { try routes.checkReleaseDefaults() }
    #expect(fixture.events.joined().contains("unavailable"))
    fixture.events.removeAll()
    #expect(throws: PlaybackPolicyFixture.Failure.self) {
        try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    }
    #expect(fixture.events.joined().contains("status=unavailable"))
}
