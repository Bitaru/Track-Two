struct WakeAlertEvidence {
    let incident: String?
    let firstProfileB: String?
    let lastProfileB: String?
    let startupDefaults: String?
    let routeFailure: String?
    let cleanupRouteFailure: String?
    let recoveryRead: String?

    func append(to parts: inout [String]) {
        if let incident { parts.append("Original incident: \(incident).") }
        if let firstProfileB, let lastProfileB {
            parts.append("Original B profile: \(firstProfileB) to \(lastProfileB).")
        }
        if let startupDefaults { parts.append("Original startup defaults: \(startupDefaults).") }
        if let routeFailure { parts.append("Original route failure: \(routeFailure).") }
        if let cleanupRouteFailure { parts.append("Original cleanup route failure: \(cleanupRouteFailure).") }
        if let recoveryRead { parts.append("Original recovery read: \(recoveryRead).") }
    }
}
