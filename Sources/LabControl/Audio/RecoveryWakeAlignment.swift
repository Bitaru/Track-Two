import Foundation

extension RecoveryRoutes {
    func returningTransportRoutes(
        for binding: RecoveryBinding, wake: Bool, restarting: Bool = false, probe: StartupRouteProbe,
        observe: @escaping (Endpoint, Bool) throws -> SilentRoutes.Observation
    ) throws -> SilentRoutes {
        if restarting {
            return try restartTransportRoutes(for: binding, wake: wake, probe: probe, observe: observe)
        }
        guard wake, let uid = binding.splitAlertUID, let expected = binding.defaults else {
            let reader = try transportDefaults(for: binding, wake: wake)
            let routes = try SilentRoutes(endpoints: binding.endpoints, defaults: reader, observe: observe)
            if wake {
                routes.startupProbe = binding.wakeAlertFallbackUID == nil
                    ? probe : StartupRouteProbe(isBuiltIn: { _ in false }, profile: probe.profile)
            }
            return routes
        }
        guard acceptedWakeBinding == binding, !uid.isEmpty,
            !selected.contains(where: { $0.uid == uid })
        else { throw RecoveryRouteFault.alertIneligible }
        let resolved = try wakeResolved(binding)
        try validateWakeAlert(expected.systemOutput, uid: uid)
        guard splitAlertEligible(expected, resolved: resolved) else {
            throw RecoveryRouteFault.alertIneligible
        }
        let aligned = AudioDefaults(input: expected.input, output: expected.output, systemOutput: expected.output)
        func read(_ permitAlignment: Bool) throws -> AudioDefaults {
            _ = try wakeResolved(binding)
            let current = try recoveryRead { try defaults() }
            try validateWakeAlert(expected.systemOutput, uid: uid)
            let committed = self.alignedWake.flatMap { $0.original == binding ? $0.expected.defaults : nil }
            let target = committed ?? expected
            guard current == target || (committed == nil && permitAlignment && current == aligned) else {
                throw RecoveryRouteFault.mismatch(current, expected: target)
            }
            return current
        }
        _ = try read(false)
        let routes = try SilentRoutes(endpoints: binding.endpoints, defaults: { try read(true) }, observe: observe)
        guard routes.initialDefaults == expected else {
            throw RecoveryRouteFault.mismatch(routes.initialDefaults, expected: expected)
        }
        routes.startupProbe = StartupRouteProbe(
            isBuiltIn: { $0 == expected.systemOutput }, profile: probe.profile)
        configureWakeAlignment(routes, binding: binding, aligned: aligned, read: read)
        return routes
    }

    private func restartTransportRoutes(
        for binding: RecoveryBinding, wake: Bool, probe: StartupRouteProbe,
        observe: @escaping (Endpoint, Bool) throws -> SilentRoutes.Observation
    ) throws -> SilentRoutes {
        guard wake, let expected = binding.defaults else { throw SilentRoutes.Blocked.defaultsChanged }
        let original = alignedWake?.original ?? pinnedWakeBinding
        if binding.splitAlertUID != nil {
            guard let original, verifiedBinding(original) == binding,
                let uid = original.splitAlertUID, let originalDefaults = original.defaults
            else { throw RecoveryRouteFault.alertIneligible }
            let reader: () throws -> AudioDefaults = {
                _ = try self.wakeResolved(binding)
                try self.validateWakeAlert(originalDefaults.systemOutput, uid: uid)
                let current = try recoveryRead { try self.defaults() }
                guard current == expected else {
                    throw RecoveryRouteFault.mismatch(current, expected: expected)
                }
                return current
            }
            _ = try reader()
            let routes = try SilentRoutes(endpoints: binding.endpoints, defaults: reader, observe: observe)
            routes.startupProbe = probe
            routes.recoveryRestartFormats = binding.formats
            return routes
        }
        guard acceptedWakeBinding == binding else { throw SilentRoutes.Blocked.deviceChanged }
        let reader = try transportDefaults(for: binding, wake: true)
        let routes = try SilentRoutes(endpoints: binding.endpoints, defaults: reader, observe: observe)
        routes.startupProbe = binding.wakeAlertFallbackUID == nil
            ? probe : StartupRouteProbe(isBuiltIn: { _ in false }, profile: probe.profile)
        routes.recoveryRestartFormats = binding.formats
        return routes
    }

    private func configureWakeAlignment(
        _ routes: SilentRoutes, binding: RecoveryBinding, aligned: AudioDefaults,
        read: @escaping (Bool) throws -> AudioDefaults
    ) {
        var validated: AudioDefaults?
        routes.validateAlignment = { candidate in
            validated = nil
            guard candidate == aligned else { throw RecoveryRouteFault.mismatch(candidate, expected: aligned) }
            let current = try read(true)
            guard current == aligned else { throw RecoveryRouteFault.mismatch(current, expected: aligned) }
            validated = candidate
        }
        routes.commitAlignment = { candidate in
            guard candidate == aligned else { throw RecoveryRouteFault.mismatch(candidate, expected: aligned) }
            guard validated == candidate else { throw SilentRoutes.Blocked.defaultsChanged }
            validated = nil
            var committed = RecoveryBinding(endpoints: binding.endpoints, formats: binding.formats, defaults: aligned)
            committed.switchedToB = binding.switchedToB
            committed.splitAlertUID = binding.splitAlertUID
            self.alignedWake = (binding, committed)
        }
    }

