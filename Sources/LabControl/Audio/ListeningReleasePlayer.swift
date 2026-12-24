import CoreAudio
import Foundation

extension ListeningRelease {
    struct SharedOutput {
        let baseline: SilentRoutes.Snapshot
        let requiresPairValidation: Bool
        let idleReleaseTime: Double?
        let playerPresence: (() -> PlayerPresence)?
        let stillOwned: (_ activePeer: AudioObjectID?) throws -> Bool

        init(
            baseline: SilentRoutes.Snapshot, requiresPairValidation: Bool = false,
            idleReleaseTime: Double? = nil, playerPresence: (() -> PlayerPresence)? = nil,
            stillOwned: @escaping (_ activePeer: AudioObjectID?) throws -> Bool
        ) {
            self.baseline = baseline
            self.requiresPairValidation = requiresPairValidation
            self.idleReleaseTime = idleReleaseTime
            self.playerPresence = playerPresence
            self.stillOwned = stillOwned
        }
    }

    struct Credit {
        let baseline: SilentRoutes.Snapshot
        let time: Double
        let shared: Bool
    }

    struct Handoff {
        let defaults: AudioDefaults
        let endpoints: [Endpoint]
        let baseline: SilentRoutes.Snapshot
        let owners: Set<pid_t>?
        let time: Double?
        let requiresPairValidation: Bool
        let idleReleaseTime: Double?

        func resolve(
            for routes: SilentRoutes, resumingMedia: Bool, release: ListeningRelease,
            sharedOwners: @escaping (AudioObjectID, AudioObjectID?) throws -> Set<pid_t>?
        ) throws -> (SharedOutput?, Credit?) {
            if idleReleaseTime != nil && !resumingMedia { return (nil, nil) }
            // A matched move is a one-time exception, even if the player stopped.
            guard defaults == routes.initialDefaults else {
                if requiresPairValidation { throw SilentRoutes.Blocked.defaultsChanged }
                return (nil, nil)
            }
            guard endpoints.count == routes.endpoints.count,
                  zip(endpoints, routes.endpoints).allSatisfy({
                      $0.uid == $1.uid && $0.deviceID == $1.deviceID &&
                          $0.transport == $1.transport && $0.inputChannels == $1.inputChannels &&
                          $0.outputChannels == $1.outputChannels
                  }) else {
                if requiresPairValidation { throw SilentRoutes.Blocked.deviceChanged }
                return (nil, nil)
            }
            let other = endpoints.dropFirst(2).first { $0.deviceID != defaults.output }?.deviceID
            let shared = owners.map { owners in
                let presence: (() -> PlayerPresence)? = self.idleReleaseTime == nil ? nil : {
                    guard let other else { return .unknownOwner }
                    return release.playerEvidence(
                        device: self.defaults.output, peer: other, pinned: owners).presence
                }
                return SharedOutput(baseline: self.baseline, requiresPairValidation: self.requiresPairValidation,
                                    idleReleaseTime: self.idleReleaseTime, playerPresence: presence) { peer in
                    if let presence { return presence() == .same }
                    return try sharedOwners(self.defaults.output, peer) == owners
                }
            }
            let credit = time.map { Credit(baseline: self.baseline, time: $0, shared: shared != nil) }
            return (shared, credit)
        }
    }

    func sharedOwners(device: AudioObjectID, moved: Bool, diagnostic: inout ReleaseDiagnostic) throws -> State? {
        let attribution: OwnerAttribution
        do {
            attribution = try ownerAttribution(of: device)
        } catch {
            if diagnostic.mediaReason == nil { diagnostic.mediaReason = "readFailure" }
            throw error
        }
        diagnostic.processObservations = attribution.observations
        diagnostic.worker = diagnostic.worker || attribution.worker
        diagnostic.unknown = diagnostic.unknown || attribution.unknown
        diagnostic.other = diagnostic.other || attribution.other
        guard let owners = attribution.owners else { return nil }
        if moved && owners.count != 1 {
            diagnostic.reason = "multipleOwners"
            return nil
        }
        return .shared(owners)
    }

