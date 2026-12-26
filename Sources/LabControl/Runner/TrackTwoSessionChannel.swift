import ConversationCore
import Foundation

/// Frozen in the existing worker request, alongside the ordered pair and duration.
struct TrackTwoStart: Codable, Sendable {
    let conversation: Bool
    let mix: ListeningMix

    var isValid: Bool { mix.hasValidGains && !mix.muted }
}

/// Live controls, not start authorization or proof of release. Each direction has one writer.
/// The already-admitted worker remains the sole owner of audio and the session deadline.
struct TrackTwoSessionChannel: Sendable {
    struct ModeRequest: Codable, Equatable, Sendable {
        let id: UUID
        let enabled: Bool
    }

    struct Command: Codable, Equatable, Sendable {
        let mix: ListeningMix
        let mode: ModeRequest?
    }

    struct Status: Codable, Equatable, Sendable {
        let started: Bool
        let conversation: Bool
        let changing: Bool?
        let stopping: Bool
        let acknowledgedMode: UUID?
        var permissionRequest: UUID?
        var microphoneStatus: PermissionSnapshot.Status?
        var rejectedMode: UUID?
    }

    private struct Message<Value: Codable>: Codable {
        let runID: String
        let token: String
        let value: Value
    }

    let runID: String
    private let token: String
    private let directory: TrackTwoRunDirectory?
    private let commandURL: URL
    private let statusURL: URL

    init(store: RunStore) {
        runID = store.request.runID
        token = store.request.token
        directory = TrackTwoRunDirectory(store.directory)
        commandURL = store.directory.appendingPathComponent("session-controls.json")
        statusURL = store.directory.appendingPathComponent("session-state.json")
    }

    func publishCommand(_ value: Command) throws { try write(value, to: commandURL) }
    func publishStatus(_ value: Status) throws { try write(value, to: statusURL) }
    func readStatus() -> Status? { read(from: statusURL) }

    func readCommand() -> Command? {
        guard let command: Command = read(from: commandURL), command.mix.hasValidGains else { return nil }
        return command
    }

    private func write<Value: Codable>(_ value: Value, to url: URL) throws {
        guard let directory, TrackTwoRunDirectory(directory.url) == directory else {
            throw RunContractError.invalidPath
        }
        let data = try JSONEncoder().encode(Message(runID: runID, token: token, value: value))
        try data.write(to: url, options: .atomic)
    }

    private func read<Value: Codable>(from url: URL) -> Value? {
        guard let directory, TrackTwoRunDirectory(directory.url) == directory,
              let data = try? Data(contentsOf: url),
              let message = try? JSONDecoder().decode(Message<Value>.self, from: data),
              message.runID == runID, message.token == token else { return nil }
        return message.value
    }
}

private extension ListeningMix {
    var hasValidGains: Bool {
        func valid(_ gain: Float) -> Bool { (0...1).contains(gain) }
        return valid(movieA) && valid(movieB) && valid(partnerA) && valid(partnerB)
    }
}
