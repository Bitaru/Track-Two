/// Level comparisons for a staged capture. These are not proof of physical independence.
public struct StagedIdentity: Codable, Equatable, Sendable {
    public enum Finding: String, Codable, Equatable, Sendable {
        case separated, inconclusive, incomplete
    }

    public struct Segment: Codable, Equatable, Sendable {
        public let cue: String
        /// Start and duration of the accepted observed windows, relative to the first joint window.
        public let start: Double
        public let duration: Double
        public let firstRMS: Double
        public let secondRMS: Double
    }

    /// The immutable request duration identifies the timeline for report replay.
    public enum Schedule: Double, Sendable {
        case original = 16
        case paced = 35
    }

    public static let duration = Schedule.paced.rawValue
    public let finding: Finding
    public let segments: [Segment]

    public static func cue(at seconds: Double) -> String? {
        guard seconds >= 0, let phase = phases.first(where: { seconds < $0.end }) else { return nil }
        return seconds < phase.start ? "pause-\(phase.cue)" : phase.cue
    }

    // Gaps are quiet handoffs. They never contribute to the initial quiet baseline.
    static let phases: [(cue: String, start: Double, end: Double)] = [
        ("quiet", 0, 2), ("a", 2, 7), ("b", 9, 14),
        ("both", 16, 21), ("b", 23, 28), ("a", 30, duration),
    ]

    static let originalPhases: [(cue: String, start: Double, end: Double)] = [
        ("quiet", 0, 2), ("a", 2, 5), ("b", 5, 8),
        ("both", 8, 10), ("b", 10, 13), ("a", 13, 16),
    ]

    static func evaluate(_ segments: [Segment], complete: Bool) -> Self {
        guard complete, segments.count == phases.count,
            zip(segments, phases).allSatisfy({ $0.0.cue == $0.1.cue && $0.0.duration >= 1 })
        else {
            return Self(finding: .incomplete, segments: segments)
        }
        let quiet = segments[0]
        func active(_ level: Double, quiet: Double) -> Bool {
            level >= 0.001 && level >= 3 * quiet
        }
        func dominant(_ level: Double, peer: Double, quiet: Double) -> Bool {
            active(level, quiet: quiet) && level >= 3 * peer
        }
        let separated =
            [1, 5].allSatisfy {
                dominant(segments[$0].firstRMS, peer: segments[$0].secondRMS, quiet: quiet.firstRMS)
            }
            && [2, 4].allSatisfy {
                dominant(segments[$0].secondRMS, peer: segments[$0].firstRMS, quiet: quiet.secondRMS)
            } && active(segments[3].firstRMS, quiet: quiet.firstRMS)
            && active(segments[3].secondRMS, quiet: quiet.secondRMS)
        return Self(finding: separated ? .separated : .inconclusive, segments: segments)
    }
}
