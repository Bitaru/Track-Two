import ConversationCore

/// One owner per run. Never infer Bluetooth link state from an audio session's stop callback.
final class RouteIsolation {
    struct Output: Equatable {
        let rate: Double
        let channels: Int
    }
    struct Profile: Equatable {
        let first: Output
        let second: Output
    }
    enum Blocked: String, Error {
        case deviceChanged = "The lab could not confirm the selected devices. Check the selection."
        case unstable = "The selected devices did not return to a stable idle state within eight seconds."
    }

    private let observe: () throws -> Profile?
    private var recovery = RouteRecovery<Profile>()

    init(observe: @escaping () throws -> Profile?) { self.observe = observe }

    static func bluetoothPair(_ endpoints: [String: Endpoint]) -> RouteIsolation? {
        guard let first = endpoints["aInput"], let second = endpoints["bInput"],
              first.isBluetooth, second.isBluetooth,
              let left = endpoints["aOutput"], let right = endpoints["bOutput"] else { return nil }
        return RouteIsolation {
            var idle = true
            for device in endpoints.values where try !device.isIdle() { idle = false }
            guard idle else { return nil }
            return try Profile(first: left.outputProfile(), second: right.outputProfile())
        }
    }

    @discardableResult
    func wait(now: () -> Double, sleep: (Double) -> Void, cancelled: () -> Bool,
              event: (String, String) throws -> Void) throws -> RouteRecovery<Profile>.Timing {
        let timing: RouteRecovery<Profile>.Timing
        do {
            timing = try recovery.wait(now: now, sleep: sleep, observe: {
                do { return try self.observe() } catch { throw Blocked.deviceChanged }
            }, cancelled: cancelled, progress: { try event("settling", "Waiting for both selected routes to idle.") })
        } catch RouteRecovery<Profile>.Failure.cancelled {
            throw IndependentCapture.Problem.cancelled
        } catch RouteRecovery<Profile>.Failure.unstable {
            throw Blocked.unstable
        }
        try event("idle", "Stable since \(timing.stableSinceSeconds) s. Guard ended at \(timing.waitSeconds) s.")
        return timing
    }
}
