import ConversationCore
import Foundation

struct DirectOutputFormat: Equatable {
    let rate: Double
    let channels: Int
}

struct DirectRouteSnapshot: Equatable {
    let routes: RouteSnapshot
    let aFormat: DirectOutputFormat
    let bFormat: DirectOutputFormat
}

struct DirectRouteProbe {
    enum Role: String { case selection, aInput, aOutput, bInput, bOutput }
    enum Stage: String {
        case selection, inventory, translate, identity, visibility, device, format, profile, revalidate
    }
    struct Problem: Error, Equatable, CustomStringConvertible {
        let stage: Stage
        let role: Role
        var description: String { "direct route \(stage.rawValue): \(role.rawValue)" }
    }
    struct Device {
        let alive: Bool
        let bluetooth: Bool
        let inputChannels: Int
        let outputChannels: Int
        let idle: Bool
    }
    let list: () throws -> [Endpoint]
    let translate: (String) throws -> UInt32?
    let uid: (UInt32) throws -> String
    let hidden: (UInt32) throws -> Bool
    let device: (UInt32) throws -> Device
    let format: (UInt32) throws -> DirectOutputFormat?
    let profile: (UInt32) throws -> UInt32?
    let defaultOutput: () throws -> UInt32

    static var live: DirectRouteProbe {
        DirectRouteProbe(
            list: inventory, translate: routeTranslateUID, uid: routeUID, hidden: routeHidden,
            device: directRouteDevice, format: directRouteFormat, profile: directRouteProfile,
            defaultOutput: routeDefaultOutput)
    }

    private func read<T>(_ stage: Stage, _ role: Role, _ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw Problem(stage: stage, role: role) }
    }

    private func visible(_ id: UInt32, _ name: String, _ isHidden: Bool, _ devices: [Endpoint]) -> Bool {
        let matches = devices.filter { $0.uid == name || $0.deviceID == id }
        if isHidden { return matches.isEmpty }
        return matches.count == 1 && matches[0].uid == name && matches[0].deviceID == id
    }

    private struct Observation {
        let id: UInt32
        let hidden: Bool
        let endpoint: RouteEndpoint
    }

    private func observe(
        name: String, role: Role, input: Bool, devices: [Endpoint], ids: [UInt32]
    ) throws -> Observation {
        guard let id = try read(.translate, role, { try translate(name) }), id != 0,
            !ids.contains(id) else { throw Problem(stage: .translate, role: role) }
        guard try read(.identity, role, { try uid(id) }) == name else {
            throw Problem(stage: .identity, role: role)
        }
        let isHidden = try read(.visibility, role) { try hidden(id) }
        guard visible(id, name, isHidden, devices) else { throw Problem(stage: .visibility, role: role) }
        let current = try read(.device, role) { try device(id) }
        guard current.alive, current.bluetooth, (input ? current.inputChannels : current.outputChannels) > 0 else {
            throw Problem(stage: .device, role: role)
        }
        return Observation(
            id: id, hidden: isHidden,
            endpoint: RouteEndpoint(state: isHidden ? .hidden : .visible, id: id, idle: current.idle))
    }

    private func revalidate(
        names: [String], roles: [Role], ids: [UInt32], hiddenStates: [Bool]
    ) throws {
        let devices = try read(.revalidate, .selection) { try list() }
        for index in names.indices {
            let role = roles[index]
            let valid = try read(.revalidate, role) {
                try translate(names[index]) == ids[index] && uid(ids[index]) == names[index]
                    && hidden(ids[index]) == hiddenStates[index]
            }
            guard valid, visible(ids[index], names[index], hiddenStates[index], devices) else {
                throw Problem(stage: .revalidate, role: role)
            }
        }
    }

    func sample(_ selection: Selection) throws -> DirectRouteSnapshot {
        try read(.selection, .selection) { try selection.validateStructure() }
        let names = [selection.participantA.inputUID, selection.participantA.outputUID,
                     selection.participantB.inputUID, selection.participantB.outputUID]
        guard Set(names).count == 4 else { throw Problem(stage: .selection, role: .selection) }
        let roles: [Role] = [.aInput, .aOutput, .bInput, .bOutput]
        let devices = try read(.inventory, .selection) { try list() }
        var ids: [UInt32] = []
        var hiddenStates: [Bool] = []
        var endpoints: [RouteEndpoint] = []
        for index in names.indices {
            let observation = try observe(
                name: names[index], role: roles[index], input: index.isMultiple(of: 2), devices: devices, ids: ids)
            ids.append(observation.id)
            hiddenStates.append(observation.hidden)
            endpoints.append(observation.endpoint)
        }
        func outputFormat(_ index: Int) throws -> DirectOutputFormat {
            guard let value = try read(.format, roles[index], { try format(ids[index]) }),
                value.rate.isFinite, value.rate > 0, value.channels > 0 else {
                throw Problem(stage: .format, role: roles[index])
            }
            return value
        }
        func outputProfile(_ index: Int) throws -> RouteSnapshot.Profile {
            let value = try read(.profile, roles[index]) { try profile(ids[index]) }
            return value.map(RouteProbe.profileValue) ?? .unknown
        }
        let aFormat = try outputFormat(1)
        let bFormat = try outputFormat(3)
        let aProfile = try outputProfile(1)
        let bProfile = try outputProfile(3)
        let defaultID = try? defaultOutput()
        try revalidate(names: names, roles: roles, ids: ids, hiddenStates: hiddenStates)
        return DirectRouteSnapshot(
            routes: RouteSnapshot(
                aInput: endpoints[0], aOutput: endpoints[1], bInput: endpoints[2], bOutput: endpoints[3],
                aProfile: aProfile, bProfile: bProfile, bIsDefaultOutput: defaultID.map { $0 == ids[3] }),
            aFormat: aFormat, bFormat: bFormat)
    }
}
