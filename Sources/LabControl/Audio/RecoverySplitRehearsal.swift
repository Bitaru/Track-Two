import Foundation

extension RecoveryRehearsalFixture {
    func configureWakeOwner(_ owner: RecoveryAdapter, binding: RecoveryBinding) throws {
        guard generations == 2 else { return }
        if splitWake { activeAdapter = owner }
        if splitWake && (fault == "cleanupDrift" || alertAlignment) {
            owner.onInputStop = { _ in self.splitCleanup = true }
        }
        guard wakeDefaultSwitch || startupAlignment, let inventoryRoutes else { return }
        let pinned = try inventoryRoutes.transportDefaults(for: binding, wake: true)
        owner.defaults = { [weak owner] in
            self.pinnedDefaultReads += 1
            self.recordWakeWarmupDrift(owner)
            return try pinned()
        }
    }

    func splitDefaults(_ endpoints: [String: Endpoint]) -> AudioDefaults {
        let aInput = endpoints["aInput"]!.deviceID
        let bInput = endpoints["bInput"]!.deviceID
        let aOutput = endpoints["aOutput"]!.deviceID
        let bOutput = endpoints["bOutput"]!.deviceID
        guard waiting else { return .init(input: aInput, output: aOutput, systemOutput: bOutput) }
        let elapsed = wakeReturnAt.map { clock - $0 } ?? 0
        guard elapsed >= 0.35 else { return .init(input: aInput, output: aOutput, systemOutput: bOutput) }
        if wakeSwitchAt == nil { wakeSwitchAt = clock }
        if elapsed < 0.5 { switchedBeforeFull = true }
        splitReads += 1
        let unstable = (fault == "churning" && Int(elapsed / 0.1).isMultiple(of: 2))
            || (fault == "inconsistent" && splitReads.isMultiple(of: 2))
        if fault == "postReadyDrift" && rechecked {
            return .init(input: aInput, output: aOutput, systemOutput: bOutput)
        }
        if alertAlignment, let start = alertBStartedAt {
            return alertWarmupDefaults(elapsed: clock - start, endpoints: endpoints)
        }
        let input = fault == "partialMicrophone" || unstable ? aInput : bInput
        let output = fault == "partialPlayback" ? aOutput : bOutput
        let alerts: UInt32 = fault == "unrelatedAlerts" ? 91 : (fault == "selectedAlerts" ? aOutput : 90)
        return .init(input: input, output: output, systemOutput: alerts)
    }

    func splitBuiltInUID(_ id: UInt32, input: Bool) -> String? {
        guard splitWake, id == 90, !input else { return nil }
        splitUIDReads += 1
        if fault == "unknownAlerts" { return nil }
        if fault == "substitution" { return binding.endpoints["aOutput"]!.uid }
        if fault == "inconsistentUID" && splitUIDReads.isMultiple(of: 2) { return "replacement" }
        if fault == "restartSwap" && rechecked { return "replacement" }
        if fault == "warmupSwap", let owner = activeAdapter, owner.inputStarts > 0, owner.sinkStarts > 0 {
            return "replacement"
        }
        if fault == "cleanupDrift" && splitCleanup { return "replacement" }
        if fault == "alertMissing" && alertBStartedAt != nil { return nil }
        if fault == "alertChanged" && alertBStartedAt != nil { return "replacement" }
        if fault == "alertIdentityAndCleanup" && alertBStartedAt != nil {
            return splitCleanup ? nil : "replacement"
        }
        return "synthetic-built-in"
    }

    func splitMatched(_ measurement: RecoveryMeasurement) -> Bool {
        let before = RecoveryDefaultRoles(microphone: .pairA, playback: .pairA, alerts: .pairB)
        let after = RecoveryDefaultRoles(microphone: .pairB, playback: .pairB, alerts: .builtIn)
        guard let switched = wakeSwitchAt, let readyTime = readyEventAt,
            let accepted = events.firstIndex(of: "recoveryDefaults:acceptedSplitAlerts"),
            let ready = events.firstIndex(of: "recoveryStage:verificationReady"),
            let warmup = events.firstIndex(of: "recoveryStage:verificationWarmup"),
            let restored = events.firstIndex(of: "recoveryStage:restored")
        else { return false }
        return measurement.finding == .restored && measurement.armed && measurement.willSleep
            && measurement.didWake && measurement.verifiedReady
            && measurement.defaultsBeforeSleep == before && measurement.defaultsAfterWake == after
            && measurement.wakePolicy == .splitAlerts && measurement.first?.issue == nil
            && measurement.second?.issue == nil && measurement.first?.localStopSucceeded == true
            && measurement.second?.localStopSucceeded == true && matched && pinnedDefaultReads > 0
            && switchedBeforeFull && readyTime - switched >= 0.5
            && accepted < ready && ready < warmup && warmup < restored
            && events.filter { $0 == "recoveryDefaults:acceptedSplitAlerts" }.count == 1
            && !events.contains("recoveryDefaults:acceptedAtoB")
            && !events.contains("recoveryDefaults:accepted")
            && !events.contains("recoveryDefaults:changed")
    }
}
