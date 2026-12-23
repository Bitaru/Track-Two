import ConversationCore
import Foundation
import Testing

@testable import LabControl

private let recoverySelection = Data(
    """
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)

private func recoveryStore(
    _ root: URL, name: String, parent: URL? = nil, command: String = "bridge"
) throws -> RunStore {
    try RunStore.create(
        directory: root.appendingPathComponent(name), command: command, selectionJSON: recoverySelection,
        inventory: nil, build: Data("build".utf8), durationSeconds: command == "bridge" ? 5 : 60,
        resumingFrom: parent)
}

private func recoveryFinish(_ store: RunStore, outcome: RunOutcome, limitations: [String] = []) throws {
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: outcome, limitations: limitations))
}

private func recoveryRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
}

@Test func t40PendingReportFormatsAndRedacts() throws {
    let root = try recoveryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try recoveryStore(root, name: "pending")
    try recoveryFinish(
        store, outcome: .pending,
        limitations: [
            "Connect the selected endpoints.", "Private \(store.request.token) 11-22-33-44-55-66:input"
        ])
    let json = try ReportRenderer.render(directory: store.directory, format: "json")
    let markdown = try ReportRenderer.render(directory: store.directory, format: "markdown")
    #expect(json.exitCode == 3 && markdown.exitCode == 3)
    #expect(json.data == (try ReportRenderer.json(directory: store.directory)))
    #expect(markdown.data == Data((try ReportRenderer.markdown(directory: store.directory)).utf8))
    #expect(json.data == (try ReportRenderer.render(directory: store.directory, format: "json").data))
    #expect(markdown.data == (try ReportRenderer.render(directory: store.directory, format: "markdown").data))
    let object = try #require(JSONSerialization.jsonObject(with: json.data) as? [String: Any])
    #expect(object["nextAction"] as? String == "Connect the selected endpoints.")
    for data in [json.data, markdown.data] {
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains(store.request.token))
        #expect(!text.contains("11-22-33-44-55-66:input"))
    }
    #expect(throws: (any Error).self) { try ReportRenderer.render(directory: store.directory, format: "xml") }
}

@Test func t40ReadinessAndCancellationReports() throws {
    let root = try recoveryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let pending = try recoveryStore(root, name: "pending")
    try recoveryFinish(pending, outcome: .pending, limitations: ["Readiness timed out. Last stage: inputB."])
    let json = try ReportRenderer.render(directory: pending.directory, format: "json")
    let object = try #require(JSONSerialization.jsonObject(with: json.data) as? [String: Any])
    #expect((object["nextAction"] as? String)?.contains("confirm readiness") == true)
    #expect((object["limitations"] as? [String])?.first?.contains("inputB") == true)
    let cancelled = try recoveryStore(root, name: "cancelled", parent: pending.directory)
    try recoveryFinish(cancelled, outcome: .cancelled, limitations: ["Cancelled. Recovery: idle."])
    let report = try ReportRenderer.render(directory: cancelled.directory, format: "markdown")
    let text = try #require(String(data: report.data, encoding: .utf8))
    #expect(report.exitCode == 0)
    #expect(text.contains("Cancelled. Recovery: idle."))
    #expect(text.contains(pending.request.runID))
    #expect(text.contains(pending.manifest.requestHash))
    #expect(!text.contains(root.path))
    let linked = try ReportRenderer.json(directory: cancelled.directory)
    let decoded = try #require(JSONSerialization.jsonObject(with: linked) as? [String: Any])
    let request = try #require(decoded["request"] as? [String: Any])
    let resume = try #require(request["resumedFrom"] as? [String: String])
    #expect(resume == ["runID": pending.request.runID, "requestHash": pending.manifest.requestHash])
    #expect(decoded["nextAction"] == nil)
}

@Test func t40LinkedBridgeRejectsHistoricalAndSwappedProof() throws {
    let root = try recoveryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let parent = try recoveryStore(root, name: "parent")
    try recoveryFinish(parent, outcome: .failed)
    let child = try recoveryStore(root, name: "child", parent: parent.directory)
    try recoveryFinish(child, outcome: .failed)
    let historical = VoiceMeasurement(
        preflight: try voicePreflight(.ab), phases: [], rounds: [], issue: .transport)
    try VoiceEvidence(
        runID: child.request.runID, requestHash: child.manifest.requestHash,
        measurement: historical
    ).save(store: child)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: child.directory) }
    let preflight = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    let partial = VoiceMeasurement(
        preflight: nil, phases: [], rounds: [], issue: .transport,
        outputPreflight: preflight)
    try VoiceEvidence(
        runID: parent.request.runID, requestHash: parent.manifest.requestHash,
        measurement: partial
    ).save(store: child)
    #expect(throws: (any Error).self) { try ReportRenderer.markdown(directory: child.directory) }
    try VoiceEvidence(
        runID: child.request.runID, requestHash: child.manifest.requestHash,
        measurement: partial
    ).save(store: child)
    #expect(try ReportRenderer.render(directory: child.directory, format: "json").exitCode == 0)
}

@Test func t40PendingResponseGuidance() throws {
    let root = try recoveryRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try recoveryStore(root, name: "solo", command: "solo-ab")
    try recoveryFinish(store, outcome: .pending, limitations: ["Response timed out."])
    let measurement = VoiceMeasurement(
        preflight: try voicePreflight(.ab), phases: voicePhases([.aToB]), rounds: [], issue: .responseTimeout)
    try VoiceEvidence(
        runID: store.request.runID, requestHash: store.manifest.requestHash,
        measurement: measurement
    ).save(store: store)
    let result = try ReportRenderer.render(directory: store.directory, format: "markdown")
    let text = try #require(String(data: result.data, encoding: .utf8))
    #expect(result.exitCode == 3)
    #expect(text.contains("answer each prompt"))
    #expect(text.contains("responseTimeout"))
}
