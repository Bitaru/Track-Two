import ConversationCore
import Foundation

private final class HiddenRouteState {
    var pins: [UInt32?]
    let target: ArbiterOutput.Target
    var outputBaseline: RouteSnapshot?
    var stable: StableObservation?
    var attempted = false
    var heartbeat: TimeInterval = 0

    init(initial: RouteSnapshot) {
        pins = ArbiterRoutes.endpoints(initial).map { $0.state == .visible ? $0.id : nil }
        target = initial.aInput.state == .hidden ? .pairA : .pairB
    }

    func validate(_ routes: RouteSnapshot, initial: RouteSnapshot, active: UInt32?) -> Bool {
        let current = ArbiterRoutes.endpoints(routes)
        let original = ArbiterRoutes.endpoints(initial)
        for index in current.indices {
            guard validateEndpoint(current[index], original: original[index], index: index, active: active) else {
                return false
            }
        }
        let ids = pins.compactMap { $0 }
        guard Set(ids).count == ids.count else { return false }
        let peerProfile = target == .pairA ? routes.bProfile : routes.aProfile
        let targetOutput = target.endpoint(routes)
        let targetProfile = target == .pairA ? routes.aProfile : routes.bProfile
        guard ArbiterRoutes.physical(peerProfile) else { return false }
        if targetOutput.state == .hidden { return targetProfile == .unknown }
        return targetProfile == .virtual || ArbiterRoutes.physical(targetProfile)
    }

    private func validateEndpoint(
        _ endpoint: RouteEndpoint, original: RouteEndpoint, index: Int, active: UInt32?
    ) -> Bool {
        if endpoint.state == .hidden { return pins[index] == nil && original.state == .hidden }
        guard endpoint.state == .visible, let id = endpoint.id, id != 0,
              endpoint.idle == true || (active == id && endpoint.idle == false),
              pins[index] == nil || pins[index] == id else { return false }
        pins[index] = id
        return true
    }
}

extension ArbitrationSession {
    func submittedResult(hiddenEnd: TimeInterval) throws -> (RunOutcome, String) {
        if mode == .hiddenRecovery { return try hiddenRecovery(end: hiddenEnd) }
        switch try prepareSubmitted() {
        case let .ready(routes, defaults):
            return try capture(routes: routes, baseline: defaults)
        case let .stopped(result):
            return result
        }
    }

    func finalResult(_ result: (RunOutcome, String), hiddenEnd: TimeInterval) -> (RunOutcome, String) {
        let final = finalOutcome(result, hiddenEnd: hiddenEnd)
        if mode == .hiddenRecovery && (final.0 == .pending || final.0 == .timedOut) {
            return (final.0, final.1 + " Reconnect the headset in Bluetooth settings.")
        }
        return final
    }

    private func finalOutcome(_ result: (RunOutcome, String), hiddenEnd: TimeInterval) -> (RunOutcome, String) {
        let callback = completion.value
        let failed = callback.count > 1 || callback.failed
        if mode == .hiddenRecovery && failed {
            return (.failed, "Arbitration completion was ambiguous or failed.")
        }
        if result.0 == .passed, let stopped = stop() { return stopped }
        if mode == .hiddenRecovery && result.0 == .passed && environment.now() >= hiddenEnd {
            return (.pending, "Selected routes did not recover within the arbitration window.")
        }
        if failed { return (.failed, "Arbitration completion was ambiguous or failed.") }
        return result
    }

    func hiddenRecovery(end: TimeInterval) throws -> (RunOutcome, String) {
        let state = HiddenRouteState(initial: initial)
        try event("arbitration", "Arbitration requested once.")
        state.heartbeat = environment.now()
        while environment.now() < end {
            if let result = try hiddenStep(state, end: end) { return result }
            if environment.now() - state.heartbeat >= 1 {
                try event("heartbeat", "Waiting for stable selected routes.")
                state.heartbeat = environment.now()
            }
            environment.pump(min(0.1, max(0, end - environment.now())))
        }
        return hiddenExpired()
    }

    private func hiddenStep(_ state: HiddenRouteState, end: TimeInterval) throws -> (RunOutcome, String)? {
        let observation = try hiddenSample(state, active: nil, end: end)
        if let failure = observation.1 { return failure }
        guard let routes = observation.0 else { return nil }
        let callback = completion.value
        if callback.count == 1 && !state.attempted && hiddenVirtual(routes, state: state)
            && ArbiterRoutes.endpoints(routes).allSatisfy({ $0.state == .visible }) {
            state.attempted = true
            state.outputBaseline = routes
            let result = try ArbiterOutput(
                target: state.target, end: end, now: environment.now, pump: environment.pump,
                makeSink: environment.makeSink, event: event,
                sample: { try self.hiddenSample(state, active: $0, end: end, revalidate: $0 == nil) }
            ).run()
            state.stable = nil
            return result
        }
        return try hiddenReady(routes, state: state, end: end)
    }

