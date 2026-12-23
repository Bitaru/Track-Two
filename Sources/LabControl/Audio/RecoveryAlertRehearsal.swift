import Foundation

extension RecoveryRehearsalFixture {
    func configureAlertRead() {
        guard fault == "alertRead", let routes = inventoryRoutes else { return }
        routes.verifyAlert = { [unowned self] _, _ in
            if self.alertBStartedAt != nil { throw RecoveryRouteFault.alertRead(selector: 42, status: -7) }
        }
    }

    func alertWarmupDefaults(elapsed: Double, endpoints: [String: Endpoint]) -> AudioDefaults {
        let bInput = endpoints["bInput"]!.deviceID
        let bOutput = endpoints["bOutput"]!.deviceID
        var alerts: UInt32 = 90
        if elapsed >= 0.44 {
            if alertMovedAt == nil { alertMovedAt = clock }
            alerts = bOutput
        }
        alerts = alertTimedValue(elapsed: elapsed, bOutput: bOutput, current: alerts)
        guard elapsed >= 0.2 else { return .init(input: bInput, output: bOutput, systemOutput: alerts) }
        return alertDriftDefaults(endpoints: endpoints, alerts: alerts)
    }

    private func alertTimedValue(elapsed: Double, bOutput: UInt32, current: UInt32) -> UInt32 {
        switch fault {
        case "alertLate": return elapsed >= 2.8 ? bOutput : 90
        case "alertChurning" where elapsed >= 0.44:
            return Int(elapsed / 0.1).isMultiple(of: 2) ? bOutput : 90
        case "alertPostCommit" where alertCommittedAt != nil: return 90
        case "alertCleanup" where splitCleanup: return 90
        case "alertFinal" where alertFinalCheck: return 90
        default: return current
        }
    }

    private func alertDriftDefaults(endpoints: [String: Endpoint], alerts: UInt32) -> AudioDefaults {
        let aInput = endpoints["aInput"]!.deviceID
        let aOutput = endpoints["aOutput"]!.deviceID
        let bInput = endpoints["bInput"]!.deviceID
        let bOutput = endpoints["bOutput"]!.deviceID
        switch fault {
        case "alertMicDrift": return .init(input: aInput, output: bOutput, systemOutput: alerts)
        case "alertMediaDrift": return .init(input: bInput, output: aOutput, systemOutput: alerts)
        case "alertCombinedDrift": return .init(input: aInput, output: aOutput, systemOutput: alerts)
        case "alertZero": return .init(input: bInput, output: bOutput, systemOutput: 0)
        case "alertUnrelated": return .init(input: bInput, output: bOutput, systemOutput: 91)
        default: return .init(input: bInput, output: bOutput, systemOutput: alerts)
        }
    }
}
