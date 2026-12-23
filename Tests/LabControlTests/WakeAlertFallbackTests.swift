import CoreAudio
import Testing

@testable import LabControl

private final class WakeFallbackFixture {
    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    let original: [Endpoint]
    var devices: [Endpoint]
    var defaults = AudioDefaults(input: 10, output: 12, systemOutput: 13)
    var uid: String? = "private-built-in-uid"
    var live = true
    var failRead = false
    var readCount = 0
    var onRead: ((Int) -> Void)?

    init() {
        let values = (0..<4).map { index in
            Endpoint(uid: "endpoint\(index)", deviceID: UInt32(10 + index), name: "endpoint",
                     transport: kAudioDeviceTransportTypeBluetooth,
                     inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
        }
        original = values
        devices = values
    }

    func routes() throws -> RecoveryRoutes {
        let routes = try RecoveryRoutes(
            endpoints: Dictionary(uniqueKeysWithValues: zip(roles, original)),
            inventory: { self.devices }, defaults: {
                if self.failRead { throw SilentRoutes.Blocked.deviceChanged }
                self.readCount += 1
                self.onRead?(self.readCount)
                return self.defaults
            }, builtInUID: { id, input in id == 90 && !input ? self.uid : nil },
            observe: { endpoint, input in
                .init(uid: endpoint.uid, alive: true, transport: endpoint.transport,
                      rate: 44_100, channels: input ? 1 : 2, busy: false)
            })
        routes.verifyAlert = { _, uid in
            guard self.live, self.uid == uid else { throw RecoveryRouteFault.alertUnverified }
        }
        return routes
    }

    func remap(_ index: Int, id: UInt32, uid: String? = nil, input: Int? = nil, output: Int? = nil,
               transport: UInt32? = nil) {
        let old = original[index]
        devices[index] = Endpoint(uid: uid ?? old.uid, deviceID: id, name: old.name,
                                  transport: transport ?? old.transport,
                                  inputChannels: input ?? old.inputChannels,
                                  outputChannels: output ?? old.outputChannels)
    }

    func wake(remapped: Bool = false) {
        if remapped {
            for index in 0..<4 { remap(index, id: UInt32(20 + index)) }
        }
        defaults = .init(input: remapped ? 20 : 10, output: remapped ? 22 : 12, systemOutput: 90)
    }
}

@Test func t40WakeAlertFallbackAcceptsOriginalAndRemappedIdentities() throws {
    for remapped in [false, true] {
        let fixture = WakeFallbackFixture()
        let routes = try fixture.routes()
        guard case .idle = try routes.sample(.strict) else { Issue.record("Expected initial idle"); return }
        fixture.wake(remapped: remapped)
        guard case .idle(let binding) = try routes.sample(.woken) else {
            Issue.record("Expected wake fallback idle"); return
        }
        #expect(binding.wakeAlertFallbackUID == fixture.uid)
        #expect(binding.splitAlertUID == nil && !binding.switchedToB)
        #expect(binding.deviceIDs == (remapped ? [20, 21, 22, 23] : [10, 11, 12, 13]))
        #expect(routes.observedDefaults == .init(microphone: .pairA, playback: .pairA, alerts: .builtIn))
        let reader = try routes.transportDefaults(for: binding, wake: true)
        #expect(try reader() == fixture.defaults)
        var changed = binding
        changed.wakeAlertFallbackUID = "different"
        #expect(changed != binding)
        fixture.uid = "replacement"
        #expect(throws: (any Error).self) { try reader() }
    }
}

@Test func t40WakeAlertFallbackRequiresInitialProofAndWakePurpose() throws {
    let noProof = WakeFallbackFixture()
    let unproven = try noProof.routes()
    noProof.wake()
    #expect(throws: (any Error).self) { try unproven.sample(.woken) }
    let reconnect = WakeFallbackFixture()
    let routes = try reconnect.routes()
    _ = try routes.sample(.strict)
    reconnect.wake()
    #expect(throws: (any Error).self) { try routes.sample(.reconnected) }
    for initial in [AudioDefaults(input: 10, output: 12, systemOutput: 12),
                    AudioDefaults(input: 10, output: 13, systemOutput: 12)] {
        let fixture = WakeFallbackFixture()
        fixture.defaults = initial
        let checked = try fixture.routes()
        _ = try checked.sample(.strict)
        fixture.wake()
        #expect(throws: (any Error).self) { try checked.sample(.woken) }
    }
}

@Test func t40WakeAlertFallbackPreservesExistingSplitPolicy() throws {
    let fixture = WakeFallbackFixture()
    fixture.defaults = .init(input: 11, output: 13, systemOutput: 13)
    let routes = try fixture.routes()
    _ = try routes.sample(.strict)
    fixture.wake()
    guard case .idle(let binding) = try routes.sample(.woken) else {
        Issue.record("Expected split wake idle"); return
    }
    #expect(binding.splitAlertUID == fixture.uid)
    #expect(binding.wakeAlertFallbackUID == nil && !binding.switchedToB)
    #expect(try routes.transportDefaults(for: binding, wake: true)() == fixture.defaults)
}

@Test func t40WakeAlertFallbackWaitsForKnownAlertDefault() throws {
    for temporary in [UInt32(0), 91] {
        let fixture = WakeFallbackFixture()
        let routes = try fixture.routes()
        _ = try routes.sample(.strict)
        fixture.defaults = .init(input: 10, output: 12, systemOutput: temporary)
        #expect(throws: RecoveryDefaultsMismatch.self) { try routes.sample(.woken) }
        fixture.wake()
        guard case .idle(let binding) = try routes.sample(.woken) else {
            Issue.record("Expected stable built-in wake idle"); continue
        }
        #expect(binding.wakeAlertFallbackUID == fixture.uid && binding.splitAlertUID == nil)
        routes.pinWake(binding)
        fixture.defaults = .init(input: 10, output: 12, systemOutput: temporary)
        if temporary == 0 {
            #expect(throws: RecoveryRouteFault.self) { try routes.sample(.woken) }
        } else {
            #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.sample(.woken) }
            fixture.wake()
            #expect(throws: RecoveryRouteFault.alertIneligible) { try routes.sample(.woken) }
        }
    }
}

@Test func t40WakeAlertFallbackDoesNotReclassifyExistingBuiltInOrigin() throws {
    let fixture = WakeFallbackFixture()
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 90)
    let routes = try fixture.routes()
    _ = try routes.sample(.strict)
    guard case .idle(let binding) = try routes.sample(.woken) else {
        Issue.record("Expected original wake"); return
    }
    #expect(binding.wakeAlertFallbackUID == nil)
}

