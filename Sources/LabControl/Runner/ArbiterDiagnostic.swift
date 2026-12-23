import ConversationCore
import Foundation

final class ArbitrationSession {
    enum Preparation {
        case ready(RouteSnapshot, AudioDefaults)
        case stopped((RunOutcome, String))
    }

    let mode: ArbiterMode
    let selection: Selection
    let deadline: TimeInterval
    let cancelled: () -> Bool
    let event: (String, String) throws -> Void
    let environment: ArbiterEnvironment
    let completion = ArbiterCompletion()
    var initial: RouteSnapshot!
    var previousDefaults: AudioDefaults!
    var lastReported: RouteSnapshot!
    var changes: [DefaultChange] = []
    var completionReported = false
    var lastDefaultsRoles: String?
    var captureInterrupted = false
    var captureEventError: Error?
    var lastCaptureCheck = -Double.infinity
    var pinnedInitial: RouteSnapshot?

    init(selection: Selection, deadline: TimeInterval, cancelled: @escaping () -> Bool,
         event: @escaping (String, String) throws -> Void, environment: ArbiterEnvironment) {
        self.mode = environment.mode
        self.selection = selection
        self.deadline = deadline
        self.cancelled = cancelled
        self.event = event
        self.environment = environment
    }

    func stop() -> (RunOutcome, String)? {
        if cancelled() { return (.cancelled, "Arbitration diagnostic cancelled.") }
        if environment.now() >= deadline { return (.timedOut, "Arbitration diagnostic timed out.") }
        return nil
    }

    func run() throws -> (RunOutcome, String) {
        try AACPDiagnostic.validate(selection)
        if let result = stop() { return result }
        if let result = try preflight() { return result }
        if let result = stop() { return result }
        let completion = self.completion
        let hiddenEnd = min(deadline, environment.now() + 10)
        environment.begin { changed, failed in completion.complete(changed, failed) }
        let result: (RunOutcome, String)
        do {
            let submitted = try submittedResult(hiddenEnd: hiddenEnd)
            result = mode == .hiddenRecovery ? try hiddenCompletionFailure() ?? submitted : submitted
        } catch {
            environment.leave()
            try? event("leave", "Arbitration leave requested.")
            throw error
        }
        environment.leave()
        try event("leave", "Arbitration leave requested.")
        return finalResult(result, hiddenEnd: hiddenEnd)
    }

    func preflight() throws -> (RunOutcome, String)? {
        guard environment.authorized(), environment.connected(selection) else {
            return (.pending, "Authorization or paired connection is unavailable.")
        }
        initial = environment.sample(selection)
        guard pinnedInitial == nil || pinnedInitial == initial else {
            return (.pending, "Arbitration preconditions changed.")
        }
        lastReported = initial
        try report(initial)
        let acceptable: Bool
        switch mode {
        case .observe: acceptable = ArbiterRoutes.preflightRoutes(initial)
        case .silentOutput: acceptable = ArbiterRoutes.outputPreflight(initial)
        case .hiddenRecovery: acceptable = ArbiterRoutes.hiddenPreflight(initial)
        case .directHidden: acceptable = false
        }
        guard acceptable else {
            return (.pending, "Arbitration preconditions were not met.")
        }
        guard let defaults = try? environment.defaults() else {
            return (.pending, "Audio defaults could not be inspected.")
        }
        previousDefaults = defaults
        try reportDefaults(defaults, snapshot: initial)
        guard environment.authorized(), environment.connected(selection), environment.sample(selection) == initial,
              (try? environment.defaults()) == defaults else {
            return (.pending, "Arbitration preconditions changed.")
        }
        return nil
    }

