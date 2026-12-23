import ConversationCore
import Foundation

typealias RecoveryCollector = ([String: Endpoint], RecoveryScenario, (String, String) throws -> Void, () -> Bool) throws
    -> RecoveryMeasurement

struct RecoveryOperation {
    let store: RunStore
    let scenario: RecoveryScenario
    let permission: PermissionSnapshot?
    let collect: RecoveryCollector?
    let fence: RecoveryShutdownFence

    func run(
        inventory: () throws -> [Endpoint], timedOut: () -> Bool, cancelled: () -> Bool,
        event: (String, String) throws -> Void, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        guard let permission, let data = store.request.selectionJSON else { throw RunContractError.invalidIdentity }
        guard permission.status == .authorized else { return try finish(.pending, permission.nextAction) }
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
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        return nil
    }

    private func measured(
        endpoints: [String: Endpoint], timedOut: () -> Bool, cancelled: () -> Bool,
        event: (String, String) throws -> Void, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        var state = VoiceRunState()
        let observed: (String, String) throws -> Void = { name, detail in
            guard let safe = state.admitRecoveryEvent(name: name, detail: detail) else { return }
            try event(name, safe)
        }
        let measurement: RecoveryMeasurement
        do {
            if let collect {
                measurement = try collect(endpoints, scenario, observed, { cancelled() || timedOut() })
            } else {
                measurement = try RecoveryTrial.live(
                    endpoints: endpoints, scenario: scenario, event: observed,
                    cancelled: { cancelled() || timedOut() }, fence: fence)
            }
        } catch IndependentCapture.Problem.cancelled {
            let expired = timedOut()
            return try finish(
                expired ? .timedOut : .cancelled,
                state.recoveryDetail(expired ? "Worker deadline expired." : "Cancelled."))
        } catch {
            if timedOut() { return try finish(.timedOut, state.recoveryDetail("Worker deadline expired.")) }
            if cancelled() { return try finish(.cancelled, state.recoveryDetail("Cancelled.")) }
            let reason =
                state.recoveryHasStarted
                ? "Recovery diagnostic stopped without complete evidence."
                : "Recovery diagnostic could not start."
            return try finish(.error, state.recoveryDetail(reason))
        }
        guard !measurement.synthetic, measurement.scenario == scenario else { throw RunContractError.invalidIdentity }
        if timedOut() {
            return try finish(
                .timedOut, interruptionDetail("Worker deadline expired.", measurement: measurement, state: state))
        }
        if cancelled() {
            return try finish(.cancelled, interruptionDetail("Cancelled.", measurement: measurement, state: state))
        }
        try RecoveryEvidence(
            runID: store.request.runID, requestHash: store.manifest.requestHash, measurement: measurement
        ).save(store: store)
        return try finish(measurement.outcome, resultDetail(measurement: measurement, state: state))
    }

    private func interruptionDetail(
        _ reason: String, measurement: RecoveryMeasurement, state: VoiceRunState
    ) -> String {
        var detail = state.recoveryDetail(reason)
        guard measurement.bRestartProof != nil, let prior = measurement.beforeBRestart else { return detail }
        if let failure = prior.inputFailure {
            detail += " Before B restart: \(failure.diagnostic)"
        }
        if let final = measurement.second {
            if let stop = final.localStopSucceeded {
                detail += " Final local stop: \(stop ? "succeeded" : "failed")."
                if !stop { detail += " Do not restart until it is resolved." }
            } else {
                detail += " Final local stop: unconfirmed. Do not restart."
            }
            detail += " Final cleanup recovered: \(final.recovered)."
            if final.recovered { detail += " Final route idle: confirmed." }
            if let failure = final.inputFailure {
                detail += " Fresh preflight: \(failure.diagnostic)"
            }
        } else {
            detail += " Final fresh preflight was not completed."
        }
        return detail
    }

    private func resultDetail(measurement: RecoveryMeasurement, state: VoiceRunState) -> String {
        var detail = measurement.detail
        if measurement.finding == .unavailable && state.recoveryBlockedByDefaults {
            detail = "The selected routes returned to idle, but the system defaults did not match."
        }
        let originalIdleUnavailable =
            measurement.finding == .restored && measurement.scenario == .reconnect
            && measurement.first?.recovered == false && measurement.first?.localStopSucceeded == true
        if originalIdleUnavailable {
            detail += " Original route idle was unavailable after disconnect. Local streams stopped."
        }
        if measurement.outcome != .passed {
            detail = state.recoveryDetail(detail)
        } else if let alignment = state.wakeAlertAlignmentDetail {
            detail += " \(alignment)"
        }
        if let failure = measurement.first?.inputFailure {
            detail += " Original preflight: \(failure.diagnostic)"
        }
        if let failure = measurement.beforeBRestart?.inputFailure {
            detail += " Before B restart: \(failure.diagnostic)"
            if measurement.second == nil { detail += " Final fresh preflight was not completed." }
        }
        if let failure = measurement.second?.inputFailure {
            detail += " Fresh preflight: \(failure.diagnostic)"
        }
        return detail
    }
}
