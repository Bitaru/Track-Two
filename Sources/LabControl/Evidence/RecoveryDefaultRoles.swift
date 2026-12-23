import Foundation

enum RecoveryDefaultRole: String, Codable, Sendable {
    case pairA = "a", pairB = "b", builtIn, other, unavailable
}

struct RecoveryDefaultRoles: Codable, Equatable, Sendable {
    let microphone: RecoveryDefaultRole
    let playback: RecoveryDefaultRole
    let alerts: RecoveryDefaultRole

    func allowsAlertFallback(to after: RecoveryDefaultRoles) -> Bool {
        let pair = microphone
        return (pair == .pairA || pair == .pairB)
            && playback == pair && alerts == (pair == .pairA ? .pairB : .pairA)
            && after.microphone == pair && after.playback == pair && after.alerts == .builtIn
    }
}

enum RecoveryWakePolicy: String, Codable, Sendable {
    case original, allToB, splitAlerts, alertFallback
}
