import CoreAudio
import Testing

@testable import LabControl

private final class RecoveryTransportDefaultsFixture {
    let endpoints: [String: Endpoint]
    var inventory: [Endpoint] = []
    var defaults = AudioDefaults(input: 90, output: 91, systemOutput: 92)

    init() {
        endpoints = Dictionary(
            uniqueKeysWithValues: ["aInput", "bInput", "aOutput", "bOutput"]
                .enumerated().map { index, role in
                    (
                        role,
                        Endpoint(
                            uid: role, deviceID: UInt32(index + 10), name: role,
                            transport: kAudioDeviceTransportTypeBluetooth,
                            inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
                    )
                })
        inventory = Array(endpoints.values)
    }

    func observation(_ endpoint: Endpoint, _ input: Bool) -> SilentRoutes.Observation {
        SilentRoutes.Observation(
            uid: endpoint.uid, alive: true, transport: endpoint.transport,
            rate: 24_000, channels: input ? 1 : 2, busy: false)
    }

    func recoveryRoutes() throws -> RecoveryRoutes {
        try RecoveryRoutes(
            endpoints: endpoints, inventory: { self.inventory },
            defaults: { self.defaults }, observe: observation)
    }

    func returned(_ role: String, id: UInt32, uid: String? = nil) -> Endpoint {
        let endpoint = endpoints[role]!
        return Endpoint(
            uid: uid ?? endpoint.uid, deviceID: id, name: endpoint.name, transport: endpoint.transport,
            inputChannels: endpoint.inputChannels, outputChannels: endpoint.outputChannels)
    }

    func loseA() {
        inventory = [endpoints["bInput"]!, endpoints["bOutput"]!]
    }

    func returnA() {
        inventory += [returned("aInput", id: 100), returned("aOutput", id: 102)]
    }

    func changed(slot: Int, value: UInt32) -> AudioDefaults {
        AudioDefaults(
            input: slot == 0 ? value : 90, output: slot == 1 ? value : 91,
            systemOutput: slot == 2 ? value : 92)
    }
}

private func recoveryTransportGuardChanged(_ defaults: AudioDefaults, slot: Int, value: UInt32) -> AudioDefaults {
    AudioDefaults(
        input: slot == 0 ? value : defaults.input, output: slot == 1 ? value : defaults.output,
        systemOutput: slot == 2 ? value : defaults.systemOutput)
}

@Test func t40PhysicalReconnectedDefaultsFollowSelectedEndpoints() throws {
    let fixture = RecoveryRouteFixture()
    let original = fixture.devices
    fixture.defaults = AudioDefaults(input: 10, output: 12, systemOutput: 12)
    let routes = try fixture.make()
    for (index, id) in [(0, UInt32(100)), (2, UInt32(102))] {
        let old = original[index]
        fixture.devices[index] = Endpoint(
            uid: old.uid, deviceID: id, name: old.name, transport: old.transport,
            inputChannels: old.inputChannels, outputChannels: old.outputChannels)
    }
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.reconnected) }
    fixture.defaults = AudioDefaults(input: 100, output: 102, systemOutput: 102)
    guard case .idle(let binding) = try routes.sample(.reconnected) else {
        Issue.record("Expected reconnected idle")
        return
    }
    let readDefaults = try routes.transportDefaults(for: binding)
    #expect(try readDefaults() == fixture.defaults)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.checkedDefaults() }
    fixture.defaults = AudioDefaults(input: 11, output: 102, systemOutput: 102)
    guard case .idle(let switched) = try routes.sample(.reconnected) else {
        Issue.record("Expected selected B input to be accepted")
        return
    }
    #expect(switched != binding)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try readDefaults() }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.transportDefaults(for: binding) }
    fixture.defaults = AudioDefaults(input: 100, output: 102, systemOutput: 102)
    fixture.devices[0] = original[0]
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.transportDefaults(for: binding) }
    fixture.failInventory = true
    #expect(try readDefaults() == fixture.defaults)
}