@Test func t40WakeAlertFallbackPinsApprovalTransportAndCleanup() throws {
    for fault in 0..<3 {
        let fixture = WakeFallbackFixture()
        let routes = try fixture.routes()
        _ = try routes.sample(.strict)
        fixture.wake(remapped: true)
        guard case .idle(let binding) = try routes.sample(.woken) else {
            Issue.record("Expected wake fallback idle"); return
        }
        routes.pinWake(binding)
        let reader = try routes.transportDefaults(for: binding, wake: true)
        switch fault {
        case 0: fixture.defaults = .init(input: 20, output: 22, systemOutput: 23)
        case 1: fixture.uid = "replacement"
        default: fixture.remap(1, id: 24)
        }
        #expect(throws: (any Error).self) { try reader() }
        #expect(throws: (any Error).self) { try routes.transportDefaults(for: binding, wake: true) }
        #expect(throws: (any Error).self) { try routes.sample(.woken) }
    }
}

@Test func t40WakeAlertFallbackRejectsUnrelatedAndAmbiguousEndpoints() throws {
    for fault in 0..<6 {
        let fixture = WakeFallbackFixture()
        let routes = try fixture.routes()
        _ = try routes.sample(.strict)
        fixture.wake(remapped: true)
        switch fault {
        case 0: fixture.uid = nil
        case 1: fixture.uid = fixture.original[2].uid
        case 2: fixture.live = false
        case 3: fixture.remap(0, id: 20, uid: "replacement")
        case 4: fixture.devices.append(fixture.devices[0])
        default: fixture.remap(0, id: 20, input: 0)
        }
        do {
            let presence = try routes.sample(.woken)
            if case .idle = presence { Issue.record("Unexpected fallback admission for fault \(fault)") }
        } catch { }
    }
}

