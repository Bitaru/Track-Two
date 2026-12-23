/// Off the audio thread, sample the same selected routes before and after each turn.
/// A nil profile means busy. The platform adapter must throw on lost identity.
public struct RouteRecovery<Profile: Equatable> {
    public enum Failure: Error { case unstable, cancelled }

    public struct Timing: Codable, Equatable, Sendable {
        /// First observation in the final stable interval, not a radio timestamp.
        public let stableSinceSeconds: Double
        public let waitSeconds: Double
    }

    private var baseline: Profile?
    public init() {}

    /// The lab observed delayed teardown up to 2.2 s. Time alone never proves release.
    public mutating func wait(
        now: () -> Double, sleep: (Double) -> Void,
        observe: () throws -> Profile?, cancelled: () -> Bool,
        progress: () throws -> Void
    ) throws -> Timing {
        let start = now()
        guard start.isFinite else { throw Failure.unstable }
        var previous = start
        var attempts = 0
        var nextProgress = start + 0.5
        var candidate: Profile?
        var since = start
        while true {
            if cancelled() { throw Failure.cancelled }
            let profile = try observe()
            let time = now()
            attempts += 1
            guard time.isFinite, time >= previous, time - start < 8, attempts <= 1000 else {
                throw Failure.unstable
            }
            if time - previous > 0.25 || profile != candidate {
                candidate = profile
                since = time
            }
            previous = time
            let stable = time - start >= 3 && time - since >= 0.5
            if let profile, stable, baseline == nil || profile == baseline {
                if cancelled() { throw Failure.cancelled }
                baseline = profile
                return Timing(stableSinceSeconds: since - start, waitSeconds: time - start)
            }
            if time >= nextProgress {
                try progress()
                nextProgress = time + 0.5
            }
            sleep(0.1)
        }
    }
}