@Test func t40PhysicalReconnectedSelectedDefaultsBySlot() throws {
    let fixture = RecoveryRouteFixture()
    fixture.defaults = .init(input: 11, output: 13, systemOutput: 12)
    let routes = try fixture.make()
    let original = fixture.devices
    for (index, id) in [(0, UInt32(100)), (2, UInt32(102))] {
        let old = original[index]
        fixture.devices[index] = Endpoint(
            uid: old.uid, deviceID: id, name: old.name, transport: old.transport,
            inputChannels: old.inputChannels, outputChannels: old.outputChannels)
    }
    for input in [UInt32(11), 100] {
        for output in [UInt32(13), 102] {
            for system in [UInt32(13), 102] {
                fixture.defaults = .init(input: input, output: output, systemOutput: system)
                guard case .idle(let binding) = try routes.sample(.reconnected) else {
                    Issue.record("Expected selected defaults to be accepted")
                    return
                }
                #expect(binding.defaults == fixture.defaults)
            }
        }
    }
    for slot in 0..<3 {
        for value in [UInt32(0), 90, 10, 12, 100, 102, 11, 13] {
            let valid = AudioDefaults(input: 100, output: 102, systemOutput: 13)
            let current = AudioDefaults(
                input: slot == 0 ? value : valid.input,
                output: slot == 1 ? value : valid.output,
                systemOutput: slot == 2 ? value : valid.systemOutput)
            let allowed = slot == 0 ? [UInt32(100), 11] : [UInt32(102), 13]
            if allowed.contains(value) { continue }
            fixture.defaults = current
            do {
                _ = try routes.sample(.reconnected)
                Issue.record("Expected invalid default to be rejected")
            } catch let mismatch as RecoveryDefaultsMismatch {
                #expect(mismatch.unavailable == (value == 0))
                guard case .idle = mismatch.presence else {
                    Issue.record("Expected actual idle presence")
                    return
                }
            }
        }
    }
}

@Test func t40PhysicalReconnectedExternalDefaultsAndCollisions() throws {
    let fixture = RecoveryRouteFixture()
    let routes = try fixture.make()
    let original = fixture.devices
    for slot in 0..<3 {
        fixture.defaults = t40PhysicalDefaults(slot: slot, value: 99)
        #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.reconnected) }
    }
    fixture.defaults = .init(input: 90, output: 91, systemOutput: 92)
    let old = original[0]
    fixture.devices[0] = Endpoint(
        uid: old.uid, deviceID: 90, name: old.name, transport: old.transport,
        inputChannels: old.inputChannels, outputChannels: old.outputChannels)
    #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.reconnected) }
}

@Test func t40PhysicalReconnectedDefaultsReadsAreAtomicAndPreserveBFaults() throws {
    for changedRead in 1...5 {
        let fixture = RecoveryRouteFixture()
        fixture.defaults = .init(input: 11, output: 13, systemOutput: 13)
        var reads = 0
        let routes = try RecoveryRoutes(
            endpoints: fixture.endpoints, inventory: { fixture.devices },
            defaults: {
                defer { reads += 1 }
                return reads == changedRead
                    ? .init(input: 10, output: 13, systemOutput: 13) : fixture.defaults
            },
            observe: { endpoint, input in
                .init(
                    uid: endpoint.uid, alive: true, transport: endpoint.transport,
                    rate: 24_000, channels: input ? 1 : 2, busy: false)
            })
        #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.reconnected) }
    }
    let fixture = RecoveryRouteFixture()
    let original = fixture.devices
    let routes = try RecoveryRoutes(
        endpoints: fixture.endpoints, inventory: { fixture.devices },
        defaults: { fixture.defaults },
        observe: { endpoint, input in
            .init(
                uid: endpoint.uid, alive: endpoint.uid != original[3].uid,
                transport: endpoint.transport, rate: 24_000, channels: input ? 1 : 2, busy: false)
        })
    fixture.defaults = .init(input: 0, output: 91, systemOutput: 92)
    fixture.devices = [original[1]]
    #expect(try routes.sample(.reconnected) == .missingOther)
    fixture.devices = [original[1], original[3]]
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.sample(.reconnected) }
}

@Test func t40PhysicalReconnectedUnavailableReportsActualPresence() throws {
    let fixture = RecoveryRouteFixture()
    let original = fixture.devices
    var fail = false
    let routes = try RecoveryRoutes(
        endpoints: fixture.endpoints, inventory: { fixture.devices },
        defaults: {
            if fail { throw RecoveryDefaultsError.unavailable }
            return fixture.defaults
        },
        observe: { endpoint, input in
            .init(
                uid: endpoint.uid, alive: true, transport: endpoint.transport,
                rate: 24_000, channels: input ? 1 : 2, busy: false)
        })
    fail = true
    fixture.devices = [original[1], original[2], original[3]]
    do {
        _ = try routes.sample(.reconnected)
        Issue.record("Expected unavailable defaults")
    } catch let mismatch as RecoveryDefaultsMismatch {
        #expect(mismatch.unavailable)
        #expect(mismatch.presence == .partial)
    }
}

