import ConversationCore
import Foundation

struct ListeningArbitration {
    enum Problem: Error { case reconnect, authorization, ownership, unsafe }

    let selection: Selection
    let initial: RouteSnapshot
    let environment: ArbiterEnvironment

    func run<Value>(cancelled: () -> Bool, event: (String, String) throws -> Void,
                    body: (RouteSnapshot, AudioDefaults, () -> Bool) throws -> Value) throws -> Value {
        try withoutActuallyEscaping(cancelled) { cancel in
            try withoutActuallyEscaping(event) { emit in
                let session = ArbitrationSession(selection: selection, deadline: environment.now() + 10,
                                                 cancelled: cancel, event: emit, environment: environment)
                try prepare(session, cancelled: cancel)
                if cancel() { throw IndependentCapture.Problem.cancelled }
                if environment.now() >= session.deadline { throw Problem.reconnect }
                let completion = session.completion
                environment.begin { changed, failed in completion.complete(changed, failed) }
                let result = Result {
                    switch try session.prepareSubmitted() {
                    case let .ready(routes, defaults):
                        try validate(routes, defaults: defaults, completion: completion, cancelled: cancel)
                        if environment.now() >= session.deadline { throw Problem.reconnect }
                        return try perform(routes, defaults: defaults, completion: completion,
                                           cancelled: cancel, body: body)
                    case let .stopped(outcome):
                        throw stoppedProblem(outcome, session: session)
                    }
                }
                environment.leave()
                if case let .failure(error) = result {
                    if case MacAudioCaptureError.cleanup = error { throw error }
                    if let preflight = error as? MacAudioSession.PreflightFailure,
                       !preflight.recovered || preflight.issue == .cleanup { throw error }
                }
                if completion.value.count > 1 || completion.value.failed { throw Problem.unsafe }
                return try result.get()
            }
        }
    }

    private func stoppedProblem(_ outcome: (RunOutcome, String), session: ArbitrationSession) -> Error {
        if outcome.0 == .failed { return Problem.unsafe }
        if outcome.0 == .cancelled { return IndependentCapture.Problem.cancelled }
        if !environment.authorized() { return Problem.authorization }
        if outcome.0 == .pending || outcome.0 == .timedOut {
            guard environment.connected(selection) else { return Problem.reconnect }
            let routes = environment.sample(selection)
            if routes == session.lastReported,
               ArbiterRoutes.validOutputTransition(routes, initial: initial, target: nil),
               routes.aProfile == .virtual || routes.bProfile == .virtual,
               (try? environment.defaults()) == session.previousDefaults {
                return Problem.ownership
            }
            return Problem.reconnect
        }
        return Problem.unsafe
    }

    private func perform<Value>(
        _ routes: RouteSnapshot, defaults: AudioDefaults, completion: ArbiterCompletion,
        cancelled: @escaping () -> Bool, body: (RouteSnapshot, AudioDefaults, () -> Bool) throws -> Value
    ) throws -> Value {
        let result: Value
        do {
            result = try body(routes, defaults, {
                cancelled() || completion.value.count != 1 || completion.value.failed
            })
        } catch {
            if case MacAudioCaptureError.cleanup = error { throw error }
            if let preflight = error as? MacAudioSession.PreflightFailure,
               !preflight.recovered || preflight.issue == .cleanup { throw error }
            if completion.value.count != 1 || completion.value.failed { throw Problem.unsafe }
            throw error
        }
        guard completion.value.count == 1, !completion.value.failed else { throw Problem.unsafe }
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        return result
    }

    private func prepare(_ session: ArbitrationSession, cancelled: () -> Bool) throws {
        session.pinnedInitial = initial
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        guard environment.authorized() else { throw Problem.authorization }
        guard environment.connected(selection), environment.mode == .silentOutput else { throw Problem.reconnect }
        try AACPDiagnostic.validate(selection)
        if try session.preflight() != nil {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            if !environment.authorized() { throw Problem.authorization }
            throw Problem.reconnect
        }
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        guard environment.now() < session.deadline, environment.authorized(),
              environment.connected(selection), environment.sample(selection) == initial,
              (try? environment.defaults()) == session.previousDefaults else { throw Problem.reconnect }
    }

    private func validate(_ routes: RouteSnapshot, defaults: AudioDefaults, completion: ArbiterCompletion,
                          cancelled: () -> Bool) throws {
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        guard environment.authorized(), environment.connected(selection),
              completion.value.count == 1, !completion.value.failed,
              environment.sample(selection) == routes,
              (try? environment.defaults()) == defaults,
              completion.value.count == 1, !completion.value.failed else { throw Problem.unsafe }
    }
}
