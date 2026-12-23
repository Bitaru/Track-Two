public enum ListeningDuration: Double, CaseIterable, Codable, Hashable, Sendable {
    case trial = 30
    case fiveMinutes = 300
    case thirtyMinutes = 1800
    #if TRACK_TWO_BETA
    case movie = 10800
    public static let standalone: ListeningDuration = .movie
    #else
    public static let standalone: ListeningDuration = .trial
    #endif
}
