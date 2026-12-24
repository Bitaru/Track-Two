extension SilentRoutes {
    func checkReleaseDefaults() throws {
        defaultFailure = nil
        do {
            try checkCurrentDefaults()
        } catch {
            try playback?.readFailure(error)
            throw error
        }
    }

    func checkCurrentDefaults(bAlone: Bool = false) throws {
        let value = try readDefaults()
        guard let playback else {
            try checkDefaults(value, bAlone: bAlone)
            return
        }
        do {
            try playback.check(value)
        } catch {
            if defaultFailure == nil {
                defaultFailure = value == playback.committed
                    ? "unsettled" : defaultsMismatch(value, expected: playback.committed)
            }
            throw error
        }
    }

    func playbackValidateEndpoints(requireMedia: Bool = false, observationsValidated: Bool = false) throws {
        if !observationsValidated {
            for (index, endpoint) in endpoints.enumerated() {
                let value = try observe(endpoint, index < 2)
                let validChannels = index < 2 ? value.channels == 1 : value.channels > 0
                guard value.alive, value.uid == endpoint.uid, value.transport == endpoint.transport,
                    value.rate.isFinite, value.rate > 0, validChannels else {
                    routeFailure = "identity"
                    throw Blocked.deviceChanged
                }
            }
        }
        guard let probe = startupProbe, let playbackHidden else {
            routeFailure = "identity"
            throw Blocked.deviceChanged
        }
        for (index, endpoint) in endpoints.enumerated() {
            guard !probe.isBuiltIn(endpoint.deviceID), try !playbackHidden(endpoint.deviceID) else {
                routeFailure = "identity"
                throw Blocked.deviceChanged
            }
            if index >= 2 {
                let profile = probe.profile(endpoint.deviceID)
                guard profile == .media || (!requireMedia && profile == .voice) else {
                    routeFailure = "identity"
                    throw Blocked.deviceChanged
                }
            }
        }
    }
}
