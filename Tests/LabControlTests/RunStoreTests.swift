import ConversationCore
import Foundation
import Testing
@testable import LabControl

private let config = Data(#"{"schemaVersion":1,"a":{"inputUID":"A","outputUID":"A"},"b":{"inputUID":"B","outputUID":"B"}}"#.utf8)
private let endpoints = [
    Endpoint(uid: "A", deviceID: 1, name: "A", transport: 0, inputChannels: 1, outputChannels: 1),
    Endpoint(uid: "B", deviceID: 2, name: "B", transport: 0, inputChannels: 1, outputChannels: 1)
]

private func runDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func makeStore(_ url: URL, selection: Data = config, inventory: [Endpoint] = endpoints,
                       duration: Double = 60) throws -> RunStore {
    try RunStore.create(directory: url, command: "probe", selectionJSON: selection, inventory: inventory,
                        build: Data("build".utf8), durationSeconds: duration)
}

private func changeJSON(_ url: URL, key: String, value: Any) throws {
    var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    object[key] = value
    try JSONSerialization.data(withJSONObject: object).write(to: url)
}

@Test func probeDeadlineCoversAllStages() throws {
    let url = runDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let before = Date()
    let store = try makeStore(url)
    let after = Date()
    #expect(store.request.deadline.timeIntervalSince(before) >= 360)
    #expect(store.request.deadline.timeIntervalSince(after) <= 360)
    let invalid = runDirectory()
    defer { try? FileManager.default.removeItem(at: invalid) }
    #expect(throws: RunContractError.invalidDuration) { try makeStore(invalid, duration: 59) }
}

@Test func transitionDurationAndDeadlineAreFixed() throws {
    for duration in [0.0, 9.0, 11.0, Double.infinity] {
        let url = runDirectory()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: RunContractError.invalidDuration) {
            try RunStore.create(directory: url, command: "capture-control-transition", selectionJSON: config,
                                inventory: endpoints, build: Data(), durationSeconds: duration)
        }
    }
    let url = runDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let start = Date()
    let store = try RunStore.create(directory: url, command: "capture-control-transition", selectionJSON: config,
                                    inventory: endpoints, build: Data(), durationSeconds: 10)
    #expect(store.request.deadline.timeIntervalSince(start) >= 90)
}

@Test func stagedDurationCannotExtendOrShortenOverlap() throws {
    let directory = runDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    for duration in [1.0, 9.0, 11.0, Double.infinity] {
        #expect(throws: RunContractError.invalidDuration) {
            try RunStore.create(directory: directory, command: "capture-control-staged", selectionJSON: config,
                                inventory: endpoints, build: Data(), durationSeconds: duration)
        }
    }
}

@Test func identityDurationIsFixedAtSharedDuration() throws {
    let directory = runDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    for duration in [0.0, 16, StagedIdentity.duration - 1, StagedIdentity.duration + 1, Double.infinity] {
        #expect(throws: RunContractError.invalidDuration) {
            try RunStore.create(
                directory: directory, command: "capture-control-identity", selectionJSON: config,
                                inventory: endpoints, build: Data(), durationSeconds: duration)
        }
    }
    let store = try RunStore.create(
        directory: directory, command: "capture-control-identity", selectionJSON: config,
        inventory: endpoints, build: Data(), durationSeconds: StagedIdentity.duration)
    let opened = try RunStore.open(directory: directory, runID: store.request.runID, token: store.request.token,
                                   requestHash: store.manifest.requestHash, configHash: store.request.configHash,
                                   buildHash: store.request.buildHash)
    #expect(opened.request.durationSeconds == StagedIdentity.duration)
}

@Test func handoffRequiresThreeBoundedTurns() throws {
    let directory = runDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    for duration in [1.0, 9.0, 11.0, Double.infinity] {
        #expect(throws: RunContractError.invalidDuration) {
            try RunStore.create(directory: directory, command: "capture-control-handoff", selectionJSON: config,
                                inventory: endpoints, build: Data(), durationSeconds: duration)
        }
    }
    let start = Date()
    let store = try RunStore.create(directory: directory, command: "capture-control-handoff", selectionJSON: config,
                                    inventory: endpoints, build: Data(), durationSeconds: 10)
    #expect(store.request.deadline.timeIntervalSince(start) >= 90)
}

@Test func aggregateDurationIsFixed() throws {
    for duration in [0.0, 9.0, 11.0, Double.infinity] {
        let url = runDirectory()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: RunContractError.invalidDuration) {
            try RunStore.create(directory: url, command: "capture-control-aggregate", selectionJSON: config,
                                inventory: endpoints, build: Data(), durationSeconds: duration)
        }
    }
    let url = runDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try RunStore.create(directory: url, command: "capture-control-aggregate", selectionJSON: config,
                                    inventory: endpoints, build: Data(), durationSeconds: 10)
    #expect(store.request.durationSeconds == 10)
}

