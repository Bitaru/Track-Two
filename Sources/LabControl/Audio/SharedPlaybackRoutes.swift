import Foundation

// Starting the matching microphone can briefly stop the player's media output.
// Only the owner proven at release can return, within one observation window.
private struct PlayerTransition {
    let now: () -> Double
    let start: Double
    var sawIdle = false

    var fresh: Bool { (0...0.25).contains(now() - start) }
}

extension SilentRoutes {
    func clearMediaReturn() {
        pendingMediaReturn = nil
        mediaReturnObserved = false
        mediaReturnWaiting = false
        mediaReturnInterruptions = 0
        mediaReturnReason = nil
        mediaReturnRole = nil
    }

    func beginPlayerTransition(first: Bool, now: @escaping () -> Double) {
        sharedPlaybackRoutes.beginPlayerTransition(routes: self, first: first, now: now)
    }

    func validateSharedPlayback(snapshot: Snapshot, active: [Bool]) throws {
        if let pending = pendingMediaReturn, snapshot != pending.shared.baseline {
            routeFailure = "format"
            mediaReturnReason = "format"
            throw Blocked.formatChanged
        }
        if !active.contains(true), sharedOutput?.idleReleaseTime != nil || pendingMediaReturn != nil {
            guard playback?.observedDrift != true, playback?.committed == initialDefaults else {
                routeFailure = "identity"
                throw Blocked.deviceChanged
            }
            try playbackValidateEndpoints(requireMedia: true, observationsValidated: true)
        }
        if let sharedOutput, !active.contains(true), snapshot != sharedOutput.baseline {
            routeFailure = "format"
            throw Blocked.formatChanged
        }
    }

    final class SharedPlaybackRoutes {
        private var playerTransition: PlayerTransition?

        func beginPlayerTransition(routes: SilentRoutes, first: Bool, now: @escaping () -> Double) {
            playerTransition = nil
            guard routes.sharedOutput != nil,
                  routes.endpoints[first ? 2 : 3].deviceID == routes.initialDefaults.output,
                  routes.startupProbe?.profile(routes.initialDefaults.output) == .media else { return }
            playerTransition = PlayerTransition(now: now, start: now())
        }

        private func observeMediaReturn(routes: SilentRoutes, busy: Bool, quiescing: Bool) throws {
            guard let pending = routes.pendingMediaReturn else { return }
            let presence = pending.shared.playerPresence?() ?? .readFailure
            guard !quiescing, presence == .same || (!busy && presence == .idle) else {
                routes.routeFailure = "busy"
                routes.mediaReturnReason = quiescing ? "quiescing"
                    : presence == .idle && busy ? "missingOwner" : presence.rawValue
                throw Blocked.busy
            }
            if busy {
                if !routes.mediaReturnObserved {
                    routes.mediaReturnObserved = true
                }
                routes.mediaReturnWaiting = false
            } else if routes.mediaReturnObserved {
                if !routes.mediaReturnWaiting { routes.mediaReturnInterruptions += 1 }
                routes.mediaReturnWaiting = true
            }
        }

        func checkActivity(
            routes: SilentRoutes, at index: Int, busy: Bool, active: [Bool], quiescing: Bool
        ) throws {
            let originalOutput = index >= 2 && routes.endpoints[index].deviceID == routes.initialDefaults.output
            if originalOutput && !active.contains(true), routes.pendingMediaReturn != nil {
                try observeMediaReturn(routes: routes, busy: busy, quiescing: quiescing)
                return
            }
            if originalOutput && !active.contains(true), let shared = routes.sharedOutput,
               shared.idleReleaseTime != nil {
                let presence = shared.playerPresence?() ?? .readFailure
                guard busy, presence == .same else {
                    routes.routeFailure = "busy"
                    routes.mediaReturnReason = presence == .idle && busy ? "missingOwner"
                        : !busy && (presence == .idle || presence == .same) ? "interrupted" : presence.rawValue
                    throw Blocked.busy
                }
                return
            }
            if originalOutput && (active[index] || !busy) {
                if !active[index], active[index - 2], playerTransition?.fresh == true {
                    playerTransition?.sawIdle = true
                } else {
                    routes.sharedOutput = nil
                    playerTransition = nil
                }
                return
            }
            guard !active[index], busy, !quiescing else { return }
            let peer = index == 2 ? 3 : 2
            guard originalOutput, let sharedOutput = routes.sharedOutput, routes.playback?.observedDrift != true,
                  try sharedOutput.stillOwned(active[peer] ? routes.endpoints[peer].deviceID : nil) else {
                routes.routeFailure = "busy"
                routes.mediaReturnReason = index < 2 ? "inputBusy" : (originalOutput ? "busy" : "peerBusy")
                throw Blocked.busy
            }
            if let transition = playerTransition, transition.sawIdle {
                try routes.playbackValidateEndpoints()
                guard routes.startupProbe?.profile(routes.initialDefaults.output) == .voice, transition.fresh else {
                    routes.routeFailure = "busy"
                    throw Blocked.busy
                }
                playerTransition?.sawIdle = false
            }
        }
    }
}