    func transportDefaults(for binding: RecoveryBinding, wake: Bool = false) throws -> () throws -> AudioDefaults {
        guard let expected = binding.defaults else { throw SilentRoutes.Blocked.defaultsChanged }
        let resolved = try wakeResolved(binding)
        if let uid = binding.wakeAlertFallbackUID {
            return try wakeFallbackDefaults(
                binding, expected: expected, uid: uid, resolved: resolved, wake: wake)
        }
        if let uid = binding.splitAlertUID {
            let observation = projectDefaults(expected, resolved: resolved)
            guard wake, splitAlertUID(expected, resolved: resolved, observation: observation) == uid else {
                throw SilentRoutes.Blocked.defaultsChanged
            }
        } else {
            guard classifyDefaults(expected, resolved: resolved, exactRole: wake) != nil else {
                throw SilentRoutes.Blocked.defaultsChanged
            }
        }
        let reader: () throws -> AudioDefaults = {
            let current = try self.defaults()
            if wake, let fallback = self.initialAlertFallback {
                try self.validateInitialAlertFallback(
                    current, fallback: fallback, resolved: self.wakeResolved(binding), remapping: true)
            }
            guard Self.available(current), current == expected else {
                throw SilentRoutes.Blocked.defaultsChanged
            }
            if let uid = binding.splitAlertUID, self.builtInUID(current.systemOutput, false) != uid {
                throw SilentRoutes.Blocked.defaultsChanged
            }
            return current
        }
        _ = try reader()
        return reader
    }

    private func wakeFallbackDefaults(
        _ binding: RecoveryBinding, expected: AudioDefaults, uid: String,
        resolved: [String: Endpoint], wake: Bool
    ) throws -> () throws -> AudioDefaults {
        guard wake, binding.splitAlertUID == nil, !binding.switchedToB, acceptedWakeBinding == binding,
            pinnedWakeBinding == nil || pinnedWakeBinding == binding
        else { throw RecoveryRouteFault.alertIneligible }
        try validateWakeAlertFallback(expected, uid: uid, resolved: resolved)
        _ = try wakeResolved(binding)
        let reader: () throws -> AudioDefaults = {
            let current = try self.defaults()
            if current != expected && Self.available(current) { self.wakeAlertFallbackViolated = true }
            guard !self.wakeAlertFallbackViolated, current == expected, self.acceptedWakeBinding == binding,
                self.pinnedWakeBinding == nil || self.pinnedWakeBinding == binding
            else { throw SilentRoutes.Blocked.defaultsChanged }
            let latest = try self.wakeResolved(binding)
            try self.validateWakeAlertFallback(expected, uid: uid, resolved: latest)
            _ = try self.wakeResolved(binding)
            return current
        }
        _ = try reader()
        return reader
    }

    func pinWake(_ binding: RecoveryBinding) {
        if (binding.splitAlertUID != nil || binding.wakeAlertFallbackUID != nil)
            && acceptedWakeBinding == binding { pinnedWakeBinding = binding }
    }

    func sampleWake() throws -> RecoveryPresence {
        if let pinned = pinnedWakeBinding, pinned.wakeAlertFallbackUID != nil {
            guard !wakeAlertFallbackViolated, acceptedWakeBinding == pinned, alignedWake == nil else {
                throw RecoveryRouteFault.alertIneligible
            }
            let current = try defaults()
            if current != pinned.defaults && Self.available(current) { wakeAlertFallbackViolated = true }
            guard !wakeAlertFallbackViolated else { throw SilentRoutes.Blocked.defaultsChanged }
            return try sampleWakeAlertFallback(current, resolved: resolve(), pinned: pinned)
        }
        if alignedWake != nil || pinnedWakeBinding != nil { return try sampleAlignedWake() }
        return try sampleReconnected(wake: true)
    }

    func verifiedBinding(_ binding: RecoveryBinding) -> RecoveryBinding {
        guard let alignedWake, alignedWake.original == binding else { return binding }
        return alignedWake.expected
    }

    func sampleAlignedWake() throws -> RecoveryPresence {
        guard let originalBinding = alignedWake?.original ?? pinnedWakeBinding,
            let original = originalBinding.defaults, let uid = originalBinding.splitAlertUID
        else { throw RecoveryRouteFault.alertIneligible }
        let expectedBinding = alignedWake?.expected ?? originalBinding
        guard let expected = expectedBinding.defaults else { throw RecoveryRouteFault.alertIneligible }
        let resolved = try wakeResolved(originalBinding)
        func read() throws -> AudioDefaults {
            _ = try wakeResolved(originalBinding)
            let current = try recoveryRead { try defaults() }
            try validateWakeAlert(original.systemOutput, uid: uid)
            guard current == expected else { throw RecoveryRouteFault.mismatch(current, expected: expected) }
            return current
        }
        _ = try read()
        let result = try sampleChecked(resolved, defaults: read)
        _ = try read()
        guard case .idle(let binding) = result else { return result }
        var fresh = RecoveryBinding(endpoints: binding.endpoints, formats: binding.formats, defaults: expected)
        fresh.switchedToB = expectedBinding.switchedToB
        fresh.splitAlertUID = uid
        return .idle(fresh)
    }

    private func wakeResolved(_ binding: RecoveryBinding) throws -> [String: Endpoint] {
        let resolved = try resolve()
        guard roles.allSatisfy({
            resolved[$0] != nil && resolved[$0]?.uid == binding.endpoints[$0]?.uid
                && resolved[$0]?.deviceID == binding.endpoints[$0]?.deviceID
        }) else { throw SilentRoutes.Blocked.deviceChanged }
        return resolved
    }

    func validateWakeAlert(_ id: UInt32, uid: String) throws {
        if let verifyAlert {
            try verifyAlert(id, uid)
        } else {
            guard let actual = builtInUID(id, false) else { throw RecoveryRouteFault.alertUnverified }
            guard actual == uid else { throw RecoveryRouteFault.alertIdentity }
        }
    }
}
