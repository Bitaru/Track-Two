import CoreAudio
import Testing

@testable import LabControl

private final class SplitFixture {
    let endpoints: [String: Endpoint]
    var devices: [Endpoint]
    var defaults: AudioDefaults
    var builtIn: String? = "built-in"

    init(pair: Int = 0, alerts: Int = 0) {
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        let values = roles.enumerated().map { index, role in
            Endpoint(
                uid: role, deviceID: UInt32(10 + index), name: role,
                transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
        }
        endpoints = Dictionary(uniqueKeysWithValues: zip(roles, values))
        devices = values
        defaults = .init(input: UInt32(10 + pair), output: UInt32(12 + pair), systemOutput: UInt32(12 + alerts))
    }

    func routes() throws -> RecoveryRoutes {
        try RecoveryRoutes(
            endpoints: endpoints, inventory: { self.devices }, defaults: { self.defaults },
            builtInUID: { id, input in id == 90 && !input ? self.builtIn : nil },
            observe: { endpoint, input in
                .init(uid: endpoint.uid, alive: true, transport: endpoint.transport,
                      rate: 24_000, channels: input ? 1 : 2, busy: false)
            })
    }

    func wake(opposite pair: Int) {
        defaults = .init(input: UInt32(11 - pair), output: UInt32(13 - pair), systemOutput: 90)
    }
}

@Test func t40SplitBothDirectionsAndOriginalAlerts() throws {
    for pair in 0...1 {
        for alerts in 0...1 {
            let fixture = SplitFixture(pair: pair, alerts: alerts)
            let routes = try fixture.routes()
            guard case .idle = try routes.sample() else { Issue.record("Expected initial idle"); continue }
            fixture.wake(opposite: pair)
            guard case .idle(let binding) = try routes.sample(.woken) else {
                Issue.record("Expected split idle")
                continue
            }
            #expect(binding.splitAlertUID == "built-in")
            #expect(!binding.switchedToB)
            #expect(routes.observedDefaults == RecoveryDefaultRoles(
                microphone: pair == 0 ? .pairB : .pairA,
                playback: pair == 0 ? .pairB : .pairA, alerts: .builtIn))
            let reader = try routes.transportDefaults(for: binding, wake: true)
            #expect(try reader() == fixture.defaults)
            fixture.builtIn = "replacement"
            #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try reader() }
            #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
                try routes.transportDefaults(for: binding, wake: true)
            }
        }
    }
}

@Test func t40SplitRejectsInvalidOriginsAndReturns() throws {
    for origin in [AudioDefaults(input: 10, output: 13, systemOutput: 12),
                   AudioDefaults(input: 10, output: 12, systemOutput: 90)] {
        let fixture = SplitFixture()
        fixture.defaults = origin
        let routes = try fixture.routes()
        _ = try routes.sample()
        fixture.wake(opposite: 0)
        #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    }
    let fixture = SplitFixture()
    let routes = try fixture.routes()
    _ = try routes.sample()
    for current in [AudioDefaults(input: 10, output: 13, systemOutput: 90),
                    AudioDefaults(input: 11, output: 12, systemOutput: 90),
                    AudioDefaults(input: 10, output: 12, systemOutput: 90),
                    AudioDefaults(input: 11, output: 13, systemOutput: 91),
                    AudioDefaults(input: 11, output: 13, systemOutput: 0)] {
        fixture.defaults = current
        #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    }
    fixture.wake(opposite: 0)
    fixture.builtIn = nil
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
}

@Test func t40SplitRejectsReusedOriginalNumbers() throws {
    let fixture = SplitFixture()
    let routes = try fixture.routes()
    _ = try routes.sample()
    for (index, id) in [(0, UInt32(11)), (1, UInt32(10)), (2, UInt32(13)), (3, UInt32(12))] {
        let endpoint = fixture.devices[index]
        fixture.devices[index] = Endpoint(
            uid: endpoint.uid, deviceID: id, name: endpoint.name, transport: endpoint.transport,
            inputChannels: endpoint.inputChannels, outputChannels: endpoint.outputChannels)
    }
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 90)
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
}

@Test func t40SplitRejectsSelectedUIDAndIDSubstitution() throws {
    let fixture = SplitFixture()
    let routes = try fixture.routes()
    _ = try routes.sample()
    fixture.wake(opposite: 0)
    fixture.builtIn = "aOutput"
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    fixture.builtIn = "built-in"
    fixture.defaults = .init(input: 11, output: 13, systemOutput: 12)
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
}

@Test func t40SplitRejectsTransientDefaultsAndUIDReads() throws {
    let fixture = SplitFixture()
    var transient = false
    var reads = 0
    var changingUID = false
    var uidReads = 0
    let routes = try RecoveryRoutes(
        endpoints: fixture.endpoints, inventory: { fixture.devices },
        defaults: {
            reads += 1
            if transient && reads == 3 {
                return .init(input: 10, output: 13, systemOutput: 90)
            }
            return fixture.defaults
        },
        builtInUID: { id, input in
            guard id == 90 && !input else { return nil }
            uidReads += 1
            return changingUID && uidReads.isMultiple(of: 2) ? "replacement" : "built-in"
        },
        observe: { endpoint, input in
            .init(uid: endpoint.uid, alive: true, transport: endpoint.transport,
                  rate: 24_000, channels: input ? 1 : 2, busy: false)
        })
    _ = try routes.sample()
    fixture.wake(opposite: 0)
    reads = 0
    transient = true
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    transient = false
    changingUID = true
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
}

@Test func t40SplitRejectsIntermittentIdentityAndKeepsEvidenceCoherent() throws {
    let fixture = SplitFixture()
    var identityReads = 0
    var intermittent = true
    let routes = try RecoveryRoutes(
        endpoints: fixture.endpoints, inventory: { fixture.devices }, defaults: { fixture.defaults },
        builtInUID: { id, input in
            guard id == 90 && !input else { return nil }
            identityReads += 1
            if intermittent && identityReads % 3 == 1 { return nil }
            return "built-in"
        },
        observe: { endpoint, input in
            .init(uid: endpoint.uid, alive: true, transport: endpoint.transport,
                  rate: 24_000, channels: input ? 1 : 2, busy: false)
        })
    _ = try routes.sample()
    fixture.wake(opposite: 0)
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    intermittent = false
    guard case .idle(let binding) = try routes.sample(.woken) else {
        Issue.record("Expected stable split")
        return
    }
    #expect(binding.splitAlertUID == "built-in")
    #expect(routes.observedDefaults == RecoveryDefaultRoles(
        microphone: .pairB, playback: .pairB, alerts: .builtIn))
}

@Test func t40SplitRequiresStrictOriginalSampleAndWake() throws {
    let fixture = SplitFixture()
    let routes = try fixture.routes()
    fixture.wake(opposite: 0)
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
    let another = SplitFixture()
    let checked = try another.routes()
    _ = try checked.sample()
    another.wake(opposite: 0)
    #expect(throws: RecoveryDefaultsMismatch.self) { try checked.sample(.reconnected) }
}
