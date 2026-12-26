import Foundation

public enum RunContractError: Error, Equatable {
    case unsupportedSchema, invalidDuration, invalidPath, invalidIdentity, incompleteResult, invalidGate
}

public enum RunOutcome: String, Codable, Sendable {
    case passed, failed, pending, invalid, error, busy, timedOut, cancelled

    public var exitCode: Int32 {
        switch self {
        case .passed: 0
        case .failed: 2
        case .pending: 3
        case .invalid: 4
        case .error: 5
        case .busy: 6
        case .timedOut: 124
        case .cancelled: 130
        }
    }
}

public enum GateStatus: String, Codable, Sendable {
    case pass = "PASS", fail = "FAIL", inconclusive = "INCONCLUSIVE", notTested = "NOT_TESTED"
}

public enum EvidenceKind: String, Codable, Sendable {
    case automaticMeasurement, fixtureMeasurement, operatorAttestation, syntheticTest, none
}

public enum GateName: String, Codable, CaseIterable, Sendable {
    case inputTransport, microphoneIndependence, outputAddressing, acousticCrossRouting
    case latency, voiceQuality, mediaCompatibility
}

public struct GateEvidence: Codable, Sendable {
    public let status: GateStatus
    public let reason: String
    public let kind: EvidenceKind
    public let reference: String?

    public init(status: GateStatus, reason: String, kind: EvidenceKind, reference: String? = nil) {
        self.status = status
        self.reason = reason
        self.kind = kind
        self.reference = reference
    }

    public static let notTested = GateEvidence(status: .notTested, reason: "Not tested", kind: .none)
}

public struct RunRequest: Codable, Sendable {
    public let schemaVersion: Int
    public let runID: String
    public let token: String
    public let command: String
    public let selectionJSON: Data?
    public let configHash: String
    public let buildHash: String
    public let durationSeconds: Double
    public let deadline: Date
    public let resumedFrom: VoiceResume?
    var trackTwoStart: TrackTwoStart? = nil
}

public struct RunManifest: Codable, Sendable {
    public let schemaVersion: Int
    public let runID: String
    public let requestHash: String
    public let configHash: String
    public let buildHash: String
    public let commit: String?
    public let environment: [String: String]
}

public struct RunHeartbeat: Codable, Sendable {
    public let schemaVersion: Int
    public let runID: String
    public let token: String
    public let requestHash: String
    public let configHash: String
    public let buildHash: String
    public let workerPID: Int32
    public let sequence: UInt64
    public let progress: String

    public init(request: RunRequest, requestHash: String, workerPID: Int32, sequence: UInt64, progress: String) {
        self.schemaVersion = 1
        self.runID = request.runID
        self.token = request.token
        self.requestHash = requestHash
        self.configHash = request.configHash
        self.buildHash = request.buildHash
        self.workerPID = workerPID
        self.sequence = sequence
        self.progress = progress
    }
}

public struct RunResult: Codable, Sendable {
    public let schemaVersion: Int
    public let runID: String
    public let token: String
    public let requestHash: String
    public let configHash: String
    public let buildHash: String
    public let complete: Bool
    public let outcome: RunOutcome
    public let gates: [GateName: GateEvidence]
    public let limitations: [String]

    public init(request: RunRequest, requestHash: String, complete: Bool, outcome: RunOutcome,
                gates: [GateName: GateEvidence] = [:], limitations: [String] = []) {
        self.schemaVersion = 1
        self.runID = request.runID
        self.token = request.token
        self.requestHash = requestHash
        self.configHash = request.configHash
        self.buildHash = request.buildHash
        self.complete = complete
        self.outcome = outcome
        self.gates = Dictionary(uniqueKeysWithValues: GateName.allCases.map { ($0, gates[$0] ?? .notTested) })
        self.limitations = limitations
    }

    public func validateGates() throws {
        guard Set(gates.keys) == Set(GateName.allCases) else { throw RunContractError.invalidGate }
        for gate in gates.values {
            guard !gate.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  gate.status != .pass || (gate.kind != .syntheticTest && gate.kind != .none),
                  gate.status == .notTested || (gate.reference?.isEmpty == false && gate.kind != .none)
            else { throw RunContractError.invalidGate }
        }
    }
}

public struct RunEvent: Codable, Sendable {
    public let schemaVersion: Int
    public let monotonicNanoseconds: UInt64
    public let name: String
    public let detail: String
}
