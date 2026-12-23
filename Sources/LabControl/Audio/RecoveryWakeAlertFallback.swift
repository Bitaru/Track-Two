import Foundation

extension RecoveryRoutes {
    func wakeAlertFallbackCandidate(_ current: AudioDefaults, resolved: [String: Endpoint]) -> Bool {
        guard initialAlertFallback == nil, recoveryDefaults == initialDefaults, let pair = originalSplitPair,
            initialDefaults.input == selected[pair].deviceID, initialDefaults.output == selected[pair + 2].deviceID,
            initialDefaults.systemOutput == selected[3 - pair].deviceID,
            !resolved.values.contains(where: { $0.deviceID == current.systemOutput })
        else { return false }
        return (resolved[roles[pair]].map { $0.deviceID == current.input } ?? true)
            && (resolved[roles[pair + 2]].map { $0.deviceID == current.output } ?? true)
    }

    func wakeAlertFallbackUID(_ current: AudioDefaults, resolved: [String: Endpoint]) -> String? {
        guard wakeAlertFallbackCandidate(current, resolved: resolved), current.systemOutput > 1,
            let uid = builtInUID(current.systemOutput, false), !uid.isEmpty,
            !selected.contains(where: { $0.uid == uid }), !resolved.values.contains(where: { $0.uid == uid })
        else { return nil }
        return uid
    }

    func validateWakeAlertFallback(_ expected: AudioDefaults, uid: String, resolved: [String: Endpoint]) throws {
        let actualUID = builtInUID(expected.systemOutput, false)
        if pinnedWakeBinding?.wakeAlertFallbackUID != nil, let actualUID, actualUID != uid {
            wakeAlertFallbackViolated = true
        }
        guard !wakeAlertFallbackViolated, wakeAlertFallbackCandidate(expected, resolved: resolved), !uid.isEmpty,
            expected.systemOutput > 1, actualUID == uid,
            !selected.contains(where: { $0.uid == uid }),
            !resolved.values.contains(where: { $0.uid == uid })
        else { throw RecoveryRouteFault.alertIneligible }
        let latest = try resolve(uniqueOwners: true)
        for index in roles.indices {
            guard let endpoint = resolved[roles[index]], endpoint.uid == selected[index].uid,
                latest[roles[index]]?.uid == endpoint.uid, latest[roles[index]]?.deviceID == endpoint.deviceID
            else { throw SilentRoutes.Blocked.deviceChanged }
        }
        do {
            try validateWakeAlert(expected.systemOutput, uid: uid)
        } catch RecoveryRouteFault.alertIdentity {
            if pinnedWakeBinding?.wakeAlertFallbackUID != nil { wakeAlertFallbackViolated = true }
            throw RecoveryRouteFault.alertIdentity
        }
    }

    func sampleWakeAlertFallback(
        _ first: AudioDefaults, resolved: [String: Endpoint], uid verifiedUID: String? = nil,
        pinned: RecoveryBinding? = nil
    ) throws -> RecoveryPresence {
        if resolved["bInput"] == nil || resolved["bOutput"] == nil { return .missingOther }
        let missingA = [resolved["aInput"] == nil, resolved["aOutput"] == nil]
        if missingA.contains(true) { return missingA.allSatisfy({ $0 }) ? .missingA : .partial }
        guard let uid = verifiedUID ?? builtInUID(first.systemOutput, false), !uid.isEmpty else {
            throw RecoveryRouteFault.alertUnverified
        }
        if let pinned {
            if pinned.wakeAlertFallbackUID != uid { wakeAlertFallbackViolated = true }
            guard !wakeAlertFallbackViolated, pinned.defaults == first, pinned.wakeAlertFallbackUID == uid,
                pinned.splitAlertUID == nil, !pinned.switchedToB
            else { throw SilentRoutes.Blocked.defaultsChanged }
        }
        func read() throws -> AudioDefaults {
            let current = try defaults()
            if pinned != nil && current != first && Self.available(current) { wakeAlertFallbackViolated = true }
            guard !wakeAlertFallbackViolated, current == first else { throw SilentRoutes.Blocked.defaultsChanged }
            try validateWakeAlertFallback(first, uid: uid, resolved: resolved)
            let latest = try resolve()
            if latest["bInput"] == nil || latest["bOutput"] == nil { throw RecoveryWakeMissingOther() }
            if latest["aInput"] == nil || latest["aOutput"] == nil { throw RecoveryWakeMissingA() }
            guard roles.allSatisfy({ latest[$0]?.deviceID == resolved[$0]?.deviceID
                && latest[$0]?.uid == resolved[$0]?.uid
                && (pinned == nil || latest[$0]?.deviceID == pinned?.endpoints[$0]?.deviceID)
            }) else { throw SilentRoutes.Blocked.deviceChanged }
            return current
        }
        do {
            _ = try read()
            let result = try sampleChecked(resolved, defaults: read)
            _ = try read()
            guard case .idle(let binding) = result else { return result }
            var identity = RecoveryBinding(endpoints: binding.endpoints, formats: binding.formats, defaults: first)
            identity.wakeAlertFallbackUID = uid
            if let pinned, identity != pinned { throw SilentRoutes.Blocked.deviceChanged }
            acceptedWakeBinding = identity
            let role: RecoveryDefaultRole = originalSplitPair == 0 ? .pairA : .pairB
            observedDefaults = .init(microphone: role, playback: role, alerts: .builtIn)
            return .idle(identity)
        } catch is RecoveryWakeMissingOther {
            return .missingOther
        } catch is RecoveryWakeMissingA {
            return .partial
        }
    }
}

private struct RecoveryWakeMissingA: Error {}
