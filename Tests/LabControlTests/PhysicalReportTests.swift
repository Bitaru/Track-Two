import Foundation
import Testing

@testable import LabControl

private func physicalReportStore(_ root: URL) throws -> RunStore {
    return try RunStore.create(
        directory: root.appendingPathComponent("run"), command: "recovery-reconnect",
        selectionJSON: voiceSelection, inventory: nil, build: Data("build".utf8),
        durationSeconds: RecoveryScenario.duration)
}

@Test func t40PhysicalPendingReportIsDeterministicAndPrivate() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try physicalReportStore(root)
    let measurement = RecoveryMeasurement(scenario: .reconnect, synthetic: false)
    try RecoveryEvidence(
        runID: store.request.runID, requestHash: store.manifest.requestHash,
        measurement: measurement
    ).save(store: store)
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: .pending))
    let json = try ReportRenderer.render(directory: store.directory, format: "json")
    let markdown = try ReportRenderer.render(directory: store.directory, format: "markdown")
    #expect(json.exitCode == 3 && markdown.exitCode == 3)
    #expect(json.data == (try ReportRenderer.render(directory: store.directory, format: "json").data))
    #expect(markdown.data == (try ReportRenderer.render(directory: store.directory, format: "markdown").data))
    let object = try #require(JSONSerialization.jsonObject(with: json.data) as? [String: Any])
    #expect(object["nextAction"] as? String == measurement.detail)
    for data in [json.data, markdown.data] {
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains(store.request.token))
        #expect(!text.contains("11-22-33-44-55-66:input"))
    }
}

@Test func t40PhysicalReplayRejectsForeignAndSyntheticEvidence() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try physicalReportStore(root)
    let file = store.directory.appendingPathComponent("recovery.json")
    try store.writeResult(
        .init(request: store.request, requestHash: store.manifest.requestHash, complete: true, outcome: .pending))
    let foreign = RecoveryEvidence(
        runID: "foreign", requestHash: store.manifest.requestHash,
        measurement: RecoveryMeasurement(scenario: .reconnect, synthetic: false))
    try JSONEncoder().encode(foreign).write(to: file)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    let synthetic = RecoveryEvidence(
        runID: store.request.runID, requestHash: store.manifest.requestHash,
        measurement: RecoveryMeasurement(scenario: .reconnect, synthetic: true))
    try JSONEncoder().encode(synthetic).write(to: file)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}

@Test func t40PhysicalRestoredReportPreservesMissingOldIdle() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try physicalReportStore(root)
    try RecoveryEvidence(
        runID: store.request.runID, requestHash: store.manifest.requestHash, measurement: physicalRestored()
    ).save(store: store)
    try store.writeResult(
        .init(request: store.request, requestHash: store.manifest.requestHash, complete: true, outcome: .passed))
    let report = try ReportRenderer.markdown(directory: store.directory)
    #expect(report.contains("Original preflight: issue route; local stop true; idle restored false."))
    #expect(report.contains("Fresh preflight: issue none; local stop true; idle restored true."))
    #expect(!report.contains(store.request.token))
    #expect(!report.contains("11-22-33-44-55-66:input"))
}

@Test func t40PhysicalStaleEvidenceAndMissingMeasuredFailureAreRejected() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try physicalReportStore(root)
    let measurement = RecoveryMeasurement(scenario: .reconnect, synthetic: false)
    let stale = RecoveryEvidence(runID: "old", requestHash: store.manifest.requestHash, measurement: measurement)
    #expect(throws: (any Error).self) { try stale.save(store: store) }
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: .failed))
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}