    struct PlayerProof {
        let owners: Set<pid_t>
        let device: AudioObjectID
        let peer: AudioObjectID
    }

    func initialPlayerProof(
        eligible: Bool, routes: SilentRoutes, context: Context, diagnostic: inout ReleaseDiagnostic
    ) -> PlayerProof? {
        guard eligible else { return nil }
        guard context.canContinue && !context.defaultsFailed else {
            diagnostic.mediaReason = context.defaultsFailed ? "defaults" : "continuation"
            return nil
        }
        return playerProof(routes: routes, diagnostic: &diagnostic)
    }

    // Voice-format restoration is allowed, but all routes must have safe ownership.
    func playerProof(routes: SilentRoutes, diagnostic: inout ReleaseDiagnostic) -> PlayerProof? {
        guard routes.playback?.observedDrift != true,
              routes.playback.map({ $0.committed == routes.initialDefaults }) != false else {
            diagnostic.mediaReason = "defaults"
            return nil
        }
        guard let selected = (2..<4).first(where: {
            routes.endpoints[$0].deviceID == routes.initialDefaults.output
        }) else {
            diagnostic.mediaReason = "endpoint"
            return nil
        }
        do {
            try routes.checkReleaseDefaults()
            guard routes.playback?.observedDrift != true,
                  routes.playback.map({ $0.committed == routes.initialDefaults }) != false else {
                diagnostic.mediaReason = "defaults"
                return nil
            }
            for (index, endpoint) in routes.endpoints.enumerated() {
                let value = try routes.observe(endpoint, index < 2)
                guard value.alive, value.uid == endpoint.uid, value.transport == endpoint.transport else {
                    diagnostic.mediaReason = "endpoint"
                    return nil
                }
                guard value.busy == (index == selected) else {
                    diagnostic.mediaReason = index < 2 ? "inputBusy" : index == selected ? "missingOwner" : "peerBusy"
                    return nil
                }
            }
            let device = routes.endpoints[selected].deviceID
            let peer = routes.endpoints[selected == 2 ? 3 : 2].deviceID
            let evidence = playerEvidence(device: device, peer: peer, pinned: nil)
            guard evidence.presence == .same else {
                diagnostic.mediaReason = evidence.presence == .idle ? "missingOwner" : evidence.presence.rawValue
                return nil
            }
            return PlayerProof(owners: evidence.owners, device: device, peer: peer)
        } catch {
            diagnostic.mediaReason = "readFailure"
            return nil
        }
    }

    func updatePlayerProof(
        _ proof: inout PlayerProof?, state: State?, routes: SilentRoutes, context: Context,
        diagnostic: inout ReleaseDiagnostic
    ) {
        guard let candidate = proof else { return }
        guard state != nil || routes.routeFailure == "format",
              !context.defaultsFailed, routes.playback?.observedDrift != true,
              routes.playback.map({ $0.committed == routes.initialDefaults }) != false else {
            if diagnostic.mediaReason == nil {
                var reason = context.defaultsFailed ? "defaults"
                    : diagnostic.reason == "unknown" ? "route" : diagnostic.reason
                if !context.defaultsFailed, let observations = diagnostic.processObservations {
                    let evidence = playerEvidence(device: candidate.device, peer: candidate.peer,
                                                  pinned: candidate.owners, observations: observations)
                    if evidence.presence != .same && evidence.presence != .idle {
                        reason = evidence.presence.rawValue
                    }
                }
                diagnostic.mediaReason = reason
            }
            proof = nil
            return
        }
        let evidence = playerEvidence(device: candidate.device, peer: candidate.peer, pinned: candidate.owners,
                                      observations: diagnostic.processObservations)
        let valid = evidence.presence == .same || (state != .shared(candidate.owners) && evidence.presence == .idle)
        guard valid else {
            if diagnostic.mediaReason == nil {
                diagnostic.mediaReason = evidence.presence == .idle ? "missingOwner" : evidence.presence.rawValue
            }
            proof = nil
            return
        }
        if case .shared(let observed) = state, observed != candidate.owners {
            if diagnostic.mediaReason == nil { diagnostic.mediaReason = "changedOwner" }
            proof = nil
        }
    }
}