@Test func t40WakeAlertFallbackReusedNumbersFollowSelectedIdentities() throws {
    for selectedB in [false, true] {
        for ids: [UInt32] in [[20, 10, 22, 12], [11, 10, 13, 12]] {
            let fixture = WakeFallbackFixture()
            fixture.defaults = selectedB
                ? .init(input: 11, output: 13, systemOutput: 12)
                : .init(input: 10, output: 12, systemOutput: 13)
            let routes = try fixture.routes()
            guard case .idle = try routes.sample(.strict) else {
                Issue.record("Expected original idle"); continue
            }
            for index in 0..<4 { fixture.remap(index, id: ids[index]) }
            fixture.defaults = .init(input: ids[selectedB ? 1 : 0], output: ids[selectedB ? 3 : 2],
                                     systemOutput: 90)
            guard case .idle(let binding) = try routes.sample(.woken) else {
                Issue.record("Expected fallback idle"); continue
            }
            #expect(binding.deviceIDs == ids && binding.wakeAlertFallbackUID == fixture.uid)
            routes.pinWake(binding)
            #expect(try routes.transportDefaults(for: binding, wake: true)() == fixture.defaults)
        }
    }
}

@Test func t40WakeAlertFallbackReusedNumbersRejectIdentityFaults() throws {
    for fault in 0..<8 {
        let fixture = WakeFallbackFixture()
        fixture.defaults = .init(input: 11, output: 13, systemOutput: 12)
        let routes = try fixture.routes()
        _ = try routes.sample(.strict)
        for (index, id) in [UInt32(20), 10, 22, 12].enumerated() { fixture.remap(index, id: id) }
        fixture.defaults = .init(input: 10, output: 12, systemOutput: 90)
        t40WakeAlertFallbackApplyIdentityFault(fault, fixture: fixture)
        do {
            if case .idle = try routes.sample(.woken) {
                Issue.record("Unexpected reused-identity admission for fault \(fault)")
            }
        } catch { }
    }
}

private func t40WakeAlertFallbackApplyIdentityFault(_ fault: Int, fixture: WakeFallbackFixture) {
    switch fault {
    case 0: fixture.remap(1, id: 10, uid: "replacement")
    case 1: fixture.remap(0, id: 20, uid: "replacement")
    case 2: fixture.remap(0, id: 10)
    case 3:
        let old = fixture.original[0]
        fixture.devices.append(Endpoint(uid: "alias", deviceID: 20, name: old.name,
                                        transport: old.transport, inputChannels: 1, outputChannels: 0))
    case 4: fixture.remap(1, id: 10, transport: kAudioDeviceTransportTypeBuiltIn)
    case 5: fixture.remap(1, id: 10, input: 0)
    case 6: fixture.defaults = .init(input: 20, output: 12, systemOutput: 90)
    default:
        fixture.readCount = 0
        fixture.onRead = { count in if count == 2 { fixture.remap(0, id: 21) } }
    }
}

@Test func t40WakeAlertFallbackRejectsReadRoleAndLateMappingDrift() throws {
    for fault in 0..<4 {
        let fixture = WakeFallbackFixture()
        let routes = try fixture.routes()
        _ = try routes.sample(.strict)
        fixture.wake(remapped: true)
        if fault == 0 { fixture.failRead = true }
        if fault == 1 { fixture.defaults = .init(input: 21, output: 22, systemOutput: 90) }
        if fault == 2 { fixture.defaults = .init(input: 20, output: 23, systemOutput: 90) }
        if fault == 3 {
            fixture.readCount = 0
            fixture.onRead = { count in if count == 2 { fixture.remap(3, id: 24) } }
        }
        #expect(throws: (any Error).self) { try routes.sample(.woken) }
    }
}
