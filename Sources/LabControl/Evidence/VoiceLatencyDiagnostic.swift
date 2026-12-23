import ConversationCore
import Foundation

public struct VoiceLatencyReport: Encodable, Sendable {
    public let complete: Bool
    public let method: VoiceLatencyMethod
    public let synthetic: Bool
    public let sampleRateHz: Int
    public let aToB: VoiceLatencyDirection
    public let bToA: VoiceLatencyDirection
    public let latency: GateStatus = .notTested
    public let conversationGate: GateStatus = .notTested

    private enum CodingKeys: String, CodingKey {
        case complete, method, synthetic, sampleRateHz, aToB, bToA, latency
        case conversationGate = "h4"
    }
}

public enum VoiceLatencyDiagnostic {
    public enum Problem: Error { case malformed }

    private struct Input: Decodable {
        let schemaVersion: Int
        let method: VoiceLatencyMethod
        let sampleRateHz: Int
        let aToB: [VoiceMarker]
        let bToA: [VoiceMarker]
    }

    public static func analyze(_ data: Data) throws -> VoiceLatencyReport {
        guard data.count <= 262_144, let input = try? JSONDecoder().decode(Input.self, from: data),
            input.schemaVersion == 1, (8_000...384_000).contains(input.sampleRateHz),
            input.method != .softwareLoop
        else { throw Problem.malformed }
        let forward = VoiceLatencyPolicy.analyze(input.aToB, sampleRateHz: input.sampleRateHz)
        let reverse = VoiceLatencyPolicy.analyze(input.bToA, sampleRateHz: input.sampleRateHz)
        return VoiceLatencyReport(
            complete: forward.validCount >= 30 && reverse.validCount >= 30,
            method: input.method, synthetic: input.method == .syntheticMarkers,
            sampleRateHz: input.sampleRateHz, aToB: forward, bToA: reverse)
    }

    public static func rehearse() throws -> VoiceLatencyRehearsal {
        try VoiceLatencyRehearsal.run()
    }
}
