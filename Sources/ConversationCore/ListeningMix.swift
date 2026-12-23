public struct ListeningMix: Equatable, Sendable, Codable {
    public var movieA: Float
    public var movieB: Float
    public var partnerA: Float
    public var partnerB: Float
    public var ducking: Bool
    public var muted: Bool

    public init() {
        movieA = 0.6
        movieB = 0.6
        partnerA = 1
        partnerB = 1
        ducking = true
        muted = false
    }
}