@Test func runStoreRoundTripAndPrivacy() throws {
    let url = runDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try makeStore(url)
    let reopened = try RunStore.open(directory: url, runID: store.request.runID, token: store.request.token,
                                     requestHash: store.manifest.requestHash, configHash: store.request.configHash,
                                     buildHash: store.request.buildHash)
    let heartbeat = RunHeartbeat(request: reopened.request, requestHash: reopened.manifest.requestHash,
                                 workerPID: 123, sequence: 1, progress: "started")
    try reopened.writeHeartbeat(heartbeat)
    #expect(try store.readHeartbeat().sequence == 1)
    try reopened.appendEvent(name: "started", detail: "worker")
    try reopened.writeResult(RunResult(request: reopened.request, requestHash: reopened.manifest.requestHash,
                                      complete: true, outcome: .passed))
    let result = try store.readResult()
    #expect(result.outcome.exitCode == 0)
    #expect(result.gates[.latency]?.status == .notTested)
    #expect(result.gates[.mediaCompatibility]?.status == .notTested)
    let events = try String(contentsOf: url.appendingPathComponent("events.jsonl"), encoding: .utf8)
        .split(separator: "\n").map { try JSONDecoder().decode(RunEvent.self, from: Data($0.utf8)) }
    #expect(events.count == 2)
    #expect(events[0].monotonicNanoseconds <= events[1].monotonicNanoseconds)
    let files = ["request.json", "manifest.json", "snapshots.json", "events.jsonl", "heartbeat.json", "result.json"]
    let dirMode = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
    #expect(dirMode.intValue & 0o777 == 0o700)
    for file in files {
        let mode = try #require(FileManager.default.attributesOfItem(atPath: url.appendingPathComponent(file).path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)
    }
    #expect(throws: (any Error).self) { try makeStore(url) }
}

@Test func rejectsInvalidRunRequests() throws {
    let url = runDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    for duration in [0.0, -1, 3601, .infinity, .nan] {
        #expect(throws: RunContractError.invalidDuration) { try makeStore(url, duration: duration) }
    }
    let badVersion = Data(String(decoding: config, as: UTF8.self).replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2").utf8)
    #expect(throws: Selection.Problem.unsupportedVersion) { try makeStore(url, selection: badVersion) }
    let noInput = [Endpoint(uid: "A", deviceID: 1, name: "A", transport: 0, inputChannels: 0, outputChannels: 1), endpoints[1]]
    #expect(throws: Selection.Problem.wrongDirection("A")) { try makeStore(url, inventory: noInput) }
    let shared = Data(String(decoding: config, as: UTF8.self).replacingOccurrences(of: "\"inputUID\":\"B\"", with: "\"inputUID\":\"A\"").utf8)
    #expect(throws: Selection.Problem.sharedEndpoint) { try makeStore(url, selection: shared) }
}

@Test func rejectsMismatchedAndIncompleteArtifacts() throws {
    let url = runDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try makeStore(url)
    let request = store.request
    let hash = store.manifest.requestHash
    for (token, requestHash, configHash, buildHash) in [
        ("wrong", hash, request.configHash, request.buildHash),
        (request.token, "wrong", request.configHash, request.buildHash),
        (request.token, hash, "wrong", request.buildHash),
        (request.token, hash, request.configHash, "wrong")
    ] {
        #expect(throws: RunContractError.invalidIdentity) {
            try RunStore.open(directory: url, runID: request.runID, token: token, requestHash: requestHash,
                              configHash: configHash, buildHash: buildHash)
        }
    }
    let resultURL = url.appendingPathComponent("result.json")
    let unfinished = RunResult(request: request, requestHash: hash, complete: false, outcome: .passed)
    try JSONEncoder().encode(unfinished).write(to: resultURL)
    #expect(throws: RunContractError.incompleteResult) { try store.readResult() }
    try Data("{\"schemaVersion\":1".utf8).write(to: resultURL)
    #expect(throws: (any Error).self) { try store.readResult() }
    let complete = RunResult(request: request, requestHash: hash, complete: true, outcome: .passed)
    for (key, value) in [("token", "wrong"), ("requestHash", "wrong"), ("configHash", "wrong"), ("buildHash", "wrong"), ("runID", "wrong")] {
        try JSONEncoder().encode(complete).write(to: resultURL)
        try changeJSON(resultURL, key: key, value: value)
        #expect(throws: RunContractError.invalidIdentity) { try store.readResult() }
    }
    try JSONEncoder().encode(complete).write(to: resultURL)
    try changeJSON(resultURL, key: "schemaVersion", value: 2)
    #expect(throws: RunContractError.unsupportedSchema) { try store.readResult() }
    let heartbeat = RunHeartbeat(request: request, requestHash: hash, workerPID: 123, sequence: 1, progress: "running")
    try store.writeHeartbeat(heartbeat)
    try changeJSON(url.appendingPathComponent("heartbeat.json"), key: "token", value: "wrong")
    #expect(throws: RunContractError.invalidIdentity) { try store.readHeartbeat() }
    try changeJSON(url.appendingPathComponent("manifest.json"), key: "schemaVersion", value: 2)
    #expect(throws: RunContractError.unsupportedSchema) {
        try RunStore.open(directory: url, runID: request.runID, token: request.token, requestHash: hash,
                          configHash: request.configHash, buildHash: request.buildHash)
    }
}