@Test func t40PhysicalTransportGuardFollowsSelectedDefaultsAfterLoss() throws {
    let cases: [(AudioDefaults, AudioDefaults)] = [
        (.init(input: 10, output: 12, systemOutput: 92), .init(input: 100, output: 102, systemOutput: 92)),
        (.init(input: 11, output: 13, systemOutput: 12), .init(input: 100, output: 102, systemOutput: 102)),
        (.init(input: 10, output: 12, systemOutput: 13), .init(input: 11, output: 13, systemOutput: 13)),
        (.init(input: 90, output: 91, systemOutput: 12), .init(input: 90, output: 91, systemOutput: 102))
    ]
    for (initial, remapped) in cases {
        let fixture = RecoveryTransportDefaultsFixture()
        fixture.defaults = initial
        let routes = try fixture.recoveryRoutes()
        fixture.loseA()
        fixture.defaults = .init(input: 90, output: 91, systemOutput: 92)
        #expect(try routes.sample(.loss) == .missingA)
        fixture.returnA()
        fixture.defaults = remapped
        guard case .idle(let binding) = try routes.sample(.reconnected) else {
            Issue.record("Expected an idle binding for the returned A")
            return
        }
        let defaults = try routes.transportDefaults(for: binding)
        let live = try SilentRoutes(endpoints: binding.endpoints, defaults: defaults, observe: fixture.observation)
        #expect(try live.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false) == binding.formats)

        for slot in 0..<3 {
            for value in [UInt32(0), 99, 10, 12, 100, 102] {
                let changed = recoveryTransportGuardChanged(remapped, slot: slot, value: value)
                guard changed != remapped else { continue }
                fixture.defaults = changed
                #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
                    try routes.transportDefaults(for: binding)
                }
                #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
                    try SilentRoutes(endpoints: binding.endpoints, defaults: defaults, observe: fixture.observation)
                }
                #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
                    try live.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
                }
            }
        }
    }
}

@Test func t40PhysicalTransportGuardRejectsSubstitutedAWithReusedID() throws {
    for reusedID in [UInt32(10), 100] {
        let fixture = RecoveryTransportDefaultsFixture()
        fixture.defaults = .init(input: 10, output: 12, systemOutput: 92)
        let routes = try fixture.recoveryRoutes()
        fixture.loseA()
        fixture.defaults = .init(input: 90, output: 91, systemOutput: 92)
        #expect(try routes.sample(.loss) == .missingA)
        fixture.returnA()
        fixture.defaults = .init(input: 100, output: 102, systemOutput: 92)
        guard case .idle(let binding) = try routes.sample(.reconnected) else {
            Issue.record("Expected an idle binding before substituting A")
            return
        }
        fixture.inventory.removeAll { $0.uid == fixture.endpoints["aInput"]!.uid }
        fixture.inventory.append(fixture.returned("aInput", id: reusedID, uid: "substitute"))
        #expect(throws: SilentRoutes.Blocked.deviceChanged) {
            try routes.transportDefaults(for: binding)
        }
    }
}

@Test func t40PhysicalTransportPinsSelectedTupleAndInventory() throws {
    let fixture = RecoveryTransportDefaultsFixture()
    fixture.defaults = .init(input: 11, output: 13, systemOutput: 12)
    let routes = try fixture.recoveryRoutes()
    guard case .idle(let original) = try routes.sample() else {
        Issue.record("Expected strict idle")
        return
    }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.transportDefaults(for: original) }
    fixture.loseA()
    #expect(try routes.sample(.loss) == .missingA)
    fixture.returnA()
    fixture.defaults = .init(input: 100, output: 102, systemOutput: 102)
    guard case .idle(let binding) = try routes.sample(.reconnected) else {
        Issue.record("Expected reconnected idle")
        return
    }
    let read = try routes.transportDefaults(for: binding)
    fixture.defaults = .init(input: 11, output: 13, systemOutput: 13)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.transportDefaults(for: binding) }
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try read() }
    fixture.defaults = binding.defaults!
    fixture.inventory.removeAll { $0.uid == fixture.endpoints["bOutput"]!.uid }
    fixture.inventory.append(fixture.returned("bOutput", id: 13, uid: "substitute"))
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try routes.transportDefaults(for: binding) }
    #expect(try read() == binding.defaults)
}

@Test func t40PhysicalTransportGuardRejectsDefaultDriftAtAndAfterConstruction() throws {
    for slot in 0..<3 {
        for value in [UInt32(0), UInt32(99)] {
            for changeBeforeConstruction in [true, false] {
                let fixture = RecoveryTransportDefaultsFixture()
                let routes = try fixture.recoveryRoutes()
                // Each accepted inventory represents one of the two warmup generations.
                for _ in 0..<2 {
                    guard case .idle(let binding) = try routes.sample() else {
                        Issue.record("Expected an idle recovery binding")
                        return
                    }
                    if changeBeforeConstruction {
                        fixture.defaults = fixture.changed(slot: slot, value: value)
                        #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
                            try SilentRoutes(
                                endpoints: binding.endpoints, defaults: routes.checkedDefaults,
                                observe: fixture.observation)
                        }
                    } else {
                        let guardRoutes = try SilentRoutes(
                            endpoints: binding.endpoints, defaults: routes.checkedDefaults,
                            observe: fixture.observation)
                        fixture.defaults = fixture.changed(slot: slot, value: value)
                        #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
                            try guardRoutes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
                        }
                    }
                    fixture.defaults = AudioDefaults(input: 90, output: 91, systemOutput: 92)
                }
            }
        }
    }
}
