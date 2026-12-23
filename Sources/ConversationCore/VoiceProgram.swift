public enum VoiceDirection: String, Codable, Sendable, CaseIterable {
    case aToB, bToA, both, silent

    public var sendsA: Bool { self == .aToB || self == .both }
    public var sendsB: Bool { self == .bToA || self == .both }
}

public enum VoiceTone: Int, Codable, Sendable {
    case low = 520
    case high = 1180
}

public enum VoiceAnswer: String, Codable, Sendable {
    case left, right, low, high, both, neither
}

public struct SoloRound: Codable, Equatable, Sendable {
    public var direction: VoiceDirection
    public var answer: VoiceAnswer

    public init(direction: VoiceDirection, answer: VoiceAnswer) {
        self.direction = direction
        self.answer = answer
    }

    public var matches: Bool {
        switch direction {
        case .aToB: answer == .right
        case .bToA: answer == .left
        case .both: answer == .both
        case .silent: answer == .neither
        }
    }
}

public struct SoloProgram {
    public enum Problem: Error {
        case invalidOrder, complete, incomplete
    }

    private let order: [VoiceDirection]
    public private(set) var rounds: [SoloRound] = []

    public init(order: [VoiceDirection]) throws {
        guard order.count == VoiceDirection.allCases.count,
            Set(order).count == VoiceDirection.allCases.count
        else {
            throw Problem.invalidOrder
        }
        self.order = order
    }

    public var current: VoiceDirection? {
        rounds.count < order.count ? order[rounds.count] : nil
    }

    public mutating func record(_ answer: VoiceAnswer) throws {
        guard let direction = current else { throw Problem.complete }
        guard answer != .low, answer != .high else { throw Problem.invalidOrder }
        rounds.append(SoloRound(direction: direction, answer: answer))
    }

    public static func validate(_ rounds: [SoloRound]) throws -> Bool {
        guard rounds.count == VoiceDirection.allCases.count else { throw Problem.incomplete }
        guard Set(rounds.map(\.direction)).count == VoiceDirection.allCases.count,
            rounds.allSatisfy({ $0.answer != .low && $0.answer != .high })
        else {
            throw Problem.invalidOrder
        }
        return rounds.allSatisfy(\.matches)
    }
}

public struct VoiceProgram {
    public enum Problem: Error { case invalidDuration }

    private let seconds: Double

    public init(seconds: Double) throws {
        guard seconds.isFinite, seconds >= 1, seconds <= 300,
            seconds.rounded(.towardZero) == seconds
        else {
            throw Problem.invalidDuration
        }
        self.seconds = seconds
    }

    public func direction(at elapsed: Double) -> VoiceDirection? {
        guard elapsed.isFinite, elapsed >= 0 else { return nil }
        if elapsed < 2 { return .aToB }
        if elapsed < 4 { return .bToA }
        if elapsed < 4 + seconds { return .both }
        return nil
    }
}
