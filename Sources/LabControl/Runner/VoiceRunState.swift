import Foundation

struct VoiceRunState {
    enum ClaimError: LocalizedError {
        case completed, claimed, started

        var errorDescription: String? {
            switch self {
            case .completed: "This voice run already completed. Create a new run."
            case .claimed: "This voice run was already claimed. Create a new run."
            case .started: "This voice run already started. Create a new run."
            }
        }
    }

    private static let silentStages = ["anchor", "baseline", "first", "both", "second", "recovery"]
    private(set) var stage: String?
    private(set) var incident: String?
    private var incidentStage: String?
    private var bridgeDefaults: String?
    private var bridgeDefaultsChanged = false
    private var firstProfileB: String?
    private var lastProfileB: String?
    private var startupDefaults: String?
    private var routeFailure: String?
    private var cleanupRouteFailure: String?
    private(set) var cleanupFailed = false
    private var recoveryStage: String?
    private var recoveryPresence: String?
    private var recoveryDefaults: String?
    private var recoveryRead: String?
    private var recoveryStop: String?
    private var recoveryShutdown: String?
    private var recoveryIdle: String?
    private var freshRecovery = false
    private var recoveryStopFailed = false
    private var recoveryStopFailure: String?
    private var recoveryStarted = false
    private var splitWakeAccepted = false
    private var originalWakeEvidence: WakeAlertEvidence?
    private var wakeAlertAligned = false

    static func claim(store: RunStore) throws {
        let directory = store.directory
        try checkPriorRun(directory: directory)
        do {
            try Data().write(to: directory.appendingPathComponent("worker.claim"), options: .withoutOverwriting)
        } catch {
            if (error as NSError).code == NSFileWriteFileExistsError {
                throw ClaimError.claimed
            }
            throw error
        }
        try checkPriorRun(directory: directory)
    }

    private static func checkPriorRun(directory: URL) throws {
        let files = FileManager.default
        if files.fileExists(atPath: directory.appendingPathComponent("result.json").path) {
            throw ClaimError.completed
        }
        if files.fileExists(atPath: directory.appendingPathComponent("heartbeat.json").path) {
            throw ClaimError.started
        }
    }

    mutating func observe(name: String, detail: String) {
        if name == "silentStage", Self.silentStages.contains(detail) {
            stage = detail
        } else if name == "voiceStage", detail == "routing" {
            stage = detail
        } else {
            _ = admitRecoveryEvent(name: name, detail: detail)
        }
    }

    mutating func admitRecoveryEvent(name: String, detail: String) -> String? {
        guard let safe = Self.sanitizedRecoveryEvent(name: name, detail: detail) else { return nil }
        observeRecoveryValue(name: name, detail: safe)
        return safe
    }

    private mutating func observeRecoveryValue(name: String, detail: String) {
        switch name {
        case "recoveryStage": observeRecoveryStage(detail)
        case "recoveryRestartB": observeRestartB(detail)
        case "recoveryPresence": observeRecoveryPresence(detail)
        case "recoveryDefaults": observeRecoveryDefaults(detail)
        case "recoveryRead": recoveryRead = detail
        case "recoveryIdle": recoveryIdle = detail
        case "recoveryShutdown": recoveryShutdown = detail
        case "routeProfileB", "startupDefaults", "routeFailure": observeStartupValue(name: name, detail: detail)
        case "recoveryStop", "recoveryStopFailure", "cleanupRouteFailure":
            observeCleanupValue(name: name, detail: detail)
        default: observeVoiceValue(name: name, detail: detail)
        }
    }

    private mutating func observeRecoveryDefaults(_ detail: String) {
        recoveryDefaults = detail
        if detail == "acceptedSplitAlerts" { splitWakeAccepted = true }
    }

    private mutating func observeRestartB(_ detail: String) {
        if detail == "reopening" {
            incident = nil
            incidentStage = nil
        }
    }

    private mutating func observeStartupValue(name: String, detail: String) {
        switch name {
        case "routeProfileB":
            if firstProfileB == nil { firstProfileB = detail }
            lastProfileB = detail
        case "startupDefaults":
            startupDefaults = detail
            if freshRecovery && splitWakeAccepted && recoveryStage == "verificationWarmup"
                && detail == "builtInAligned" {
                wakeAlertAligned = true
            }
        case "routeFailure": if routeFailure == nil { routeFailure = detail }
        default: break
        }
    }

