import Foundation

struct RecoveryDefaultsObservation {
    let roles: RecoveryDefaultRoles
    let alertUID: String?
}

extension RecoveryRoutes {
    func originalPair(resolved: [String: Endpoint]) -> Int? {
        guard roles.indices.allSatisfy({ resolved[roles[$0]]?.deviceID == selected[$0].deviceID }),
            [selected[2].deviceID, selected[3].deviceID].contains(initialDefaults.systemOutput)
        else { return nil }
        for index in 0...1 where initialDefaults.input == selected[index].deviceID
            && initialDefaults.output == selected[index + 2].deviceID {
            return index
        }
        return nil
    }

    func splitAlertUID(
        _ current: AudioDefaults, resolved: [String: Endpoint], observation: RecoveryDefaultsObservation
    ) -> String? {
        guard observation.roles.alerts == .builtIn, let uid = observation.alertUID,
            splitAlertEligible(current, resolved: resolved)
        else { return nil }
        return uid
    }

    func splitAlertEligible(_ current: AudioDefaults, resolved: [String: Endpoint]) -> Bool {
        guard let pair = originalSplitPair, roles.allSatisfy({ resolved[$0] != nil }),
            let input = resolved[roles[1 - pair]], let output = resolved[roles[3 - pair]],
            current.input == input.deviceID, current.output == output.deviceID,
            current.input != initialDefaults.input, current.output != initialDefaults.output,
            !resolved.values.contains(where: { $0.deviceID == current.systemOutput }),
            !selected.contains(where: { $0.deviceID == current.systemOutput })
        else { return false }
        return true
    }

    func projectDefaults(_ current: AudioDefaults, resolved: [String: Endpoint]) -> RecoveryDefaultsObservation {
        func role(_ id: UInt32, input: Bool) -> (RecoveryDefaultRole, String?) {
            guard id > 1 else { return (.unavailable, nil) }
            let keys = input ? ["aInput", "bInput"] : ["aOutput", "bOutput"]
            if resolved[keys[0]]?.deviceID == id { return (.pairA, nil) }
            if resolved[keys[1]]?.deviceID == id { return (.pairB, nil) }
            guard !resolved.values.contains(where: { $0.deviceID == id }),
                !selected.contains(where: { $0.deviceID == id }) else { return (.other, nil) }
            guard let uid = builtInUID(id, input), !uid.isEmpty,
                !selected.contains(where: { $0.uid == uid }) else { return (.other, nil) }
            return (.builtIn, uid)
        }
        let alerts = role(current.systemOutput, input: false)
        return .init(
            roles: .init(
                microphone: role(current.input, input: true).0,
                playback: role(current.output, input: false).0, alerts: alerts.0),
            alertUID: alerts.1)
    }

    static func stableBinding(
        _ presence: RecoveryPresence?, stable: inout RecoveryBinding?, since: inout Double, now: Double
    ) -> RecoveryBinding? {
        guard case .idle(let binding) = presence else {
            stable = nil
            return nil
        }
        if stable != binding {
            stable = binding
            since = now
        }
        return now - since >= 0.5 ? binding : nil
    }
}
