/// Input-only diagnostic. Capture must stop and drain its session before returning.
public enum MicrophoneHandoff {
    public enum Role: String, Codable, Sendable { case first = "a", second = "b" }
    public enum Finding: String, Codable, Sendable { case completed, silent, noFrames }
    public static let order: [Role] = [.first, .second, .first]

    public struct Observation: Codable, Sendable {
        public let frames: UInt64
        public let nonzeroSamples: UInt64
        public let firstFramesSeconds: Double?
        public let firstSignalSeconds: Double?

        public init(frames: UInt64, nonzeroSamples: UInt64, firstFramesSeconds: Double?, firstSignalSeconds: Double?) {
            self.frames = frames
            self.nonzeroSamples = nonzeroSamples
            self.firstFramesSeconds = firstFramesSeconds
            self.firstSignalSeconds = firstSignalSeconds
        }
    }

    public struct Turn: Codable, Sendable {
        public let role: Role
        public let input: Observation
        public let idleObservedSeconds: Double
        public let guardSeconds: Double
    }

    public struct Report: Codable, Sendable {
        public let synthetic: Bool
        public let turns: [Turn]
        public var finding: Finding {
            guard let last = turns.last, last.input.frames > 0 else { return .noFrames }
            return last.input.nonzeroSamples > 0 ? .completed : .silent
        }
    }

    public static func measure<Profile>(synthetic: Bool, waitForIdle: () throws -> RouteRecovery<Profile>.Timing,
                                        capture: (Role) throws -> Observation) rethrows -> Report {
        var turns: [Turn] = []
        _ = try waitForIdle()
        for role in order {
            let input = try capture(role)
            let release = try waitForIdle()
            turns.append(Turn(role: role, input: input, idleObservedSeconds: release.stableSinceSeconds,
                              guardSeconds: release.waitSeconds))
            if input.frames == 0 || input.nonzeroSamples == 0 { break }
        }
        return Report(synthetic: synthetic, turns: turns)
    }
}
