import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func transportReportMeasurement(_ order: StagedOrder) throws -> StagedCapture.Measurement {
    var pair = StagedPair(order: order)
    var windows: [StagedPair.Window] = []
    let anchor = StagedPair.Input(frames: 4000, nonzeroSamples: 4000, rms: 0.1)
    let peer = StagedPair.Input(frames: 4000, nonzeroSamples: 4000, rms: 0.2)
    while pair.finding == nil {
        let window = StagedPair.Window(seconds: 0.25, first: anchor, second: pair.readyForPeer ? peer : nil)
        try pair.observe(window)
        windows.append(window)
    }
    return .init(
        synthetic: false, windows: windows, finding: try #require(pair.finding),
        sustainedSeconds: pair.sustainedSeconds, recovered: true, order: order)
}

private func transportReportStore(_ order: StagedOrder, outcome: RunOutcome = .passed) throws -> RunStore {
    let selection = Data(
        """
        {"schemaVersion":1,"a":{"inputUID":"private-a-in","outputUID":"private-a-out"},
         "b":{"inputUID":"private-b-in","outputUID":"private-b-out"}}
        """.utf8)
    let devices = ["private-a-in", "private-a-out", "private-b-in", "private-b-out"].enumerated().map {
        Endpoint(uid: $1, deviceID: UInt32($0 + 1), name: $1, transport: 0, inputChannels: 1, outputChannels: 2)
    }
    let store = try RunStore.create(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        command: order == .ab ? "capture-control-staged-ab" : "capture-control-staged-ba",
        selectionJSON: selection, inventory: devices, build: Data("build".utf8),
        durationSeconds: StagedOrder.duration)
    try store.writeResult(
        RunResult(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: outcome, gates: [:], limitations: []))
    return store
}

private func saveTransportReport(
    _ store: RunStore, _ measurement: StagedCapture.Measurement,
    runID: String? = nil, hash: String? = nil
) throws {
    let evidence = StagedEvidence(
        runID: runID ?? store.request.runID,
        requestHash: hash ?? store.manifest.requestHash, measurement: measurement)
    try JSONEncoder().encode(evidence).write(to: store.directory.appendingPathComponent("staged.json"))
}

@Test func stagedTransportReportDescribesEachOrderWithoutPromotingGates() throws {
    for order in [StagedOrder.ab, .ba] {
        let measurement = try transportReportMeasurement(order)
        let store = try transportReportStore(order)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try saveTransportReport(store, measurement)
        let json = try ReportRenderer.json(directory: store.directory)
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        let root = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let staged = try #require(root["staged"] as? [String: Any])
        let rendered = try #require(staged["measurement"] as? [String: Any])
        #expect(rendered["order"] as? String == order.rawValue)
        #expect(rendered["sustainedSeconds"] as? Double == 60)
        let windows = try #require(rendered["windows"] as? [[String: Any]])
        #expect(windows.count == measurement.windows.count)
        let gates = try #require(root["gates"] as? [[String: Any]])
        #expect(gates.allSatisfy { $0["status"] as? String == "NOT_TESTED" })
        #expect(markdown.contains("Order: \(order.rawValue)"))
        #expect(markdown.contains("first means \(order.anchor) and second means \(order.peer)"))
        #expect(markdown.contains("Paired signal windows for \(order.anchor): 241 of 241"))
        #expect(markdown.contains("Paired signal windows for \(order.peer): 241 of 241"))
        #expect(markdown.contains("Sustained paired signal: 60.0 seconds"))
        #expect(markdown.contains("Idle restored: true"))
        #expect(markdown.contains("does not establish microphone identity or playback"))
        let jsonText = try #require(String(data: json, encoding: .utf8))
        for secret in [store.request.token, "private-a-in", "private-a-out", "private-b-in", "private-b-out"] {
            #expect(!jsonText.contains(secret))
            #expect(!markdown.contains(secret))
        }
    }
}

@Test func stagedTransportReportRejectsInvalidEvidence() throws {
    for order in [StagedOrder.ab, .ba] {
        let valid = try transportReportMeasurement(order)
        let store = try transportReportStore(order)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        func rejected() {
            #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
            #expect(throws: (any Error).self) { try ReportRenderer.markdown(directory: store.directory) }
        }
        rejected()  // A passed run cannot omit evidence.
        try saveTransportReport(store, valid, runID: "foreign")
        rejected()
        try saveTransportReport(store, valid, hash: "foreign")
        rejected()
        func copy(
            windows: [StagedPair.Window]? = nil, synthetic: Bool = false,
            recovered: Bool = true, order: StagedOrder?
        ) -> StagedCapture.Measurement {
            .init(
                synthetic: synthetic, windows: windows ?? valid.windows, finding: valid.finding,
                sustainedSeconds: valid.sustainedSeconds, recovered: recovered, order: order)
        }
        try saveTransportReport(store, copy(synthetic: true, order: order))
        rejected()
        try saveTransportReport(store, copy(order: nil))
        rejected()
        try saveTransportReport(store, copy(order: order == .ab ? .ba : .ab))
        rejected()
        try saveTransportReport(store, copy(windows: Array(valid.windows.dropLast()), order: order))
        rejected()
        try saveTransportReport(store, copy(windows: valid.windows + valid.windows, order: order))
        rejected()
        try saveTransportReport(store, copy(recovered: false, order: order))
        rejected()
    }
}

@Test func stagedTransportReportAllowsMissingEvidenceForNoncaptureOutcome() throws {
    for order in [StagedOrder.ab, .ba] {
        let store = try transportReportStore(order, outcome: .failed)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let json = try ReportRenderer.json(directory: store.directory)
        let root = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(root["outcome"] as? String == "failed")
        #expect(root["staged"] == nil)
        #expect(try ReportRenderer.markdown(directory: store.directory).contains("Outcome: failed"))
    }
}
