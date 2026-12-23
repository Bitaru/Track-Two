import Foundation

enum RecoveryStopPhase: String, Codable, Sendable {
    case queued, outputA, outputB, inputA, inputB, idle, release
}

struct RecoveryShutdownEvidence: Codable, Sendable {
    let phase: RecoveryStopPhase
    let elapsedSeconds: Double
}

struct RecoveryShutdownExpired: Error {
    let preflight: OutputPreflight
    let shutdown: RecoveryShutdownEvidence
}