    private mutating func observeCleanupValue(name: String, detail: String) {
        switch name {
        case "recoveryStop":
            recoveryStop = detail
            if detail == "failed" { recoveryStopFailed = true }
        case "recoveryStopFailure": if recoveryStopFailure == nil { recoveryStopFailure = detail }
        case "cleanupRouteFailure": if cleanupRouteFailure == nil { cleanupRouteFailure = detail }
        default: break
        }
    }

    private mutating func observeRecoveryPresence(_ detail: String) {
        recoveryPresence = detail
        if detail == "idle" { recoveryRead = nil }
    }

    private mutating func observeVoiceValue(name: String, detail: String) {
        switch name {
        case "voiceStage" where detail == "monitoring":
            recoveryStarted = true
            stage = nil
            if recoveryStage != "verificationWarmup" { recoveryStage = "monitoring" }
        case "voiceStage": stage = detail
        case "incident": observeIncident(detail)
        default: break
        }
    }

    private mutating func observeRecoveryStage(_ detail: String) {
        if [
            "initialReady", "initialWarmup", "armed", "confirmingLoss", "lostA", "willSleep", "didWake",
            "waitingForIdle", "verificationReady", "verificationWarmup", "restored", "lateWake", "shutdownTimedOut"
        ].contains(detail) {
            recoveryStage = detail
        }
        if detail != "initialReady" { recoveryStarted = true }
        if detail == "initialWarmup" || detail == "verificationWarmup" {
            if detail == "verificationWarmup", originalWakeEvidence == nil,
                splitWakeAccepted || recoveryDefaults == "acceptedAlertFallback" {
                freezeOriginalWakeEvidence()
            }
            stage = nil
            recoveryStop = nil
            recoveryShutdown = nil
            recoveryIdle = nil
            freshRecovery = detail == "verificationWarmup"
        }
    }

    private mutating func observeIncident(_ reason: String) {
        if reason == "cleanup" { cleanupFailed = true }
        if incident == nil {
            incident = reason
            incidentStage = stage
        }
    }

    mutating func admitBridgeDefaults(_ detail: String) -> String? {
        guard ["changing", "restored", "aligned", "builtInAligned", "unsettled"].contains(detail) else {
            return nil
        }
        if stage == "inputB" {
            if detail == "changing" { bridgeDefaultsChanged = true }
            bridgeDefaults = detail
        }
        return detail
    }

    var recoveryHasStarted: Bool { recoveryStarted }

    var recoveryBlockedByDefaults: Bool {
        recoveryPresence == "idle" && (recoveryDefaults == "changed" || recoveryDefaults == "unavailable")
    }

    func detail(_ reason: String, issue: VoiceIssue? = nil, recovered: Bool = true) -> String {
        var parts = [reason]
        if let stage { parts.append("Stage: \(stage).") }
        if let issue { parts.append("Voice issue: \(issue.rawValue).") }
        if let incident { parts.append("First incident: \(incident).") }
        if cleanupFailed || !recovered { parts.append("Cleanup failed. Do not restart until it is resolved.") }
        appendStartupEvidence(to: &parts)
        return parts.joined(separator: " ")
    }

}

extension VoiceRunState {
    private mutating func freezeOriginalWakeEvidence() {
        originalWakeEvidence = WakeAlertEvidence(
            incident: incident, firstProfileB: firstProfileB, lastProfileB: lastProfileB,
            startupDefaults: startupDefaults, routeFailure: routeFailure,
            cleanupRouteFailure: cleanupRouteFailure, recoveryRead: recoveryRead)
        incident = nil
        incidentStage = nil
        firstProfileB = nil
        lastProfileB = nil
        startupDefaults = nil
        routeFailure = nil
        cleanupRouteFailure = nil
        recoveryRead = nil
    }

    var wakeAlertAlignmentDetail: String? {
        wakeAlertAligned ? "Fresh startup defaults: builtInAligned." : nil
    }

