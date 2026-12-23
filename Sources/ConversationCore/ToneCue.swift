public enum ToneCue: String, Codable, Sendable {
    case referenceLow, referenceHigh
    case leftLow, leftHigh, rightLow, rightHigh
    case lowLeftHighRight, highLeftLowRight, silent

    public var left: VoiceTone? {
        switch self {
        case .referenceLow, .leftLow, .lowLeftHighRight: .low
        case .referenceHigh, .leftHigh, .highLeftLowRight: .high
        case .rightLow, .rightHigh, .silent: nil
        }
    }

    public var right: VoiceTone? {
        switch self {
        case .referenceLow, .rightLow, .highLeftLowRight: .low
        case .referenceHigh, .rightHigh, .lowLeftHighRight: .high
        case .leftLow, .leftHigh, .silent: nil
        }
    }

    public var direction: VoiceDirection {
        switch self {
        case .leftLow, .leftHigh: .bToA
        case .rightLow, .rightHigh: .aToB
        case .referenceLow, .referenceHigh, .lowLeftHighRight, .highLeftLowRight: .both
        case .silent: .silent
        }
    }

    public var expectedAnswer: VoiceAnswer? {
        switch self {
        case .referenceLow, .referenceHigh: nil
        case .leftLow, .rightLow: .low
        case .leftHigh, .rightHigh: .high
        case .lowLeftHighRight, .highLeftLowRight: .both
        case .silent: .neither
        }
    }

    public static let references: [ToneCue] = [.referenceLow, .referenceHigh]
    public static let deck: [ToneCue] = [
        .leftLow, .leftLow, .leftHigh, .leftHigh,
        .rightLow, .rightLow, .rightHigh, .rightHigh,
        .lowLeftHighRight, .lowLeftHighRight, .highLeftLowRight, .highLeftLowRight,
        .silent, .silent, .silent, .silent
    ]

    public static func acceptsPrefix(_ cues: [ToneCue]) -> Bool {
        var remaining = deck
        for cue in cues {
            guard let index = remaining.firstIndex(of: cue) else { return false }
            remaining.remove(at: index)
        }
        return true
    }

    public static func shuffled(for directions: [VoiceDirection]) throws -> [ToneCue] {
        guard directions.count == deck.count,
            VoiceDirection.allCases.allSatisfy({ direction in
                directions.filter { $0 == direction }.count == deck.filter { $0.direction == direction }.count
            })
        else { throw SoloProgram.Problem.invalidOrder }
        var left = deck.filter { $0.direction == .bToA }.shuffled()
        var right = deck.filter { $0.direction == .aToB }.shuffled()
        var both = deck.filter { $0.direction == .both }.shuffled()
        return directions.map { direction in
            switch direction {
            case .bToA: left.removeLast()
            case .aToB: right.removeLast()
            case .both: both.removeLast()
            case .silent: .silent
            }
        }
    }
}
