import Foundation

extension RecoveryRoutes {
    func initialTransportRoutes(
        endpoints: [String: Endpoint], probe: StartupRouteProbe, allowAlertFallback: Bool = false
    ) throws -> SilentRoutes {
        let resolved = try resolve()
        guard roles.allSatisfy({
            resolved[$0]?.uid == endpoints[$0]?.uid && resolved[$0]?.deviceID == endpoints[$0]?.deviceID
                && resolved[$0] != nil
        }) else { throw SilentRoutes.Blocked.deviceChanged }
        let fallbackEligible = allowAlertFallback
            && initialDefaults.input == selected[0].deviceID
            && initialDefaults.output == selected[2].deviceID
            && initialDefaults.systemOutput == selected[3].deviceID
        let reader: () throws -> AudioDefaults = { [self] in
            let current = try defaults()
            if let fallback = initialAlertFallback {
                recordFallbackViolation(current, fallback: fallback, resolved: endpoints, actualUID: nil)
                try validateInitialAlertFallback(current, fallback: fallback, resolved: resolve(), remapping: false)
            }
            return current
        }
        let routes = try SilentRoutes(endpoints: endpoints, defaults: reader, observe: observe)
        guard routes.initialDefaults == recoveryDefaults, recoveryDefaults == initialDefaults else {
            throw SilentRoutes.Blocked.defaultsChanged
        }
        routes.startupProbe = probe
        if fallbackEligible {
            configureInitialAlertFallback(routes, endpoints: endpoints, probe: probe)
        } else {
            configureInitialAlignment(routes, resolved: resolved, probe: probe)
        }
        return routes
    }

    private func configureInitialAlignment(
        _ routes: SilentRoutes, resolved: [String: Endpoint], probe: StartupRouteProbe
    ) {
        var validated: AudioDefaults?
        routes.validateAlignment = { [weak self] candidate in
            validated = nil
            guard let self else { throw SilentRoutes.Blocked.defaultsChanged }
            let original = self.initialDefaults
            guard self.recoveryDefaults == original, probe.isBuiltIn(original.systemOutput),
                !self.selected.contains(where: { $0.deviceID == original.systemOutput }),
                candidate.input == original.input, candidate.output == original.output,
                candidate.systemOutput == original.output,
                self.selected[0...1].contains(where: { $0.deviceID == original.input }),
                self.selected[2...3].contains(where: { $0.deviceID == original.output }),
                try self.defaults() == candidate
            else { throw SilentRoutes.Blocked.defaultsChanged }
            validated = candidate
        }
        routes.commitAlignment = { [weak self] candidate in
            guard let self else { throw SilentRoutes.Blocked.defaultsChanged }
            let original = self.initialDefaults
            guard validated == candidate, self.recoveryDefaults == original, candidate.input == original.input,
                candidate.output == original.output, candidate.systemOutput == original.output,
                !self.selected.contains(where: { $0.deviceID == original.systemOutput }),
                self.selected[0...1].contains(where: { $0.deviceID == original.input }),
                self.selected[2...3].contains(where: { $0.deviceID == original.output })
            else { throw SilentRoutes.Blocked.defaultsChanged }
            validated = nil
            self.recoveryDefaults = candidate
            self.observedDefaults = self.projectDefaults(candidate, resolved: resolved).roles
        }
    }

    private func verifyInitialFallback(
        _ candidate: AudioDefaults, probe: StartupRouteProbe
    ) throws -> (id: UInt32, uid: String) {
        guard candidate.input == initialDefaults.input, candidate.output == initialDefaults.output,
            candidate.systemOutput > 1, probe.isBuiltIn(candidate.systemOutput),
            !selected.contains(where: { $0.deviceID == candidate.systemOutput }),
            let uid = builtInUID(candidate.systemOutput, false), !uid.isEmpty,
            !selected.contains(where: { $0.uid == uid })
        else { throw SilentRoutes.Blocked.defaultsChanged }
        let fallback = (id: candidate.systemOutput, uid: uid)
        try validateInitialAlertFallback(candidate, fallback: fallback, resolved: resolve(), remapping: false)
        return fallback
    }