    func recoveryDetail(_ reason: String) -> String {
        var parts = [reason]
        if let recoveryStage { parts.append("Recovery stage: \(recoveryStage).") }
        if let stage { parts.append("Stage: \(stage).") }
        if let incident {
            parts.append("\(originalWakeEvidence == nil ? "First" : "Fresh") incident: \(incident).")
        }
        if let recoveryPresence { parts.append("Recovery presence: \(recoveryPresence).") }
        if let recoveryDefaults { parts.append("Recovery defaults: \(recoveryDefaults).") }
        if let recoveryRead {
            parts.append("\(originalWakeEvidence == nil ? "Recovery" : "Fresh recovery") read: \(recoveryRead).")
        }
        appendRecoveryCleanup(to: &parts)
        appendStartupEvidence(to: &parts)
        return parts.joined(separator: " ")
    }

    private func appendRecoveryCleanup(to parts: inout [String]) {
        if let recoveryStop { parts.append("Recovery stop: \(recoveryStop).") }
        if let recoveryShutdown {
            parts.append("\(freshRecovery ? "Fresh" : "Original") shutdown phase: \(recoveryShutdown).")
        }
        if recoveryStop == "unconfirmed" { parts.append("Local stop is unconfirmed. Do not restart.") }
        if recoveryStopFailed { parts.append("A local stop failed. Do not restart until it is resolved.") }
        if let recoveryStopFailure { parts.append("Stop failure: \(recoveryStopFailure).") }
        if let recoveryIdle {
            parts.append("\(freshRecovery ? "Fresh" : "Original") route idle: \(recoveryIdle).")
        }
    }

    private func appendStartupEvidence(to parts: inout [String]) {
        originalWakeEvidence?.append(to: &parts)
        let prefix = originalWakeEvidence == nil ? "" : "Fresh "
        if let firstProfileB, let lastProfileB {
            parts.append("\(prefix)B profile: \(firstProfileB) to \(lastProfileB).")
        }
        if let startupDefaults {
            parts.append("\(prefix.isEmpty ? "Startup" : "Fresh startup") defaults: \(startupDefaults).")
        }
        if startupDefaults != "builtInAligned", let alignment = wakeAlertAlignmentDetail {
            parts.append(alignment)
        }
        if let routeFailure {
            parts.append("\(prefix.isEmpty ? "Route" : "Fresh route") failure: \(routeFailure).")
        }
        if let cleanupRouteFailure {
            parts.append("\(prefix.isEmpty ? "Cleanup" : "Fresh cleanup") route failure: \(cleanupRouteFailure).")
        }
    }

    func bridgeGuidance(_ measurement: VoiceMeasurement) -> String? {
        guard measurement.issue == .preflight || measurement.issue == .cleanup,
            let preflight = measurement.outputPreflight,
            preflight.starts.count < 2 || (preflight.inputStages?.count ?? 0) < 3,
            measurement.phases.isEmpty, measurement.rounds.isEmpty
        else { return nil }
        if let failure = preflight.inputFailure, failure.reason == .noSignal {
            return noSignalGuidance(failure.role)
        }
        guard preflight.issue == .route, incident == "route" else { return nil }
        let observation: String
        switch incidentStage {
        case "inputB":
            observation = "The route check failed during microphone B startup."
        case "outputA":
            observation = "The route check failed during output A startup."
        default:
            return nil
        }
        var guidance = observation
        if incidentStage == "inputB", bridgeDefaultsChanged, bridgeDefaults == "unsettled" {
            guidance += " Startup stopped because the system sound did not reach an accepted stable state."
        }
        guidance += " Keep both headsets connected to the Mac, not nearby phones."
        guidance += " Seat both headsets securely."
        guidance += " Make sure that both selected pairs are idle on the Mac."
        return guidance
    }

    private func noSignalGuidance(_ role: InputFailure.Role) -> String {
        let microphones: String
        switch role {
        case .aInput: microphones = "microphone A"
        case .bInput: microphones = "microphone B"
        case .both: microphones = "both microphones"
        }
        return "Keep both headsets connected to the Mac, not nearby phones. "
            + "During muted warmup, count aloud near \(microphones)."
    }
}
