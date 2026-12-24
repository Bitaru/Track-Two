import ConversationCore
import Foundation

struct ListeningStartup {
    let selection: Selection
    let binding: ListeningBinding
    let inventory: () throws -> [Endpoint]
    let sample: (Selection) -> RouteSnapshot
    let environment: () -> ArbiterEnvironment
    let permission: () throws -> Void

    func run<Value>(cancelled: () -> Bool, event: (String, String) throws -> Void,
                    body: (ListeningBinding, () -> Bool) throws -> Value) throws -> Value {
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        try permission()
        let initial = sample(selection)
        try validateInitial(initial)
        if ArbiterRoutes.ready(initial) {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            try permission()
            guard sample(selection) == initial else { throw ListeningArbitration.Problem.unsafe }
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            return try withoutActuallyEscaping(cancelled) { stop in
                try body(binding, stop)
            }
        }
        guard ArbiterRoutes.outputPreflight(initial, allowBothVirtual: true) else {
            throw ListeningArbitration.Problem.reconnect
        }
        let environment = environment()
        let deadline = environment.now() + 10
        return try ListeningArbitration(selection: selection, initial: initial, environment: environment).run(
            cancelled: cancelled, event: event
        ) { stable, defaults, stop in
            if stop() { throw IndependentCapture.Problem.cancelled }
            let current = try resolveCurrentEndpoints()
            if stop() { throw IndependentCapture.Problem.cancelled }
            try permission()
            try validateHandoff(stable, defaults: defaults, environment: environment)
            guard environment.now() < deadline else { throw ListeningArbitration.Problem.reconnect }
            if stop() { throw IndependentCapture.Problem.cancelled }
            return try withoutActuallyEscaping(stop) { scopedStop in
                try body(ListeningBinding(endpoints: current, readiness: ListeningReadiness()), scopedStop)
            }
        }
    }

    private func resolveCurrentEndpoints() throws -> [String: Endpoint] {
        let current = try selection.resolve(in: inventory())
        _ = try SilentRoutes.validateSelection(current)
        guard RecordingGate.sameRoutes(binding.endpoints, current) else {
            throw ListeningArbitration.Problem.reconnect
        }
        return current
    }

    private func validateHandoff(
        _ stable: RouteSnapshot, defaults: AudioDefaults, environment: ArbiterEnvironment
    ) throws {
        let observed = sample(selection)
        guard environment.authorized(), environment.connected(selection),
              ArbiterRoutes.ready(observed), ArbiterRoutes.sameIDs(observed, stable),
              observed == stable, try environment.defaults() == defaults else {
            throw ListeningArbitration.Problem.unsafe
        }
    }

    private func validateInitial(_ initial: RouteSnapshot) throws {
        let roles = ["aInput", "aOutput", "bInput", "bOutput"]
        let ids = roles.compactMap { binding.endpoints[$0]?.deviceID }
        let routes = ArbiterRoutes.endpoints(initial)
        guard ids.count == 4, Set(ids).count == 4,
              zip(routes, ids).allSatisfy({ $0.state == .visible && $0.id == $1 && $1 != 0 }) else {
            throw ListeningArbitration.Problem.reconnect
        }
        guard routes.allSatisfy({ $0.idle == true }) else {
            if routes.contains(where: { $0.idle == false }) { throw ListeningOperation.Problem.busy }
            throw ListeningArbitration.Problem.reconnect
        }
    }
}
