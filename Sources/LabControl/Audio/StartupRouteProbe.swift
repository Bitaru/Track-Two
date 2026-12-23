import ConversationCore

struct StartupRouteProbe {
    let isBuiltIn: (UInt32) -> Bool
    let profile: (UInt32) -> RouteSnapshot.Profile

    static var live: Self {
        Self(
            isBuiltIn: routeIsBuiltInOutput,
            profile: { id in
                guard let value = try? routeProfile(id) else { return .unknown }
                return RouteProbe.profileValue(value)
            })
    }
}