    private func hiddenReady(
        _ routes: RouteSnapshot, state: HiddenRouteState, end: TimeInterval
    ) throws -> (RunOutcome, String)? {
        guard completion.value.count == 1, ArbiterRoutes.ready(routes) else {
            state.stable = nil
            return nil
        }
        guard let defaults = try? environment.defaults(), defaults == previousDefaults else {
            return (.failed, "Audio defaults changed during route observation.")
        }
        state.stable = advance(state.stable, routes: routes, defaults: defaults)
        guard let stable = state.stable, environment.now() - stable.since >= 0.5 else { return nil }
        let final = try hiddenSample(state, active: nil, end: end, revalidate: true)
        if let failure = final.1 { return failure }
        guard final.0 == stable.routes, previousDefaults == stable.defaults else {
            return (.failed, "Selected routes or defaults changed before cleanup.")
        }
        try event("cleanup", "Selected routes recovered stably.")
        return hiddenStop(end: end) ?? (.passed, "Selected routes recovered and remained stable.")
    }

    private func hiddenVirtual(_ routes: RouteSnapshot, state: HiddenRouteState) -> Bool {
        (state.target == .pairA ? routes.aProfile : routes.bProfile) == .virtual
    }

    private func hiddenExpired() -> (RunOutcome, String) {
        if let result = stop() { return result }
        let reason: String
        if completion.value.count == 0 {
            reason = "Arbitration completion was not observed."
        } else if ArbiterRoutes.endpoints(lastReported).contains(where: { $0.state == .hidden }) {
            reason = "Selected routes remained hidden after arbitration."
        } else {
            reason = "Stable physical selected routes were not observed after arbitration."
        }
        return (.pending, reason)
    }

    private func hiddenStop(end: TimeInterval) -> (RunOutcome, String)? {
        if let result = stop() { return result }
        if environment.now() >= end {
            return hiddenExpired()
        }
        return nil
    }

    private func hiddenSample(
        _ state: HiddenRouteState, active: UInt32?, end: TimeInterval, revalidate: Bool = false
    ) throws -> (RouteSnapshot?, (RunOutcome, String)?) {
        if let failure = try hiddenCompletionFailure() { return (nil, failure) }
        if let result = hiddenStop(end: end) { return (nil, result) }
        guard environment.authorized(), environment.connected(selection) else {
            return (nil, (.failed, "A paired connection or authorization was lost."))
        }
        let routes = environment.sample(selection)
        try reportChange(routes)
        guard state.validate(routes, initial: initial, active: active) else {
            return (nil, (.failed, "Selected routes became unavailable, busy or ambiguous."))
        }
        if let baseline = state.outputBaseline,
           !ArbiterRoutes.validOutputTransition(routes, initial: baseline, target: active) {
            return (nil, (.failed, "Selected output routes became unavailable, busy or ambiguous."))
        }
        guard let defaults = try? environment.defaults() else {
            return (nil, (.failed, "Audio defaults could not be inspected."))
        }
        try recordDefaults(defaults, snapshot: routes)
        guard changes.allSatisfy({ matches($0, routes: routes) }) else {
            return (nil, (.failed, "Audio defaults changed to an unrelated destination."))
        }
        if let failure = try hiddenCompletionFailure() { return (nil, failure) }
        if revalidate, let failure = try hiddenRevalidate(routes, defaults: defaults, end: end) {
            return (nil, failure)
        }
        if let result = hiddenStop(end: end) { return (nil, result) }
        return (routes, nil)
    }

    func hiddenCompletionFailure() throws -> (RunOutcome, String)? {
        let callback = completion.value
        if callback.count == 1 && !completionReported {
            let changed = callback.changed ? "yes" : "no"
            let failed = callback.failed ? "yes" : "no"
            try event("completion", "Arbitration completion: default device changed flag \(changed); error \(failed).")
            completionReported = true
        }
        guard callback.count <= 1, !callback.failed else {
            return (.failed, "Arbitration completion was ambiguous or failed.")
        }
        return nil
    }

    private func hiddenRevalidate(
        _ routes: RouteSnapshot, defaults: AudioDefaults, end: TimeInterval
    ) throws -> (RunOutcome, String)? {
        guard environment.authorized(), environment.connected(selection),
              environment.sample(selection) == routes, (try? environment.defaults()) == defaults else {
            return (.failed, "Authorization, connection or selected routes became unsafe.")
        }
        if let failure = try hiddenCompletionFailure() { return failure }
        return hiddenStop(end: end)
    }

    func reportChange(_ snapshot: RouteSnapshot) throws {
        guard snapshot != lastReported else { return }
        try report(snapshot)
        lastReported = snapshot
    }
    func report(_ snapshot: RouteSnapshot) throws {
        let states = ArbiterRoutes.endpoints(snapshot).map { $0.state.rawValue }.joined(separator: ", ")
        try event("routes", "A input, A output, B input, B output: \(states); "
            + "A profile: \(snapshot.aProfile.rawValue); B profile: \(snapshot.bProfile.rawValue).")
    }
    func reportDefaults(_ defaults: AudioDefaults, snapshot: RouteSnapshot) throws {
        let roles = ArbiterRoutes.defaultRoles(defaults, snapshot: snapshot)
        try event("defaults", roles)
        lastDefaultsRoles = roles
    }
}