    private func configureInitialAlertFallback(
        _ routes: SilentRoutes, endpoints: [String: Endpoint], probe: StartupRouteProbe
    ) {
        var observed: (id: UInt32, uid: String)?
        var validated: AudioDefaults?
        routes.observeAlertFallback = { candidate in
            validated = nil
            guard self.initialAlertFallback == nil else { throw SilentRoutes.Blocked.defaultsChanged }
            let fallback = try self.verifyInitialFallback(candidate, probe: probe)
            if let observed, observed.id != fallback.id || observed.uid != fallback.uid {
                throw SilentRoutes.Blocked.defaultsChanged
            }
            observed = fallback
        }
        routes.validateAlignment = { candidate in
            validated = nil
            guard self.initialAlertFallback == nil, self.recoveryDefaults == self.initialDefaults,
                let observed else { throw SilentRoutes.Blocked.defaultsChanged }
            let fallback = try self.verifyInitialFallback(candidate, probe: probe)
            guard fallback.id == observed.id, fallback.uid == observed.uid,
                try self.defaults() == candidate
            else { throw SilentRoutes.Blocked.defaultsChanged }
            let resolved = try self.resolve()
            guard self.roles.allSatisfy({
                resolved[$0]?.uid == endpoints[$0]?.uid && resolved[$0]?.deviceID == endpoints[$0]?.deviceID
            }) else { throw SilentRoutes.Blocked.deviceChanged }
            try self.validateInitialAlertFallback(candidate, fallback: observed, resolved: resolved, remapping: false)
            guard try self.defaults() == candidate else { throw SilentRoutes.Blocked.defaultsChanged }
            validated = candidate
        }
        routes.commitAlignment = { candidate in
            guard validated == candidate, let observed, self.initialAlertFallback == nil,
                self.recoveryDefaults == self.initialDefaults, candidate.systemOutput == observed.id
            else { throw SilentRoutes.Blocked.defaultsChanged }
            validated = nil
            self.initialAlertFallback = observed
            self.recoveryDefaults = candidate
            self.originalSplitPair = nil
            self.initialSwitchEligible = false
            self.observedDefaults = .init(microphone: .pairA, playback: .pairA, alerts: .builtIn)
        }
    }

    func validateWakeFallbackSample(
        _ current: AudioDefaults, fallback: (id: UInt32, uid: String), resolved: [String: Endpoint]
    ) throws {
        try validateInitialAlertFallback(current, fallback: fallback, resolved: resolved, remapping: true)
        let latest = try resolve()
        recordFallbackViolation(current, fallback: fallback, resolved: latest, actualUID: nil)
        guard !initialAlertFallbackViolated,
            !latest.values.contains(where: { $0.deviceID == fallback.id || $0.uid == fallback.uid })
        else { throw SilentRoutes.Blocked.defaultsChanged }
        for role in roles {
            if role == "bInput" || role == "bOutput", latest[role] == nil { continue }
            guard latest[role]?.deviceID == resolved[role]?.deviceID,
                latest[role]?.uid == resolved[role]?.uid
            else { throw SilentRoutes.Blocked.deviceChanged }
        }
        if latest["bInput"] == nil || latest["bOutput"] == nil {
            throw RecoveryWakeMissingOther()
        }
    }

    private func recordFallbackViolation(
        _ current: AudioDefaults, fallback: (id: UInt32, uid: String),
        resolved: [String: Endpoint], actualUID: String?
    ) {
        let wrongInput = resolved["aInput"].map {
            current.input > 1 && current.input != $0.deviceID
        } ?? false
        let wrongOutput = resolved["aOutput"].map {
            current.output > 1 && current.output != $0.deviceID
        } ?? false
        if current.systemOutput > 1 && current.systemOutput != fallback.id
            || actualUID != nil && actualUID != fallback.uid || wrongInput || wrongOutput {
            if initialAlertFallback != nil { initialAlertFallbackViolated = true }
        }
    }

    func validateInitialAlertFallback(
        _ current: AudioDefaults, fallback: (id: UInt32, uid: String),
        resolved: [String: Endpoint], remapping: Bool
    ) throws {
        let actualUID = builtInUID(fallback.id, false)
        recordFallbackViolation(current, fallback: fallback, resolved: resolved, actualUID: actualUID)
        guard current.systemOutput == fallback.id, actualUID == fallback.uid,
            fallback.id > 1, !fallback.uid.isEmpty,
            !resolved.values.contains(where: { $0.deviceID == fallback.id || $0.uid == fallback.uid }),
            !selected.contains(where: { $0.deviceID == fallback.id || $0.uid == fallback.uid })
        else { throw SilentRoutes.Blocked.defaultsChanged }
        for index in roles.indices {
            guard let endpoint = resolved[roles[index]] else {
                if remapping && (index == 1 || index == 3) { continue }
                throw SilentRoutes.Blocked.defaultsChanged
            }
            guard endpoint.uid == selected[index].uid,
                remapping || endpoint.deviceID == selected[index].deviceID
            else { throw SilentRoutes.Blocked.defaultsChanged }
        }
        guard current.input == resolved["aInput"]?.deviceID,
            current.output == resolved["aOutput"]?.deviceID
        else { throw SilentRoutes.Blocked.defaultsChanged }
        if let verifyAlert {
            do {
                try verifyAlert(fallback.id, fallback.uid)
            } catch RecoveryRouteFault.alertIdentity {
                if initialAlertFallback != nil { initialAlertFallbackViolated = true }
                throw RecoveryRouteFault.alertIdentity
            }
        }
    }

}
