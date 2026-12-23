import ConversationCore
import Foundation

struct DirectHiddenRoutes {
    let initial: DirectRouteSnapshot
    let defaults: AudioDefaults
    let targetA: Bool
    let targetID: UInt32

    init?(_ snapshot: DirectRouteSnapshot, defaults: AudioDefaults) {
        let routes = snapshot.routes
        let endpoints = ArbiterRoutes.endpoints(routes)
        let ids = endpoints.compactMap(\.id)
        guard ids.count == 4, !ids.contains(0), Set(ids).count == 4,
              endpoints.allSatisfy({ $0.idle == true }),
              Self.validFormat(snapshot.aFormat), Self.validFormat(snapshot.bFormat) else { return nil }
        let aHidden = Self.hidden(routes.aInput, routes.aOutput, routes.aProfile)
        let bHidden = Self.hidden(routes.bInput, routes.bOutput, routes.bProfile)
        let aPhysical = Self.physical(routes.aInput, routes.aOutput, routes.aProfile)
        let bPhysical = Self.physical(routes.bInput, routes.bOutput, routes.bProfile)
        guard (aHidden && bPhysical) || (bHidden && aPhysical) else { return nil }
        self.initial = snapshot
        self.defaults = defaults
        self.targetA = aHidden
        self.targetID = ids[aHidden ? 1 : 3]
    }

    private static func validFormat(_ format: DirectOutputFormat) -> Bool {
        format.rate.isFinite && format.rate > 0 && format.channels > 0
    }

    private static func hidden(
        _ input: RouteEndpoint, _ output: RouteEndpoint, _ profile: RouteSnapshot.Profile
    ) -> Bool {
        input.state == .hidden && output.state == .hidden && (profile == .unknown || profile == .virtual)
    }

    private static func physical(
        _ input: RouteEndpoint, _ output: RouteEndpoint, _ profile: RouteSnapshot.Profile
    ) -> Bool {
        input.state == .visible && output.state == .visible && ArbiterRoutes.physical(profile)
    }

    func valid(_ snapshot: DirectRouteSnapshot, defaults currentDefaults: AudioDefaults, active: Bool) -> Bool {
        let current = ArbiterRoutes.endpoints(snapshot.routes)
        let original = ArbiterRoutes.endpoints(initial.routes)
        guard snapshot.aFormat == initial.aFormat, snapshot.bFormat == initial.bFormat,
              currentDefaults == defaults else { return false }
        for (index, endpoint) in current.enumerated() {
            guard endpoint.id == original[index].id,
                  endpoint.state == .visible || endpoint.state == .hidden,
                  endpoint.idle == true || (active && endpoint.id == targetID && endpoint.idle == false)
            else { return false }
        }
        let routes = snapshot.routes
        let peerInput = targetA ? routes.bInput : routes.aInput
        let peerOutput = targetA ? routes.bOutput : routes.aOutput
        let peerProfile = targetA ? routes.bProfile : routes.aProfile
        let initialPeer = targetA ? initial.routes.bProfile : initial.routes.aProfile
        guard Self.physical(peerInput, peerOutput, peerProfile), peerProfile == initialPeer else { return false }
        let input = targetA ? routes.aInput : routes.bInput
        let output = targetA ? routes.aOutput : routes.bOutput
        let profile = targetA ? routes.aProfile : routes.bProfile
        if input.state == .hidden && output.state == .hidden {
            return true
        }
        return input.state == .visible && output.state == .visible && profile != .unknown
    }

    func recovered(_ snapshot: DirectRouteSnapshot) -> Bool {
        let routes = snapshot.routes
        return targetA ? Self.physical(routes.aInput, routes.aOutput, routes.aProfile)
            : Self.physical(routes.bInput, routes.bOutput, routes.bProfile)
    }

    var role: String { targetA ? "A" : "B" }
    var format: DirectOutputFormat { targetA ? initial.aFormat : initial.bFormat }
}
