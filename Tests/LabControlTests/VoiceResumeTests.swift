import CryptoKit
import Foundation
import Testing

@testable import LabControl

private let t40Selection = Data(
    """
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)

private func t40Store(
    _ directory: URL, command: String = "bridge", selection: Data = t40Selection,
    parent: URL? = nil, build: Data = Data("build".utf8)
) throws -> RunStore {
    try RunStore.create(
        directory: directory, command: command, selectionJSON: selection, inventory: nil,
        build: build, durationSeconds: command == "bridge" ? 5 : 60, resumingFrom: parent)
}

private func t40Finish(_ store: RunStore, outcome: RunOutcome = .failed) throws {
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: outcome))
}

@Test func t40LinkedGenerationsPreserveSourceAndReplay() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try t40Store(root.appendingPathComponent("first"))
    try t40Finish(first)
    let request = try Data(contentsOf: first.directory.appendingPathComponent("request.json"))
    let result = try Data(contentsOf: first.directory.appendingPathComponent("result.json"))
    let second = try t40Store(root.appendingPathComponent("second"), parent: first.directory, build: Data("new".utf8))
    #expect(second.request.resumedFrom?.runID == first.request.runID)
    #expect(second.request.resumedFrom?.requestHash == first.manifest.requestHash)
    #expect(second.request.runID != first.request.runID)
    #expect(second.request.token != first.request.token)
    #expect(second.manifest.requestHash != first.manifest.requestHash)
    #expect(second.request.buildHash != first.request.buildHash)
    #expect(second.request.selectionJSON == first.request.selectionJSON)
    #expect(!FileManager.default.fileExists(atPath: second.directory.appendingPathComponent("voice.json").path))
    try t40Finish(second, outcome: .cancelled)
    let third = try t40Store(root.appendingPathComponent("third"), parent: second.directory)
    #expect(third.request.resumedFrom?.runID == second.request.runID)
    #expect(try Data(contentsOf: first.directory.appendingPathComponent("request.json")) == request)
    #expect(try Data(contentsOf: first.directory.appendingPathComponent("result.json")) == result)
    _ = try ReportRenderer.json(directory: first.directory)
    _ = try ReportRenderer.json(directory: second.directory)
}

@Test func t40RejectsMismatchesAndNestedDestinations() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let parent = try t40Store(root.appendingPathComponent("parent"), command: "solo-ab")
    try t40Finish(parent)
    let next = root.appendingPathComponent("next")
    #expect(throws: (any Error).self) { try t40Store(next, command: "solo-ba", parent: parent.directory) }
    #expect(throws: (any Error).self) { try t40Store(next, command: "bridge", parent: parent.directory) }
    #expect(throws: (any Error).self) {
        try RunStore.create(
            directory: next, command: "solo-ab", selectionJSON: t40Selection, inventory: nil,
            build: Data(), durationSeconds: 59, resumingFrom: parent.directory)
    }
    #expect(throws: (any Error).self) {
        try t40Store(next, command: "solo-ab", selection: t40Selection + Data(" ".utf8), parent: parent.directory)
    }
    #expect(throws: (any Error).self) {
        try t40Store(parent.directory.appendingPathComponent("nested"), command: "solo-ab", parent: parent.directory)
    }
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: parent.directory)
    #expect(throws: (any Error).self) {
        try t40Store(alias.appendingPathComponent("nested"), command: "solo-ab", parent: parent.directory)
    }
    #expect(!FileManager.default.fileExists(atPath: parent.directory.appendingPathComponent("nested").path))
    #expect(throws: Controller.ConfigurationError.invalid) {
        try Controller.run(
            command: "solo-ba", directory: next, duration: 60,
            selectionJSON: t40Selection, resumingFrom: parent.directory)
    }
}

@Test func t40RejectsIncompletePassedAndStaleEvidence() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let parent = try t40Store(root.appendingPathComponent("parent"))
    let next = root.appendingPathComponent("next")
    #expect(throws: (any Error).self) { try t40Store(next, parent: parent.directory) }
    try t40Finish(parent, outcome: .passed)
    #expect(throws: (any Error).self) { try t40Store(next, parent: parent.directory) }
    try t40Finish(parent)
    let evidence = VoiceEvidence(
        runID: "stale", requestHash: parent.manifest.requestHash,
        measurement: .init(preflight: nil, phases: [], rounds: [], issue: .preflight))
    try evidence.save(store: parent)
    #expect(throws: (any Error).self) { try t40Store(next, parent: parent.directory) }
}

@Test func t40OpenRejectsInvalidLink() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try t40Store(root.appendingPathComponent("run"))
    let requestURL = store.directory.appendingPathComponent("request.json")
    let manifestURL = store.directory.appendingPathComponent("manifest.json")
    let raw = try Data(contentsOf: requestURL)
    var request = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
    request["resumedFrom"] = ["runID": store.request.runID, "requestHash": String(repeating: "0", count: 64)]
    let modified = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
    let hash = SHA256.hash(data: modified).map { String(format: "%02x", $0) }.joined()
    var manifest = try #require(
        JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
    manifest["requestHash"] = hash
    try modified.write(to: requestURL)
    try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: manifestURL)
    #expect(throws: RunContractError.invalidIdentity) {
        try RunStore.open(
            directory: store.directory, runID: store.request.runID, token: store.request.token,
            requestHash: hash, configHash: store.request.configHash, buildHash: store.request.buildHash)
    }
}

@Test func t40CancellationChecksIdentityAndCompletedRuns() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try t40Store(root.appendingPathComponent("run"))
    try Controller.cancel(directory: store.directory)
    let url = store.directory.appendingPathComponent("cancel.json")
    let original = try Data(contentsOf: url)
    try Controller.cancel(directory: store.directory)
    #expect(try Data(contentsOf: url) == original)
    try JSONEncoder().encode(Cancellation(runID: store.request.runID, token: "wrong")).write(to: url)
    #expect(throws: RunContractError.invalidIdentity) { try Controller.cancel(directory: store.directory) }
    try t40Finish(store, outcome: .cancelled)
    let wrong = try Data(contentsOf: url)
    try Controller.cancel(directory: store.directory)
    #expect(try Data(contentsOf: url) == wrong)
    #expect(throws: RunContractError.invalidIdentity) {
        try RunStore.open(
            directory: store.directory, runID: store.request.runID, token: "wrong",
            requestHash: store.manifest.requestHash, configHash: store.request.configHash,
            buildHash: store.request.buildHash)
    }
}
