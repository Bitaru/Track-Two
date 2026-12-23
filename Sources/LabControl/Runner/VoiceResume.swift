import Foundation

public struct VoiceResume: Codable, Sendable {
    public let runID: String
    public let requestHash: String

    public init(runID: String, requestHash: String) {
        self.runID = runID
        self.requestHash = requestHash
    }

    var isValid: Bool {
        UUID(uuidString: runID) != nil && requestHash.utf8.count == 64
            && requestHash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validate(
        parent: URL, child: URL, command: String, duration: Double,
        selectionJSON: Data?
    ) throws -> VoiceResume {
        guard parent.isFileURL, child.isFileURL, parent.path.hasPrefix("/"), child.path.hasPrefix("/") else {
            throw RunContractError.invalidPath
        }
        let source = parent.standardizedFileURL.resolvingSymlinksInPath().path
        let destinationParent = child.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destinationParent, isDirectory: &isDirectory),
            isDirectory.boolValue, destinationParent != source,
            !destinationParent.hasPrefix(source == "/" ? "/" : source + "/"),
            !FileManager.default.fileExists(atPath: child.path), VoiceEvidence.supports(command),
            RunStore.validDuration(duration, command: command)
        else {
            throw RunContractError.invalidIdentity
        }
        try RunStore.validateConfiguration(command: command, selectionJSON: selectionJSON, inventory: nil)
        let decoder = JSONDecoder()
        let requestData = try Data(contentsOf: parent.appendingPathComponent("request.json"))
        let manifestData = try Data(contentsOf: parent.appendingPathComponent("manifest.json"))
        let request = try decoder.decode(RunRequest.self, from: requestData)
        let manifest = try decoder.decode(RunManifest.self, from: manifestData)
        let store = try RunStore.open(
            directory: parent, runID: request.runID, token: request.token,
            requestHash: manifest.requestHash, configHash: request.configHash,
            buildHash: request.buildHash, forReport: true)
        guard request.command == command, request.durationSeconds == duration,
            request.selectionJSON == selectionJSON
        else { throw RunContractError.invalidIdentity }
        let result = try store.readResult()
        guard result.outcome != .passed else { throw RunContractError.invalidIdentity }
        _ = try VoiceEvidence.read(store: store, result: result)
        return VoiceResume(runID: request.runID, requestHash: manifest.requestHash)
    }
}