    func prepareSubmitted() throws -> Preparation {
        try event("arbitration", "Arbitration requested once.")
        let end = min(deadline, environment.now() + 10)
        var stable: StableObservation?
        var heartbeat = environment.now()
        var outputAttempted = false
        while environment.now() < end {
            if let result = stop() { return .stopped(result) }
            let observation = try arbitrationSample()
            if let failure = observation.failure { return .stopped(failure) }
            if let result = stop() { return .stopped(result) }
            if shouldProbeOutput(observation, attempted: outputAttempted) {
                outputAttempted = true
                if let failure = try probeOutput(end: end) { return .stopped(failure) }
                stable = nil
            }
            if let routes = observation.routes, let defaults = observation.defaults {
                stable = advance(stable, routes: routes, defaults: defaults)
                if let stable, environment.now() - stable.since >= 0.5 {
                    if let result = stop() { return .stopped(result) }
                    return .ready(stable.routes, stable.defaults)
                }
            } else {
                stable = nil
            }
            heartbeat = try reportHeartbeat(after: heartbeat)
            environment.pump(min(0.1, max(0, end - environment.now())))
        }
        return preparationExpired()
    }

    private func preparationExpired() -> Preparation {
        if let result = stop() { return .stopped(result) }
        if completion.value.count == 0 { return .stopped((.pending, "Arbitration completion was not observed.")) }
        if ArbiterRoutes.endpoints(lastReported).contains(where: { $0.state == .hidden }) {
            return .stopped((.pending, "Selected routes remained hidden after arbitration."))
        }
        return .stopped((.pending, "Stable selected routes were not observed after arbitration."))
    }

    private func reportHeartbeat(after heartbeat: TimeInterval) throws -> TimeInterval {
        guard environment.now() - heartbeat >= 1 else { return heartbeat }
        try event("heartbeat", "Waiting for stable selected routes.")
        return environment.now()
    }

    private struct SampleResult {
        var routes: RouteSnapshot?
        var defaults: AudioDefaults?
        var failure: (RunOutcome, String)?
        var completed = false
    }

    private func shouldProbeOutput(_ observation: SampleResult, attempted: Bool) -> Bool {
        mode == .silentOutput && !attempted && observation.completed && observation.routes == nil
    }

    private func arbitrationSample() throws -> SampleResult {
        guard environment.authorized(), environment.connected(selection) else {
            return SampleResult(failure: (.failed, "A paired connection or authorization was lost."))
        }
        let routes = environment.sample(selection)
        try reportChange(routes)
        guard mode == .observe ? ArbiterRoutes.validTransition(routes, initial: initial)
            : ArbiterRoutes.validOutputTransition(routes, initial: initial, target: nil) else {
            return SampleResult(failure: (.failed, "Selected routes became unavailable or ambiguous."))
        }
        guard let defaults = try? environment.defaults() else {
            return SampleResult(failure: (.failed, "Audio defaults could not be inspected."))
        }
        try recordDefaults(defaults, snapshot: routes)
        if mode == .silentOutput && !changes.allSatisfy({ matches($0, routes: routes) }) {
            return SampleResult(failure: (.failed, "Audio defaults changed to an unrelated destination."))
        }
        let callback = completion.value
        guard callback.count <= 1 else {
            return SampleResult(failure: (.failed, "Arbitration completion was ambiguous."))
        }
        if callback.count == 1 && !completionReported {
            let changed = callback.changed ? "yes" : "no"
            let failed = callback.failed ? "yes" : "no"
            try event("completion", "Arbitration completion: default device changed flag \(changed); error \(failed).")
            completionReported = true
        }
        if callback.failed { return SampleResult(failure: (.failed, "Arbitration completion reported an error.")) }
        guard callback.count == 1, ArbiterRoutes.ready(routes) else {
            return SampleResult(completed: callback.count == 1)
        }
        guard changes.allSatisfy({ matches($0, routes: routes) }) else {
            return SampleResult(failure: (.failed, "Audio defaults changed to an unrelated destination."))
        }
        return SampleResult(routes: routes, defaults: defaults)
    }

    func recordDefaults(_ defaults: AudioDefaults, snapshot: RouteSnapshot) throws {
        let changed = defaults != previousDefaults
        let roles = ArbiterRoutes.defaultRoles(defaults, snapshot: snapshot)
        if changed || roles != lastDefaultsRoles {
            try event("defaults", roles)
            lastDefaultsRoles = roles
        }
        guard changed else { return }
        if defaults.input != previousDefaults.input {
            changes.append(DefaultChange(id: defaults.input, input: true))
        }
        if defaults.output != previousDefaults.output {
            changes.append(DefaultChange(id: defaults.output, input: false))
        }
        if defaults.systemOutput != previousDefaults.systemOutput {
            changes.append(DefaultChange(id: defaults.systemOutput, input: false))
        }
        previousDefaults = defaults
    }

