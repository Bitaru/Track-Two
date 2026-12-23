import CoreAudio
import Testing

@testable import LabControl

final class StartupAlertFallbackFixture {
    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    let original: [Endpoint]
    var devices: [Endpoint]
    var defaults = AudioDefaults(input: 10, output: 12, systemOutput: 13)
    var uid: String? = "private-built-in-uid"
    var live = true
    var failDefaults = false
    var failInventory = false
    var onObserve: ((Endpoint, Bool) -> Void)?
    var onVerify: (() -> Void)?
    var time = 0.0
    var events: [String] = []
    var verified: [(UInt32, String)] = []
    let probe = StartupRouteProbe(isBuiltIn: { $0 == 90 || $0 == 91 }, profile: { _ in .unknown })

    init() {
        let values = (0..<4).map { index in
            Endpoint(uid: "private-selected-\(index)", deviceID: UInt32(10 + index), name: "private-name",
                     transport: kAudioDeviceTransportTypeBluetooth,
                     inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
        }
        original = values
        devices = values
    }

    var endpoints: [String: Endpoint] { Dictionary(uniqueKeysWithValues: zip(roles, original)) }

    func recovery() throws -> RecoveryRoutes {
        let recovery = try RecoveryRoutes(
            endpoints: endpoints, inventory: {
                if self.failInventory { throw RecoveryDefaultsError.unavailable }
                return self.devices
            }, defaults: {
                if self.failDefaults { throw RecoveryDefaultsError.unavailable }
                return self.defaults
            }, builtInUID: { id, input in
                !input && (id == 90 || id == 91) ? self.uid : nil
            }, observe: { endpoint, input in
                self.onObserve?(endpoint, input)
                return .init(uid: endpoint.uid, alive: true, transport: endpoint.transport,
                      rate: 44_100, channels: input ? 1 : 2, busy: false)
            })
        recovery.verifyAlert = { id, uid in
            self.verified.append((id, uid))
            guard self.live else { throw RecoveryRouteFault.alertUnverified }
            guard self.uid == uid else { throw RecoveryRouteFault.alertIdentity }
            self.onVerify?()
        }
        return recovery
    }

    func routes(_ recovery: RecoveryRoutes, enabled: Bool = true, begin: Bool = true) throws -> SilentRoutes {
        let routes = try recovery.initialTransportRoutes(
            endpoints: endpoints, probe: probe, allowAlertFallback: enabled)
        if begin {
            routes.beginBridgeDefaults(now: { self.time }, event: { self.events.append($0) }, recovery: true)
        }
        return routes
    }

    func move() { defaults = .init(input: 10, output: 12, systemOutput: 90) }

    func inspect(_ routes: SilentRoutes, _ instant: Double, aInput: Bool = false,
                 bInput: Bool = true, aOutput: Bool = false, bOutput: Bool = false) throws {
        time = instant
        _ = try routes.inspect(aInput: aInput, bInput: bInput, aOutput: aOutput, bOutput: bOutput)
    }

    func stable(_ routes: SilentRoutes) throws {
        move()
        for instant in [0.455, 0.655, 0.855, 0.956] { try inspect(routes, instant) }
    }

    func remap() {
        devices = original.enumerated().map { index, endpoint in
            Endpoint(uid: endpoint.uid, deviceID: UInt32(20 + index), name: endpoint.name,
                     transport: endpoint.transport, inputChannels: endpoint.inputChannels,
                     outputChannels: endpoint.outputChannels)
        }
        defaults = .init(input: 20, output: 22, systemOutput: 90)
    }
}
