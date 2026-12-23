extension RecoverySession {
    func transportEvent(_ name: String, _ detail: String) throws {
        if name == "recoveryDefaults" {
            try recordDefaults(detail)
        } else {
            try event(name, detail)
        }
    }

    func recordDefaults(_ detail: String) throws {
        if detail == "accepted",
            lastDefaults == "acceptedAtoB" || lastDefaults == "acceptedSplitAlerts"
                || lastDefaults == "acceptedAlertFallback" {
            return
        }
        if lastDefaults != detail {
            try event("recoveryDefaults", detail)
            lastDefaults = detail
        }
    }
}
