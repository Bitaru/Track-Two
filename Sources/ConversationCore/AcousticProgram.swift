public struct AcousticProgram: Equatable, Sendable {
    public enum Series: String, Codable, Sendable {
        case pilot, measure
    }

    public enum Block: String, Codable, CaseIterable, Sendable {
        case muted, normal, shifted
    }

    public static let interval: Double = 3
    public static let shiftMilliseconds = 100

    public let direction: VoiceDirection
    public let series: Series

    public init?(direction: String, series: String) {
        switch direction {
        case "ab": self.direction = .aToB
        case "ba": self.direction = .bToA
        default: return nil
        }
        guard let series = Series(rawValue: series) else { return nil }
        self.series = series
    }

    public init?(command: String) {
        switch command {
        case "bridge-acoustic-ab-pilot": self.init(direction: "ab", series: "pilot")
        case "bridge-acoustic-ba-pilot": self.init(direction: "ba", series: "pilot")
        case "bridge-acoustic-ab-measure": self.init(direction: "ab", series: "measure")
        case "bridge-acoustic-ba-measure": self.init(direction: "ba", series: "measure")
        default: return nil
        }
    }

    public var command: String {
        "bridge-acoustic-\(direction == .aToB ? "ab" : "ba")-\(series.rawValue)"
    }

    public var duration: Double { Double(total) * Self.interval }
    public var total: Int { count(.muted) + count(.normal) + count(.shifted) }

    public func count(_ block: Block) -> Int {
        switch block {
        case .muted, .shifted: 4
        case .normal: series == .pilot ? 4 : 36
        }
    }

    public func seconds(_ block: Block) -> Double { Double(count(block)) * Self.interval }

    public func block(at index: Int) -> Block? {
        guard index >= 0, index < total else { return nil }
        if index < count(.muted) { return .muted }
        if index < count(.muted) + count(.normal) { return .normal }
        return .shifted
    }
}
