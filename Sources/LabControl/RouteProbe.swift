import ConversationCore
import CoreAudio

struct RouteProbe {
    let list: () throws -> [Endpoint]
    let translate: (String) throws -> UInt32?
    let uid: (UInt32) throws -> String
    let hidden: (UInt32) throws -> Bool
    let idle: (Endpoint) throws -> Bool
    let profile: (UInt32) throws -> UInt32
    let defaultOutput: () throws -> UInt32

    static var live: RouteProbe {
        RouteProbe(
            list: inventory, translate: routeTranslateUID, uid: routeUID,
            hidden: routeHidden, idle: { try $0.isIdle() }, profile: routeProfile,
            defaultOutput: routeDefaultOutput)
    }

    func sample(_ selection: Selection) -> RouteSnapshot {
        let devices = try? list()
        let selected = [
            selection.participantA.inputUID, selection.participantA.outputUID,
            selection.participantB.inputUID, selection.participantB.outputUID
        ]
        var unique: [String] = []
        var observations: [String: Observation] = [:]
        var translated: [String: UInt32] = [:]
        for selectedUID in selected where !unique.contains(selectedUID) {
            unique.append(selectedUID)
            observations[selectedUID] = observe(selectedUID, devices: devices, translated: &translated)
        }

        let initialAOutput = role(selection.participantA.outputUID, input: false, observations: observations)
        let initialBOutput = role(selection.participantB.outputUID, input: false, observations: observations)
        var aProfile = outputProfile(initialAOutput)
        var bProfile = outputProfile(initialBOutput)
        var bIsDefaultOutput: Bool?
        if initialBOutput.state == .visible, let id = initialBOutput.id,
            let current = try? defaultOutput() {
            bIsDefaultOutput = current == id
        }

        recheck(unique, observations: &observations)
        invalidateAliases(selection, unique: unique, translated: translated, observations: &observations)
        let aInput = role(selection.participantA.inputUID, input: true, observations: observations)
        let aOutput = role(selection.participantA.outputUID, input: false, observations: observations)
        let bInput = role(selection.participantB.inputUID, input: true, observations: observations)
        let bOutput = role(selection.participantB.outputUID, input: false, observations: observations)
        if aOutput.state != .visible { aProfile = .unknown }
        if bOutput.state != .visible {
            bProfile = .unknown
            bIsDefaultOutput = nil
        }
        return RouteSnapshot(
            aInput: aInput, aOutput: aOutput, bInput: bInput, bOutput: bOutput,
            aProfile: aProfile, bProfile: bProfile, bIsDefaultOutput: bIsDefaultOutput)
    }

    private struct Observation {
        let endpoint: RouteEndpoint
        let device: Endpoint?
        let id: UInt32?

        static var unknown: Observation {
            Observation(endpoint: RouteEndpoint(state: .unknown), device: nil, id: nil)
        }
    }

    private func observe(
        _ selectedUID: String, devices: [Endpoint]?, translated: inout [String: UInt32]
    ) -> Observation {
        do {
            guard let devices else { throw ObservationError.inconsistent }
            var match: Endpoint?
            var matchCount = 0
            for device in devices where device.uid == selectedUID {
                match = device
                matchCount += 1
            }
            guard matchCount <= 1 else { throw ObservationError.inconsistent }
            guard let id = try translate(selectedUID) else {
                guard matchCount == 0 else { throw ObservationError.inconsistent }
                return Observation(endpoint: RouteEndpoint(state: .absent), device: nil, id: nil)
            }
            translated[selectedUID] = id
            return try observePresent(selectedUID, id: id, devices: devices, match: match, matchCount: matchCount)
        } catch {
            return .unknown
        }
    }

    private func observePresent(
        _ selectedUID: String, id: UInt32, devices: [Endpoint], match: Endpoint?, matchCount: Int
    ) throws -> Observation {
        guard id != kAudioObjectUnknown, try uid(id) == selectedUID else {
            throw ObservationError.inconsistent
        }
        let isHidden = try hidden(id)
        var idCount = 0
        for device in devices where device.deviceID == id { idCount += 1 }
        guard idCount == matchCount else { throw ObservationError.inconsistent }
        if isHidden {
            guard matchCount == 0 else { throw ObservationError.inconsistent }
            return Observation(endpoint: RouteEndpoint(state: .hidden), device: nil, id: id)
        }
        guard let endpoint = match, endpoint.deviceID == id, endpoint.isBluetooth else {
            throw ObservationError.inconsistent
        }
        return Observation(
            endpoint: RouteEndpoint(state: .visible, id: id, idle: try idle(endpoint)),
            device: endpoint, id: id)
    }

    private func role(
        _ selectedUID: String, input: Bool, observations: [String: Observation]
    ) -> RouteEndpoint {
        guard let observation = observations[selectedUID] else { return RouteEndpoint(state: .unknown) }
        guard let endpoint = observation.device else { return observation.endpoint }
        return (input ? endpoint.inputChannels : endpoint.outputChannels) > 0
            ? observation.endpoint : RouteEndpoint(state: .unknown)
    }

    private func outputProfile(_ endpoint: RouteEndpoint) -> RouteSnapshot.Profile {
        guard endpoint.state == .visible, let id = endpoint.id,
            let value = try? profile(id)
        else { return .unknown }
        return Self.profileValue(value)
    }

    static func profileValue(_ value: UInt32) -> RouteSnapshot.Profile {
        switch value {
        case 0x686e_6574: return .virtual
        case 0x7461_636c: return .media
        case 0x7473_636f: return .voice
        default: return .unknown
        }
    }

    private func recheck(_ unique: [String], observations: inout [String: Observation]) {
        // Recheck present identities first, then absences, after all property reads.
        for absent in [false, true] {
            for selectedUID in unique {
                guard let observation = observations[selectedUID],
                    (observation.endpoint.state == .absent) == absent
                else { continue }
                do {
                    try recheck(selectedUID, observation: observation, absent: absent)
                } catch {
                    observations[selectedUID] = .unknown
                }
            }
        }
    }

    private func recheck(_ selectedUID: String, observation: Observation, absent: Bool) throws {
        if absent {
            guard try translate(selectedUID) == nil else { throw ObservationError.inconsistent }
        } else if let id = observation.id {
            guard try translate(selectedUID) == id, try uid(id) == selectedUID,
                try hidden(id) == (observation.endpoint.state == .hidden)
            else { throw ObservationError.inconsistent }
        }
    }

    private func invalidateAliases(
        _ selection: Selection, unique: [String], translated: [String: UInt32],
        observations: inout [String: Observation]
    ) {
        // Keep translations even when direct identity or visibility checks fail.
        for selectedUID in unique {
            if let id = translated[selectedUID],
                unique.contains(where: { $0 != selectedUID && translated[$0] == id }) {
                observations[selectedUID] = .unknown
            }
        }
        let aUIDs = [selection.participantA.inputUID, selection.participantA.outputUID]
        let bUIDs = [selection.participantB.inputUID, selection.participantB.outputUID]
        for selectedUID in aUIDs where bUIDs.contains(selectedUID) {
            observations[selectedUID] = .unknown
        }
    }

    private enum ObservationError: Error { case inconsistent }
}
