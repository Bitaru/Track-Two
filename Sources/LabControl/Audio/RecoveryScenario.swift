public enum RecoveryScenario: String, Codable, Sendable {
    case reconnect
    case sleepWake = "sleep-wake"

    public var command: String { "recovery-\(rawValue)" }
    public static let duration: Double = 180
    var actionLimit: Double { self == .sleepWake ? 45 : 20 }

    public init?(command: String) {
        guard command.hasPrefix("recovery-") else { return nil }
        self.init(rawValue: String(command.dropFirst("recovery-".count)))
    }
}