    func matches(_ change: DefaultChange, routes: RouteSnapshot) -> Bool {
        let candidates = change.input ? [routes.aInput, routes.bInput, initial.aInput, initial.bInput]
            : [routes.aOutput, routes.bOutput, initial.aOutput, initial.bOutput]
        return candidates.contains { $0.state == .visible && $0.id == change.id }
    }

    func advance(_ stable: StableObservation?, routes: RouteSnapshot, defaults: AudioDefaults) -> StableObservation {
        let now = environment.now()
        guard let stable, stable.routes == routes, stable.defaults == defaults, now - stable.last <= 0.25 else {
            return StableObservation(routes: routes, defaults: defaults, since: now, last: now)
        }
        return StableObservation(routes: routes, defaults: defaults, since: stable.since, last: now)
    }

}

extension ArbitrationSession {
    func outputSample(target: UInt32?) throws -> (RouteSnapshot?, (RunOutcome, String)?) {
        if let result = outputSafety() { return (nil, result) }
        let routes = environment.sample(selection)
        try reportChange(routes)
        guard ArbiterRoutes.validOutputTransition(routes, initial: initial, target: target) else {
            return (nil, (.failed, "Selected output routes became unavailable, busy or ambiguous."))
        }
        guard let defaults = try? environment.defaults() else {
            return (nil, (.failed, "Audio defaults could not be inspected."))
        }
        try recordDefaults(defaults, snapshot: routes)
        guard changes.allSatisfy({ matches($0, routes: routes) }) else {
            return (nil, (.failed, "Audio defaults changed to an unrelated destination."))
        }
        if let result = outputSafety() { return (nil, result) }
        if target == nil {
            guard environment.sample(selection) == routes, (try? environment.defaults()) == defaults else {
                return (nil, (.failed, "Authorization, connection or selected routes became unsafe."))
            }
            if let result = outputSafety() { return (nil, result) }
        }
        return (routes, nil)
    }

    func outputSafety() -> (RunOutcome, String)? {
        if let result = stop() { return result }
        let callback = completion.value
        guard environment.authorized(), environment.connected(selection), callback.count == 1, !callback.failed else {
            return (.failed, "Authorization, connection or arbitration completion became unsafe.")
        }
        return nil
    }

    func probeOutput(end: TimeInterval) throws -> (RunOutcome, String)? {
        let target: ArbiterOutput.Target = initial.aProfile == .virtual ? .pairA : .pairB
        return try ArbiterOutput(
            target: target, end: end, now: environment.now, pump: environment.pump,
            makeSink: environment.makeSink, event: event,
            sample: { try self.outputSample(target: $0) }
        ).run()
    }

    func capture(routes: RouteSnapshot, baseline: AudioDefaults) throws -> (RunOutcome, String) {
        if let result = stop() { return result }
        if try captureCheck(routes: routes, baseline: baseline, force: true) {
            return stop() ?? (.failed, "Selected routes or defaults changed before capture.")
        }
        let measurement: StagedCapture.Measurement
        do {
            measurement = try environment.capture(selection, routes, {
                self.captureCancellation(routes: routes, baseline: baseline)
            }, { _, _ in
                try self.event("capture", "Staged capture is in progress.")
            })
        } catch {
            if let captureEventError { throw captureEventError }
            if let result = stop() { return result }
            try event("capture", "Staged capture did not complete.")
            return (.failed, "Staged capture did not complete safely.")
        }
        let recovered = measurement.recovered ? "yes" : "no"
        try event("finding", "Staged finding: \(measurement.finding.rawValue); recovered: \(recovered).")
        if let captureEventError { throw captureEventError }
        if let result = stop() { return result }
        if captureInterrupted { return (.failed, "Selected routes or defaults changed during capture.") }
        if let failure = try cleanup(routes: routes, baseline: baseline) { return failure }
        if let result = stop() { return result }
        guard measurement.finding == .sustained, measurement.recovered, measurement.sustainedSeconds >= 10 else {
            return (.failed, "Sustained simultaneous input was not observed.")
        }
        return (.passed, "Sustained simultaneous input was observed in this diagnostic; "
            + "ownership and identity were not established.")
    }

