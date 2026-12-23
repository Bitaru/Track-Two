import Foundation

public enum VoiceLatencyMethod: String, Codable, Sendable {
    case sharedClockAcoustic, syntheticMarkers, softwareLoop
}

public enum VoiceMarkerExclusion: String, Codable, Sendable {
    case clipped, ambiguous, directSound, missing
}

public struct VoiceMarker: Codable, Sendable {
    public let sourceFrame: Int64?
    public let receivedFrame: Int64?
    public let exclusion: VoiceMarkerExclusion?

    public init(sourceFrame: Int64?, receivedFrame: Int64?, exclusion: VoiceMarkerExclusion? = nil) {
        self.sourceFrame = sourceFrame
        self.receivedFrame = receivedFrame
        self.exclusion = exclusion
    }
}

public struct VoiceLatencyDirection: Encodable, Sendable {
    public let validCount: Int
    public let excludedCount: Int
    public let exclusions: [String: Int]
    public let p95Milliseconds: Double?
    public let decision: String
}

public enum VoiceLatencyPolicy {
    public static func analyze(
        _ markers: [VoiceMarker], sampleRateHz: Int, softwareOnly: Bool = false
    ) -> VoiceLatencyDirection {
        var sources: [Int64: Int] = [:]
        var receivers: [Int64: Int] = [:]
        for marker in markers {
            if let value = marker.sourceFrame { sources[value, default: 0] += 1 }
            if let value = marker.receivedFrame { receivers[value, default: 0] += 1 }
        }
        var exclusions: [String: Int] = [:]
        var delays: [Int64] = []
        for marker in markers {
            let reason = exclusion(marker, sources: sources, receivers: receivers)
            if let reason {
                exclusions[reason, default: 0] += 1
            } else if let source = marker.sourceFrame, let received = marker.receivedFrame {
                delays.append(received - source)
            }
        }
        delays.sort()
        let p95 =
            delays.count >= 30
            ? Double(delays[delays.count - delays.count / 20 - 1]) * 1_000 / Double(sampleRateHz) : nil
        return VoiceLatencyDirection(
            validCount: delays.count, excludedCount: markers.count - delays.count,
            exclusions: exclusions, p95Milliseconds: p95, decision: decision(p95, softwareOnly: softwareOnly))
    }

    private static func exclusion(_ marker: VoiceMarker, sources: [Int64: Int], receivers: [Int64: Int]) -> String? {
        if let exclusion = marker.exclusion { return exclusion.rawValue }
        guard let source = marker.sourceFrame, let received = marker.receivedFrame else { return "missing" }
        if source < 0 || received <= source { return "noncausal" }
        if sources[source, default: 0] > 1 || receivers[received, default: 0] > 1 { return "repeated" }
        return nil
    }

    private static func decision(_ p95: Double?, softwareOnly: Bool) -> String {
        guard let p95 else { return "insufficient" }
        if softwareOnly { return "softwareOnly" }
        if p95 <= 150 { return "preferred" }
        if p95 <= 200 { return "listenerAcceptanceRequired" }
        if p95 <= 300 { return "productDecisionRequired" }
        return "rejectNaturalConversation"
    }
}
