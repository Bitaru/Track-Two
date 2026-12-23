import ConversationCore

public enum OutputMode: String, Codable, Sendable {
    case bOnly = "b-only"
    case bDuplex = "b-duplex"
    case bAddMicA = "b-add-mic-a"
    case bAddOutputA = "b-add-output-a"
    case pitchPairs = "pitch-pairs"
    case baMics = "ba-mics"
    case abNoMics = "ab-no-mics"

    public var command: String { "output-" + rawValue }

    public init?(command: String) {
        guard command.hasPrefix("output-") else { return nil }
        self.init(rawValue: String(command.dropFirst("output-".count)))
    }

    public var duration: Double { self == .pitchPairs ? 180 : 60 }

    var startsALast: Bool { self == .bAddOutputA || self == .pitchPairs }
    var roundCount: Int { self == .pitchPairs ? 16 : 4 }

    var usesMicrophones: Bool {
        self == .baMics || self == .bDuplex || self == .bAddMicA || startsALast
    }

    var onlyOutputB: Bool { self == .bOnly || self == .bDuplex || self == .bAddMicA }

    var requiredInputStages: Int {
        switch self {
        case .bDuplex: 1
        case .bAddMicA: 2
        case .bAddOutputA, .pitchPairs: 3
        default: 0
        }
    }

    var targets: [VoiceDirection] {
        switch self {
        case .bOnly, .bDuplex, .bAddMicA: [.aToB, .aToB, .silent, .silent]
        case .baMics, .abNoMics, .bAddOutputA: [.aToB, .bToA, .both, .silent]
        case .pitchPairs: ToneCue.deck.map(\.direction)
        }
    }

    func acceptsPrefix(_ directions: [VoiceDirection]) -> Bool {
        var remaining = targets
        for direction in directions {
            guard let index = remaining.firstIndex(of: direction) else { return false }
            remaining.remove(at: index)
        }
        return true
    }
}