    func captureCancellation(routes: RouteSnapshot, baseline: AudioDefaults) -> Bool {
        do {
            return try captureCheck(routes: routes, baseline: baseline, force: false)
        } catch {
            captureEventError = error
            captureInterrupted = true
            return true
        }
    }

    func captureCheck(routes: RouteSnapshot, baseline: AudioDefaults, force: Bool) throws -> Bool {
        if stop() != nil || completion.value.count != 1 || completion.value.failed {
            captureInterrupted = true
            return true
        }
        if !force && environment.now() - lastCaptureCheck < 0.1 { return captureInterrupted }
        lastCaptureCheck = environment.now()
        guard environment.authorized(), environment.connected(selection) else {
            captureInterrupted = true
            return true
        }
        let current = environment.sample(selection)
        try reportChange(current)
        guard let defaults = try? environment.defaults() else { captureInterrupted = true; return true }
        try recordDefaults(defaults, snapshot: current)
        guard ArbiterRoutes.sameIDs(current, routes),
              ArbiterRoutes.physical(current.aProfile), ArbiterRoutes.physical(current.bProfile),
              defaults == baseline else { captureInterrupted = true; return true }
        return false
    }

    func cleanup(routes: RouteSnapshot, baseline: AudioDefaults) throws -> (RunOutcome, String)? {
        let end = min(deadline, environment.now() + 2)
        var stable: StableObservation?
        while environment.now() < end {
            if let result = stop() { return result }
            guard environment.authorized(), environment.connected(selection) else {
                return (.failed, "Selected routes or defaults changed during cleanup.")
            }
            let current = environment.sample(selection)
            try reportChange(current)
            guard let defaults = try? environment.defaults() else {
                return (.failed, "Audio defaults could not be inspected.")
            }
            try recordDefaults(defaults, snapshot: current)
            guard defaults == baseline, completion.value.count == 1, !completion.value.failed,
                  ArbiterRoutes.sameIDs(current, routes),
                  ArbiterRoutes.physical(current.aProfile), ArbiterRoutes.physical(current.bProfile) else {
                return (.failed, "Selected routes or defaults changed during cleanup.")
            }
            if current == routes && ArbiterRoutes.ready(current) {
                stable = advance(stable, routes: current, defaults: defaults)
                if let stable, environment.now() - stable.since >= 0.5 {
                    if let result = stop() { return result }
                    try event("cleanup", "Selected routes recovered stably.")
                    return stop()
                }
            } else { stable = nil }
            environment.pump(min(0.1, max(0, end - environment.now())))
        }
        return stop() ?? (.failed, "Selected routes did not recover stably after capture.")
    }

}

enum ArbiterDiagnostic {
    static func run(mode: ArbiterMode, selection: Selection, deadline: TimeInterval, cancelled: () -> Bool,
                    event: (String, String) throws -> Void) throws -> (RunOutcome, String) {
        if mode == .directHidden {
            return try DirectHiddenDiagnostic.run(selection: selection, deadline: deadline,
                                                  cancelled: cancelled, event: event)
        }
        return try run(selection: selection, deadline: deadline, cancelled: cancelled, event: event,
                       environment: ArbiterLive.environment(mode: mode))
    }

    static func run(selection: Selection, deadline: TimeInterval, cancelled: () -> Bool,
                    event: (String, String) throws -> Void,
                    environment: ArbiterEnvironment) throws -> (RunOutcome, String) {
        try withoutActuallyEscaping(cancelled) { cancel in
            try withoutActuallyEscaping(event) { emit in
                try ArbitrationSession(selection: selection, deadline: deadline, cancelled: cancel,
                                       event: emit, environment: environment).run()
            }
        }
    }
}
