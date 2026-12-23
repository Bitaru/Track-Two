import CoreAudio
import Testing

@testable import LabControl

private final class PlaybackPolicyFixture {
    var value = AudioDefaults(input: 11, output: 13, systemOutput: 13)
    var time = 0.0
    var events: [String] = []
    var identityChanged = false
    var failRead = false
    let endpoints: [String: Endpoint] = Dictionary(uniqueKeysWithValues:
        ["aInput", "bInput", "aOutput", "bOutput"].enumerated().map { index, name in
            (name, Endpoint(uid: name, deviceID: UInt32(index + 10), name: "private-name",
                            transport: kAudioDeviceTransportTypeBluetooth,
                            inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2))
        })

    func make() throws -> (SilentRoutes, PlaybackDefaults) {
        let routes = try SilentRoutes(endpoints: endpoints, defaults: {
            if self.failRead { throw Failure.read }
            return self.value
        }, observe: { endpoint, input in
            SilentRoutes.Observation(uid: self.identityChanged ? "changed" : endpoint.uid, alive: true,
                                     transport: endpoint.transport, rate: 48000,
                                     channels: input ? 1 : 2, busy: false)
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
