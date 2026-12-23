import ConversationCore
import Foundation

typealias VoiceCollector = ([String: Endpoint], String, Double, (String, String) throws -> Void, () -> Bool) throws
    -> VoiceMeasurement
typealias OutputCollector = ([String: Endpoint], OutputMode, (String, String) throws -> Void, () -> Bool) throws
    -> OutputMeasurement

struct VoiceOperation {
    let store: RunStore
    let permission: PermissionSnapshot?
    let collect: VoiceCollector?
    let outputMode: OutputMode?
    let collectOutput: OutputCollector?

    func run(
        inventory: () throws -> [Endpoint], timedOut: () -> Bool, cancelled: () -> Bool,
        event: (String, String) throws -> Void, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        guard let data = store.request.selectionJSON else { throw RunContractError.invalidIdentity }
        if outputMode?.usesMicrophones != false {
            guard let permission else { throw RunContractError.invalidIdentity }
            guard permission.status == .authorized else { return try finish(.pending, permission.nextAction) }
        }
        let endpoints: [String: Endpoint]
        do {
            let selection = try JSONDecoder().decode(Selection.self, from: data)
            try AACPDiagnostic.validate(selection)
            endpoints = try selection.resolve(in: inventory())
            _ = try SilentRoutes.validateSelection(endpoints)
        } catch Selection.Problem.unavailable {
            if let result = try stopped(timedOut: timedOut, cancelled: cancelled, finish: finish) { return result }
            return try finish(.pending, "Connect the selected endpoints.")
        } catch {
            if let result = try stopped(timedOut: timedOut, cancelled: cancelled, finish: finish) { return result }
            return try finish(.invalid, "Invalid selected endpoints.")
        }
        if let result = try stopped(timedOut: timedOut, cancelled: cancelled, finish: finish) { return result }
        return try measured(
            endpoints: endpoints, timedOut: timedOut, cancelled: cancelled, event: event, finish: finish)
    }

    private func stopped(
        timedOut: () -> Bool, cancelled: () -> Bool, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32? {
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        return nil
    }

    private func stopReason(
        timedOut: () -> Bool, cancelled: () -> Bool, cancellationThrown: Bool = false
    ) -> (RunOutcome, String)? {
        if timedOut() { return (.timedOut, "Worker deadline expired.") }
        if cancelled() || cancellationThrown { return (.cancelled, "Cancelled.") }
        return nil
    }

    private func measured(
        endpoints: [String: Endpoint], timedOut: () -> Bool, cancelled: () -> Bool,
        event: (String, String) throws -> Void, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        if outputMode != nil {
            return try measuredOutput(
                endpoints: endpoints, timedOut: timedOut, cancelled: cancelled, event: event, finish: finish)
        }
        var state = VoiceRunState()
        let observed: (String, String) throws -> Void = { name, detail in
            guard let safe = admit(name: name, detail: detail, state: &state) else { return }
            try event(name, safe)
        }
        let measurement: VoiceMeasurement
        do {
            let trial = collect ?? VoiceTrial.live
            measurement = try trial(
                endpoints, store.request.command, store.request.durationSeconds, observed,
                { cancelled() || timedOut() })
        } catch VoiceTrial.Problem.notReady {
            if let reason = stopReason(timedOut: timedOut, cancelled: cancelled) {
                return try finish(reason.0, state.detail(reason.1))
            }
            return try finish(.pending, state.detail("Readiness timed out."))
        } catch IndependentCapture.Problem.cancelled {
            let reason = stopReason(timedOut: timedOut, cancelled: cancelled, cancellationThrown: true)!
            return try finish(reason.0, state.detail(reason.1))
        } catch {
            if let reason = stopReason(timedOut: timedOut, cancelled: cancelled) {
                return try finish(reason.0, state.detail(reason.1))
            }
            return try finish(.error, state.detail("Voice diagnostic could not start."))
        }
        if let reason = stopReason(timedOut: timedOut, cancelled: cancelled) {
            let recovered =
                (measurement.preflight?.recovered ?? true)
                && (measurement.outputPreflight?.recovered ?? true)
            return try finish(reason.0, state.detail(reason.1, issue: measurement.issue, recovered: recovered))
        }
        return try save(measurement, state: state, finish: finish)
    }

    private func admit(name: String, detail: String, state: inout VoiceRunState) -> String? {
        if name == "bridgeDefaults" {
            guard store.request.command == "bridge" else { return nil }
            return state.admitBridgeDefaults(detail)
        }
        if name == "startupDefaults" { return nil }
        if ["routeProfileB", "routeFailure", "cleanupRouteFailure"].contains(name) {
            guard store.request.command == "bridge" else { return nil }
            return state.admitRecoveryEvent(name: name, detail: detail)
        }
        state.observe(name: name, detail: detail)
        return detail
    }

    private func measuredOutput(
        endpoints: [String: Endpoint], timedOut: () -> Bool, cancelled: () -> Bool,
        event: (String, String) throws -> Void, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        guard let mode = outputMode else { throw RunContractError.invalidIdentity }
        let measurement: OutputMeasurement
        do {
            measurement = try (collectOutput ?? OutputTrial.live)(endpoints, mode, event, { cancelled() || timedOut() })
        } catch VoiceTrial.Problem.notReady {
            if let result = try stopped(timedOut: timedOut, cancelled: cancelled, finish: finish) { return result }
            return try finish(.pending, "The output trial was not approved.")
        } catch IndependentCapture.Problem.cancelled {
            let reason = stopReason(timedOut: timedOut, cancelled: cancelled, cancellationThrown: true)!
            return try finish(reason.0, reason.0 == .timedOut ? "Worker deadline expired" : "Cancelled")
        } catch {
            if let result = try stopped(timedOut: timedOut, cancelled: cancelled, finish: finish) { return result }
            return try finish(.error, "Output diagnostic could not start.")
        }
        if let result = try stopped(timedOut: timedOut, cancelled: cancelled, finish: finish) { return result }
        try OutputEvidence(
            runID: store.request.runID, requestHash: store.manifest.requestHash,
            measurement: measurement
        ).save(store: store)
        var detail = "Output identification only; hardware gates were not tested."
        if mode.usesMicrophones, let failure = measurement.outputPreflight?.inputFailure {
            detail += " \(failure.diagnostic)"
        }
        return try finish(measurement.outcome, detail)
    }

    private func save(
        _ measurement: VoiceMeasurement, state: VoiceRunState, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        try VoiceEvidence.validate(
            measurement, command: store.request.command, duration: store.request.durationSeconds, fresh: true)
        try VoiceEvidence(
            runID: store.request.runID, requestHash: store.manifest.requestHash,
            measurement: measurement
        ).save(store: store)
        let recovered =
            (measurement.preflight?.recovered ?? true)
            && (measurement.outputPreflight?.recovered ?? true)
        let reason =
            measurement.issue == .responseTimeout
            ? "Response timed out."
            : "Voice transport only; physical destinations and hardware gates were not tested."
        var detail = state.detail(reason, issue: measurement.issue, recovered: recovered)
        if let failure = measurement.outputPreflight?.inputFailure {
            detail += " \(failure.diagnostic)"
        }
        if store.request.command == "bridge", let guidance = state.bridgeGuidance(measurement) {
            detail += " \(guidance)"
        }
        return try finish(measurement.outcome(command: store.request.command), detail)
    }
}
