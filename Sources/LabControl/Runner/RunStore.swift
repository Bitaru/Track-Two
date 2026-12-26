import ConversationCore
import CryptoKit
import Darwin
import Foundation

public final class RunStore {
    public let directory: URL
    public let request: RunRequest
    public let manifest: RunManifest
    private let eventLock = NSLock()
    private var lastEventTime: UInt64 = 0

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private init(directory: URL, request: RunRequest, manifest: RunManifest) {
        self.directory = directory
        self.request = request
        self.manifest = manifest
    }

    static func validateConfiguration(command: String, selectionJSON: Data?, inventory: [Endpoint]?) throws {
        if command.hasPrefix("recovery"), RecoveryScenario(command: command) == nil {
            throw RunContractError.invalidIdentity
        }
        let needsPair = AACPStart(rawValue: command) != nil
            || command == "connect-b" || ArbiterMode(rawValue: command) != nil
        if VoiceEvidence.supports(command) || OutputMode(command: command) != nil
            || needsPair || RecoveryScenario(command: command) != nil || command == "listen" {
            guard let selectionJSON else { throw RunContractError.invalidIdentity }
            let selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
            try AACPDiagnostic.validate(selection)
        } else if command == "bluetooth-authorize" {
            guard selectionJSON == nil else { throw RunContractError.invalidIdentity }
        } else if SilentEvidence.order(command: command) != nil {
            guard let selectionJSON else { throw RunContractError.invalidIdentity }
            _ = try JSONDecoder().decode(Selection.self, from: selectionJSON)
        } else if let selectionJSON {
            guard let inventory else { throw RunContractError.invalidIdentity }
            let selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
            _ = try selection.resolve(in: inventory)
        } else if !["doctor", "permission", "authorize"].contains(command) {
            throw RunContractError.invalidIdentity
        }
    }

    /// Creates a new directory. `selectionJSON` is the unchanged Selection file; `build` is the executable's bytes.
    public static func create(
        directory: URL, command: String, selectionJSON: Data?, inventory: [Endpoint]?,
        build: Data, durationSeconds: Double, commit: String? = nil,
        environment: [String: String] = [:], resumingFrom: URL? = nil
    ) throws -> RunStore {
        try create(directory: directory, command: command, selectionJSON: selectionJSON, inventory: inventory,
                   build: build, durationSeconds: durationSeconds, commit: commit, environment: environment,
                   resumingFrom: resumingFrom, trackTwoStart: nil)
    }

