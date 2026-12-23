import Foundation

extension VoiceRunState {
    private static let recoveryStages = [
        "initialReady", "initialWarmup", "armed", "confirmingLoss", "lostA", "willSleep", "didWake",
        "waitingForIdle", "verificationReady", "verificationWarmup", "restored",
        "notReady", "noAction", "noWake", "unavailable", "recheckDeclined", "unexpectedChange",
        "preflightFailed", "stopFailed", "verificationFailed", "unstable", "timing", "lateWake", "shutdownTimedOut"
    ]
    private static let recoveryValues: [String: [String]] = [
        "recoveryStage": recoveryStages,
        "recoveryPresence": ["partial", "missingA", "missingOther", "busy", "idle", "unreadable"],
        "recoveryDefaults": [
            "changed", "unavailable", "accepted", "acceptedAtoB", "acceptedSplitAlerts", "acceptedAlertFallback"
        ],
        "recoveryStop": ["succeeded", "failed", "unconfirmed"],
        "recoveryRestartB": ["rechecking", "reopening", "verified"],
        "recoveryShutdown": ["queued", "outputA", "outputB", "inputA", "inputB", "idle", "release"],
        "recoveryIdle": ["confirmed", "unavailable"],
        "voiceStage": ["inputB", "outputB", "inputA", "outputA", "monitoring"],
        "routeProfileB": ["virtual", "voice", "media", "unknown"],
        "startupDefaults": ["changing", "restored", "aligned", "builtInAligned", "builtInFallback", "unsettled"],
        "routeFailure": [
            "input", "media", "system", "multiple", "unavailable", "unsettled",
            "disconnected", "identity", "busy", "format", "quiescing", "read"
        ],
        "cleanupRouteFailure": [
            "input", "media", "system", "multiple", "unavailable", "unsettled",
            "disconnected", "identity", "busy", "format", "quiescing", "read"
        ]
    ]
    private static let recoveryMessages = [
        "progress": "Output control: monitoring playback.",
        "settling": "Waiting for both selected routes to idle.",
        "idle": "Selected routes reached idle."
    ]

    static func sanitizedRecoveryEvent(name: String, detail: String) -> String? {
        if let values = recoveryValues[name] {
            if values.contains(detail) { return detail }
            if (name == "routeFailure" || name == "cleanupRouteFailure")
                && RecoveryRouteFault.accepts(detail) { return detail }
            return nil
        }
        if let message = recoveryMessages[name] { return message }
        switch name {
        case "recoveryRead": return validRecoveryRead(detail) ? detail : nil
        case "recoveryStopFailure": return validStopFailure(detail) ? detail : nil
        case "incident":
            let reason = String(detail.split(separator: ":", maxSplits: 1).first ?? "")
            return ["route", "input", "output", "format", "timing", "cleanup"].contains(reason) ? reason : nil
        default: return nil
        }
    }

    private static func validRecoveryRead(_ detail: String) -> Bool {
        let fields = detail.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 4, validReadPrefixes(fields) else { return false }
        let phase = fields[0].dropFirst(6)
        let role = fields[1].dropFirst(5)
        let selector = fields[2].dropFirst(9)
        let status = fields[3].dropFirst(7)
        guard ["loss", "return", "initial", "recheck", "monitor", "cleanup"].contains(phase),
            ["aInput", "aOutput", "bInput", "bOutput", "other", "unknown"].contains(role)
        else { return false }
        return validReadNumbers(selector: selector, status: status)
    }

    private static func validReadPrefixes(_ fields: [Substring]) -> Bool {
        fields[0].hasPrefix("phase=") && fields[1].hasPrefix("role=")
            && fields[2].hasPrefix("selector=") && fields[3].hasPrefix("status=")
    }

    private static func validReadNumbers(selector: Substring, status: Substring) -> Bool {
        guard let selectorValue = UInt32(selector), String(selectorValue) == selector,
            let statusValue = Int32(status), String(statusValue) == status
        else { return false }
        return true
    }

    private static func validStopFailure(_ detail: String) -> Bool {
        let fields = detail.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 2, ["role=aOutput", "role=bOutput", "role=unknown"].contains(fields[0]),
            fields[1].hasPrefix("status=")
        else { return false }
        let status = fields[1].dropFirst(7)
        guard let value = Int32(status) else { return false }
        return String(value) == status
    }
}
