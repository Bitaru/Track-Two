import ConversationCore
import Foundation

enum ArbiterRoutes {
    static func endpoints(_ snapshot: RouteSnapshot) -> [RouteEndpoint] {
        [snapshot.aInput, snapshot.aOutput, snapshot.bInput, snapshot.bOutput]
    }

    static func physical(_ profile: RouteSnapshot.Profile) -> Bool { profile == .voice || profile == .media }

    static func ready(_ snapshot: RouteSnapshot) -> Bool {
        let ids = endpoints(snapshot).compactMap(\.id)
        return snapshot.ready && ids.count == 4 && Set(ids).count == 4
    }

    static func preflightRoutes(_ snapshot: RouteSnapshot) -> Bool {
        func pair(_ input: RouteEndpoint, _ output: RouteEndpoint, _ profile: RouteSnapshot.Profile) -> (Bool, Bool) {
            let hidden = input.state == .hidden && output.state == .hidden && profile == .unknown
            let visible = input.state == .visible && output.state == .visible && input.id != nil && output.id != nil
                && input.id != output.id && input.id != 0 && output.id != 0 && input.idle == true && output.idle == true
            return (hidden || (visible && profile == .virtual), visible && physical(profile))
        }
        let participantA = pair(snapshot.aInput, snapshot.aOutput, snapshot.aProfile)
        let participantB = pair(snapshot.bInput, snapshot.bOutput, snapshot.bProfile)
        let ids = endpoints(snapshot).compactMap(\.id)
        return Set(ids).count == ids.count && (participantA.0 && participantB.1 || participantB.0 && participantA.1)
    }

    static func hiddenPreflight(_ snapshot: RouteSnapshot) -> Bool {
        let routes = endpoints(snapshot)
        let aHidden = routes[0].state == .hidden && routes[1].state == .hidden && snapshot.aProfile == .unknown
        let bHidden = routes[2].state == .hidden && routes[3].state == .hidden && snapshot.bProfile == .unknown
        return aHidden != bHidden && preflightRoutes(snapshot)
    }

    static func outputPreflight(_ snapshot: RouteSnapshot, allowBothVirtual: Bool = false) -> Bool {
        let routes = endpoints(snapshot)
        let ids = routes.compactMap(\.id)
        return routes.allSatisfy { $0.state == .visible && $0.id != nil && $0.id != 0 && $0.idle == true }
            && ids.count == 4 && Set(ids).count == 4
            && ((snapshot.aProfile == .virtual && physical(snapshot.bProfile))
                || (snapshot.bProfile == .virtual && physical(snapshot.aProfile))
                || (allowBothVirtual && snapshot.aProfile == .virtual && snapshot.bProfile == .virtual))
    }

    static func validOutputTransition(_ snapshot: RouteSnapshot, initial: RouteSnapshot, target: UInt32?) -> Bool {
        let routes = endpoints(snapshot)
        guard sameIDs(snapshot, initial),
              routes.allSatisfy({ route in
                  route.idle == true || (target != nil && route.id == target && route.idle == false)
              }),
              snapshot.aProfile == .virtual || physical(snapshot.aProfile),
              snapshot.bProfile == .virtual || physical(snapshot.bProfile) else { return false }
        if physical(initial.aProfile) && !physical(snapshot.aProfile) { return false }
        if physical(initial.bProfile) && !physical(snapshot.bProfile) { return false }
        return true
    }

    static func validTransition(_ snapshot: RouteSnapshot, initial: RouteSnapshot) -> Bool {
        let routes = endpoints(snapshot), before = endpoints(initial)
        for (index, route) in routes.enumerated() {
            guard route.state == .visible || route.state == .hidden else { return false }
            let initialProfile = index < 2 ? initial.aProfile : initial.bProfile
            if before[index].state == .visible && physical(initialProfile) {
                guard route.state == .visible, route.id == before[index].id, route.idle == true else { return false }
            }
            if route.state == .visible && (route.id == nil || route.id == 0 || route.idle != true) { return false }
        }
        let ids = routes.compactMap(\.id)
        guard Set(ids).count == ids.count else { return false }
        guard snapshot.aOutput.state == .hidden ? snapshot.aProfile == .unknown : snapshot.aProfile != .unknown,
              snapshot.bOutput.state == .hidden ? snapshot.bProfile == .unknown : snapshot.bProfile != .unknown
        else { return false }
        if physical(initial.aProfile) && !physical(snapshot.aProfile) { return false }
        if physical(initial.bProfile) && !physical(snapshot.bProfile) { return false }
        return true
    }

    static func sameIDs(_ current: RouteSnapshot, _ original: RouteSnapshot) -> Bool {
        zip(endpoints(current), endpoints(original)).allSatisfy {
            $0.state == .visible && $0.id != nil && $0.id == $1.id
        }
    }

    static func defaultRoles(_ defaults: AudioDefaults, snapshot: RouteSnapshot) -> String {
        func role(_ id: UInt32, _ first: RouteEndpoint, _ second: RouteEndpoint) -> String {
            if first.id == id { return "A" }
            if second.id == id { return "B" }
            return "other"
        }
        let input = role(defaults.input, snapshot.aInput, snapshot.bInput)
        let playback = role(defaults.output, snapshot.aOutput, snapshot.bOutput)
        let alert = role(defaults.systemOutput, snapshot.aOutput, snapshot.bOutput)
        return "Input: \(input); playback: \(playback); alert: \(alert)."
    }
}
