import ConversationCore
import Foundation
import Testing

@testable import LabControl

private let t60DurationSelection = Data(
    """
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)

private func t60DurationDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func t60DurationStore(_ directory: URL, duration: Double, parent: URL? = nil) throws -> RunStore {
    try RunStore.create(
        directory: directory, command: "listen", selectionJSON: t60DurationSelection, inventory: nil,
        build: Data("build".utf8), durationSeconds: duration, resumingFrom: parent)
}

@Test func t60ListeningDurationsBindAndSetDeadlines() throws {
    #expect(ListeningDuration.allCases.map(\.rawValue) == [30, 300, 1800])
    #expect(ListeningSelection.maximumDuration == ListeningDuration.thirtyMinutes.rawValue)
    for duration in ListeningDuration.allCases {
        let directory = t60DurationDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = Date()
        let store = try t60DurationStore(directory, duration: duration.rawValue)
        let after = Date()
        let request = store.request
        #expect(request.deadline.timeIntervalSince(before) >= duration.rawValue + 150)
        #expect(request.deadline.timeIntervalSince(after) <= duration.rawValue + 150)
        let opened = try RunStore.open(
            directory: directory, runID: request.runID, token: request.token,
            requestHash: store.manifest.requestHash, configHash: request.configHash, buildHash: request.buildHash)
        #expect(opened.request.durationSeconds == duration.rawValue)
        #expect(opened.request.selectionJSON == t60DurationSelection)
        #expect(opened.request.resumedFrom == nil)
        #expect(throws: RunContractError.invalidIdentity) {
            try RunStore.open(
                directory: directory, runID: request.runID, token: request.token,
                requestHash: "wrong", configHash: request.configHash, buildHash: request.buildHash)
        }
        #expect(try JSONDecoder().decode(ListeningDuration.self, from: JSONEncoder().encode(duration)) == duration)
    }
}

@Test func t60ListeningRejectsInvalidDurations() throws {
    let directory = t60DurationDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    for duration in [-1.0, 0, 29, 30.5, 299, 300.5, 1799, 1800.5, 1801, 3601, .infinity, -.infinity, .nan] {
        #expect(throws: RunContractError.invalidDuration) {
            try t60DurationStore(directory, duration: duration)
        }
    }
}

@Test func t60ListeningCannotResume() throws {
    let parent = t60DurationDirectory()
    let child = t60DurationDirectory()
    defer {
        try? FileManager.default.removeItem(at: parent)
        try? FileManager.default.removeItem(at: child)
    }
    let store = try t60DurationStore(parent, duration: ListeningDuration.trial.rawValue)
    try store.writeResult(.init(request: store.request, requestHash: store.manifest.requestHash,
                                complete: true, outcome: .failed))
    for duration in ListeningDuration.allCases {
        #expect(throws: RunContractError.invalidIdentity) {
            try t60DurationStore(child, duration: duration.rawValue, parent: parent)
        }
    }
    #expect(!FileManager.default.fileExists(atPath: child.path))
}
