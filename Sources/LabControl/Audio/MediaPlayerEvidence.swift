import CoreAudio
import Foundation

extension ListeningRelease {
    struct OwnerAttribution {
        let owners: Set<pid_t>?
        let worker: Bool
        let unknown: Bool
        let other: Bool
        let observations: [ProcessObservation]?
    }

    func ownerAttribution(
        of device: AudioObjectID, activePeer: AudioObjectID? = nil
    ) throws -> OwnerAttribution {
        guard let processes else {
            return OwnerAttribution(owners: nil, worker: false, unknown: true, other: false, observations: nil)
        }
        let observations = try processes()
        var ownSeen = false
        var ownRunning = false
        var others = Set<pid_t>()
        for observation in observations {
            if observation.pid == ownPID {
                if observation.runningOutput &&
                    !(activePeer != nil && !observation.devices.isEmpty &&
                      observation.devices.allSatisfy({ $0 == activePeer })) {
                    ownRunning = true
                }
                ownSeen = true
            } else if observation.pid > 0 && observation.runningOutput && observation.devices.contains(device) {
                others.insert(observation.pid)
            }
        }
        return OwnerAttribution(
            owners: ownSeen && !ownRunning && !others.isEmpty ? others : nil,
            worker: ownRunning, unknown: !ownSeen || others.isEmpty, other: !others.isEmpty,
            observations: observations)
    }

    func owners(of device: AudioObjectID, activePeer: AudioObjectID? = nil) throws -> Set<pid_t>? {
        try ownerAttribution(of: device, activePeer: activePeer).owners
    }

    enum PlayerPresence: String {
        case same, idle, changedOwner, multipleOwners, unknownOwner
        case workerActive, workerMissing, otherDestination, peerActive, readFailure
    }

    struct PlayerEvidence {
        let presence: PlayerPresence
        let owners: Set<pid_t>
    }

    func playerEvidence(
        device: AudioObjectID, peer: AudioObjectID, pinned: Set<pid_t>?,
        observations: [ProcessObservation]? = nil
    ) -> PlayerEvidence {
        let items: [ProcessObservation]
        do {
            guard let processes else { return PlayerEvidence(presence: .readFailure, owners: []) }
            items = try observations ?? processes()
        } catch {
            return PlayerEvidence(presence: .readFailure, owners: [])
        }
        var workerSeen = false
        var owners = Set<pid_t>()
        var failure: PlayerPresence?
        for item in items {
            if item.pid == ownPID {
                workerSeen = true
                if item.runningOutput { failure = .workerActive }
            } else if item.runningOutput {
                let problem = playerProcessFailure(item, device: device, peer: peer, pinned: pinned)
                if problem == .unknownOwner { return PlayerEvidence(presence: .unknownOwner, owners: []) }
                failure = failure ?? problem
                if item.devices.contains(device) { owners.insert(item.pid) }
            }
        }
        return playerEvidenceResult(workerSeen: workerSeen, failure: failure, owners: owners, pinned: pinned)
    }

    private func playerEvidenceResult(
        workerSeen: Bool, failure: PlayerPresence?, owners: Set<pid_t>, pinned: Set<pid_t>?
    ) -> PlayerEvidence {
        let presence: PlayerPresence
        if !workerSeen {
            presence = .workerMissing
        } else if let failure {
            presence = failure
        } else if owners.count > 1 {
            presence = .multipleOwners
        } else if owners.isEmpty {
            presence = .idle
        } else if let pinned, owners != pinned {
            presence = .changedOwner
        } else {
            presence = .same
        }
        return PlayerEvidence(presence: presence, owners: owners)
    }

    private func playerProcessFailure(
        _ item: ProcessObservation, device: AudioObjectID, peer: AudioObjectID, pinned: Set<pid_t>?
    ) -> PlayerPresence? {
        guard item.pid > 0, !item.devices.isEmpty,
              !item.devices.contains(kAudioObjectUnknown) else { return .unknownOwner }
        let elsewhere = item.devices.contains { $0 != device }
        if pinned?.contains(item.pid) == true && elsewhere { return .otherDestination }
        if item.devices.contains(peer) { return .peerActive }
        if item.devices.contains(device) && elsewhere { return .otherDestination }
        return nil
    }
}