    static func create(
        directory: URL, command: String, selectionJSON: Data?, inventory: [Endpoint]?,
        build: Data, durationSeconds: Double, commit: String? = nil,
        environment: [String: String] = [:], resumingFrom: URL? = nil, trackTwoStart: TrackTwoStart?
    ) throws -> RunStore {
        guard trackTwoStart == nil || (command == "listen" && trackTwoStart?.isValid == true) else {
            throw RunContractError.invalidIdentity
        }
        guard resumingFrom == nil || (AcousticProgram(command: command) == nil
            && command != "listen" && ArbiterMode(rawValue: command) == nil) else {
            throw RunContractError.invalidIdentity
        }
        let resume = try resumingFrom.map {
            try VoiceResume.validate(
                parent: $0, child: directory, command: command,
                duration: durationSeconds, selectionJSON: selectionJSON)
        }
        guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.path.isEmpty else {
            throw RunContractError.invalidPath
        }
        guard validDuration(durationSeconds, command: command) else {
            throw RunContractError.invalidDuration
        }
        try validateConfiguration(command: command, selectionJSON: selectionJSON, inventory: inventory)
        let request = RunRequest(
            schemaVersion: 1, runID: UUID().uuidString,
            token: UUID().uuidString + UUID().uuidString,
            command: command, selectionJSON: selectionJSON,
            configHash: digest(selectionJSON ?? Data()), buildHash: digest(build),
            durationSeconds: durationSeconds,
            deadline: Date().addingTimeInterval(
                command == "listen" ? durationSeconds + 150
                    : AACPStart(rawValue: command) != nil || command == "connect-b"
                    ? 20
                    : command == "probe"
                        ? 4 * durationSeconds + 120
                        : (command == "capture-control-both"
                            ? 2 * durationSeconds + 60
                            : (["capture-control-transition", "capture-control-handoff"].contains(command)
                                ? 3 * durationSeconds + 60 : durationSeconds + 60))),
            resumedFrom: resume, trackTwoStart: trackTwoStart)
        let requestData = try encode(request)
        let manifest = RunManifest(schemaVersion: 1, runID: request.runID,
                                   requestHash: digest(requestData), configHash: request.configHash,
                                   buildHash: request.buildHash, commit: commit, environment: environment)
        guard mkdir(directory.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let store = RunStore(directory: directory, request: request, manifest: manifest)
        try store.write(requestData, name: "request.json", atomic: false)
        try store.write(encode(manifest), name: "manifest.json", atomic: false)
        try store.write(Data("[]\n".utf8), name: "snapshots.json", atomic: false)
        try store.write(Data(), name: "events.jsonl", atomic: false)
        try store.appendEvent(name: "created", detail: "Run created")
        return store
    }

    /// Opens a run only when its immutable identity matches values retained by the controller.
    public static func open(directory: URL, runID: String, token: String, requestHash: String,
                            configHash: String, buildHash: String, forReport: Bool = false) throws -> RunStore {
        guard directory.isFileURL, directory.path.hasPrefix("/") else { throw RunContractError.invalidPath }
        let data = try Data(contentsOf: directory.appendingPathComponent("request.json"))
        let decoder = JSONDecoder()
        let request = try decoder.decode(RunRequest.self, from: data)
        let manifest = try decoder.decode(RunManifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        guard request.schemaVersion == 1, manifest.schemaVersion == 1 else { throw RunContractError.unsupportedSchema }
        // Historical identity runs are readable, but cannot be created or started again.
        let originalReport = forReport && request.command == "capture-control-identity"
            && request.durationSeconds == StagedIdentity.Schedule.original.rawValue
        guard originalReport || validDuration(request.durationSeconds, command: request.command) else {
            throw RunContractError.invalidDuration
        }
        guard digest(data) == requestHash, request.runID == runID, request.token == token,
              request.configHash == configHash, digest(request.selectionJSON ?? Data()) == configHash,
              request.buildHash == buildHash, manifest.runID == runID,
              manifest.requestHash == requestHash, manifest.configHash == configHash,
              manifest.buildHash == buildHash else { throw RunContractError.invalidIdentity }
        if let resume = request.resumedFrom {
            guard VoiceEvidence.supports(request.command), AcousticProgram(command: request.command) == nil,
                resume.isValid, resume.runID != request.runID, resume.requestHash != manifest.requestHash
            else {
                throw RunContractError.invalidIdentity
            }
        }
        return RunStore(directory: directory, request: request, manifest: manifest)
    }

    static func validDuration(_ duration: Double, command: String) -> Bool {
        guard duration.isFinite, duration > 0 else { return false }
        if command == "listen" { return ListeningDuration(rawValue: duration) != nil }
        guard duration <= 3600 else { return false }
        if RecoveryScenario(command: command) != nil { return duration == RecoveryScenario.duration }
        if command.hasPrefix("recovery") { return false }
        if VoiceEvidence.supports(command) { return VoiceEvidence.validDuration(duration, command: command) }
        if let mode = OutputMode(command: command) { return duration == mode.duration }
        if command.hasPrefix("output") { return false }
        if command.hasPrefix("solo") || command.hasPrefix("bridge") { return false }
        if StagedOrder(command: command) != nil { return duration == StagedOrder.duration }
        if SilentEvidence.order(command: command) != nil { return duration == SilentEvidence.duration }
        if command.hasPrefix("silent-playback") { return false }
        switch command {
        case "probe": return duration >= 60
        case "bluetooth-authorize": return duration == 1
        case "aacp-channel", "aacp-connected", "connect-b",
            "arbitrate-audio", "arbitrate-output", "arbitrate-hidden", "direct-hidden":
            return duration == 10
        case "capture-control-a", "capture-control-b": return (1...30).contains(duration)
        case "capture-control-both": return (1...60).contains(duration)
        case "capture-control-transition", "capture-control-aggregate", "capture-control-handoff",
            "capture-control-staged":
            return duration == 10
        case "capture-control-identity": return duration == StagedIdentity.duration
        default: return true
        }
    }

    private func write(_ data: Data, name: String, atomic: Bool) throws {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url, options: atomic ? .atomic : [])
        guard chmod(url.path, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    public func appendEvent(name: String, detail: String) throws {
        eventLock.lock()
        defer { eventLock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        let timestamp = max(now, lastEventTime)
        let event = RunEvent(schemaVersion: 1, monotonicNanoseconds: timestamp, name: name, detail: detail)
        var data = try Self.encode(event)
        data.append(0x0a)
        let handle = try FileHandle(forWritingTo: directory.appendingPathComponent("events.jsonl"))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        lastEventTime = timestamp
    }

    public func writeHeartbeat(_ heartbeat: RunHeartbeat) throws {
        try validate(schema: heartbeat.schemaVersion, runID: heartbeat.runID, token: heartbeat.token,
                     requestHash: heartbeat.requestHash, configHash: heartbeat.configHash, buildHash: heartbeat.buildHash)
        try write(Self.encode(heartbeat), name: "heartbeat.json", atomic: true)
    }

    public func readHeartbeat() throws -> RunHeartbeat {
        let heartbeat = try JSONDecoder().decode(RunHeartbeat.self, from: Data(contentsOf: directory.appendingPathComponent("heartbeat.json")))
        try validate(schema: heartbeat.schemaVersion, runID: heartbeat.runID, token: heartbeat.token,
                     requestHash: heartbeat.requestHash, configHash: heartbeat.configHash, buildHash: heartbeat.buildHash)
        return heartbeat
    }

    public func writeResult(_ result: RunResult) throws {
        try validate(result)
        try write(Self.encode(result), name: "result.json", atomic: true)
    }

    public func readResult() throws -> RunResult {
        let result = try JSONDecoder().decode(RunResult.self, from: Data(contentsOf: directory.appendingPathComponent("result.json")))
        try validate(result)
        return result
    }

    private func validate(_ result: RunResult) throws {
        try validate(schema: result.schemaVersion, runID: result.runID, token: result.token,
                     requestHash: result.requestHash, configHash: result.configHash, buildHash: result.buildHash)
        guard result.complete else { throw RunContractError.incompleteResult }
        try result.validateGates()
    }

    private func validate(schema: Int, runID: String, token: String, requestHash: String,
                          configHash: String, buildHash: String) throws {
        guard schema == 1 else { throw RunContractError.unsupportedSchema }
        guard runID == request.runID, token == request.token, requestHash == manifest.requestHash,
              configHash == request.configHash, buildHash == request.buildHash else {
            throw RunContractError.invalidIdentity
        }
    }
}
