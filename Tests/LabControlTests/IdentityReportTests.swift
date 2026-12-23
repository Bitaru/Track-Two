import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func reportIdentityInput(_ level: Double) -> StagedPair.Input {
    .init(frames: 4000, nonzeroSamples: level == 0 ? 0 : 4000, rms: level)
}

private func reportIdentityMeasurement(_ pattern: String) throws -> StagedCapture.Measurement {
    var pair = StagedPair(identity: .paced)
    var windows: [StagedPair.Window] = []
    func add(_ first: Double, _ second: Double?) throws {
        let window = StagedPair.Window(
            seconds: 0.25, first: reportIdentityInput(first),
            second: second.map(reportIdentityInput))
        try pair.observe(window)
        windows.append(window)
    }
    for _ in 0..<12 { try add(0.1, nil) }
    try add(0.1, 0.1)
    while pair.finding == nil {
        if pattern == "missing" {
            try add(0.1, 0)
        } else if pattern == "duplicate" {
            try add(0.1, 0.1)
        } else {
            switch StagedIdentity.cue(at: pair.sustainedSeconds) {
            case "a": try add(0.1, 0.01)
            case "b": try add(0.01, 0.1)
            case "both": try add(0.1, 0.1)
            default: try add(0.001, 0.001)
            }
        }
    }
    return .init(
        synthetic: false, windows: windows, finding: try #require(pair.finding),
        sustainedSeconds: pair.sustainedSeconds, recovered: true, identity: pair.identity)
}

private func identityReportStore(_ measurement: StagedCapture.Measurement) throws -> RunStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let selection = Data(
        """
        {"schemaVersion":1,"a":{"inputUID":"private-a-in","outputUID":"private-a-out"},
         "b":{"inputUID":"private-b-in","outputUID":"private-b-out"}}
        """.utf8)
    let devices = ["private-a-in", "private-a-out", "private-b-in", "private-b-out"].enumerated().map {
        Endpoint(uid: $1, deviceID: UInt32($0 + 1), name: $1, transport: 0, inputChannels: 1, outputChannels: 2)
    }
    let store = try RunStore.create(
        directory: directory, command: "capture-control-identity",
        selectionJSON: selection, inventory: devices,
        build: Data("build".utf8), durationSeconds: StagedIdentity.duration)
    let gate = GateEvidence(
        status: .notTested, reason: "Identity not verified: private-a-in",
        kind: .automaticMeasurement, reference: nil)
    try store.writeResult(
        RunResult(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: measurement.outcome,
            gates: [.microphoneIndependence: gate],
            limitations: ["Private \(store.request.token)"]))
    try saveIdentityReport(store, measurement: measurement)
    return store
}

private func saveIdentityReport(
    _ store: RunStore, measurement: StagedCapture.Measurement,
    runID: String? = nil, hash: String? = nil
) throws {
    let evidence = StagedEvidence(
        runID: runID ?? store.request.runID,
        requestHash: hash ?? store.manifest.requestHash, measurement: measurement)
    try JSONEncoder().encode(evidence).write(to: store.directory.appendingPathComponent("staged.json"))
}

@Test func identityReportReplaysScopedLevelsWithoutPromotingIdentity() throws {
    let measurement = try reportIdentityMeasurement("separated")
    let store = try identityReportStore(measurement)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let json = try ReportRenderer.json(directory: store.directory)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(json == (try ReportRenderer.json(directory: store.directory)))
    #expect(markdown == (try ReportRenderer.markdown(directory: store.directory)))
    let root = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    #expect(root["command"] as? String == "capture-control-identity")
    #expect(root["outcome"] as? String == "passed")
    let gates = try #require(root["gates"] as? [[String: Any]])
    let gate = try #require(gates.first { $0["name"] as? String == "microphoneIndependence" })
    #expect(gate["status"] as? String == "NOT_TESTED")
    let staged = try #require(root["staged"] as? [String: Any])
    let renderedMeasurement = try #require(staged["measurement"] as? [String: Any])
    let identity = try #require(renderedMeasurement["identity"] as? [String: Any])
    #expect(identity["finding"] as? String == "separated")
    let segments = try #require(identity["segments"] as? [[String: Any]])
    let expected = try #require(measurement.identity?.segments)
    #expect(segments.compactMap { $0["cue"] as? String } == ["quiet", "a", "b", "both", "b", "a"])
    for (segment, source) in zip(segments, expected) {
        #expect(segment["start"] as? Double == source.start)
        #expect(segment["duration"] as? Double == source.duration)
        #expect(segment["firstRMS"] as? Double == source.firstRMS)
        #expect(segment["secondRMS"] as? Double == source.secondRMS)
        #expect(
            markdown.contains(
                "- \(source.cue): \(source.start)–\(source.start + source.duration) seconds; "
                    + "A RMS: \(source.firstRMS); B RMS: \(source.secondRMS)"))
    }
    #expect(markdown.contains("Finding: separated"))
    #expect(markdown.contains("relative to the first joint signal"))
    #expect(markdown.contains("do not prove microphone identity or independence"))
    let jsonText = try #require(String(data: json, encoding: .utf8))
    for secret in [store.request.token, "private-a-in", "private-a-out", "private-b-in", "private-b-out"] {
        #expect(!jsonText.contains(secret))
        #expect(!markdown.contains(secret))
    }
}

@Test func identityReportKeepsDuplicateAndMissingSignalsPending() throws {
    for (pattern, finding) in [("duplicate", "inconclusive"), ("missing", "incomplete")] {
        let measurement = try reportIdentityMeasurement(pattern)
        let store = try identityReportStore(measurement)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let json = try ReportRenderer.json(directory: store.directory)
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        let root = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(root["outcome"] as? String == "pending")
        let staged = try #require(root["staged"] as? [String: Any])
        let rendered = try #require(staged["measurement"] as? [String: Any])
        let identity = try #require(rendered["identity"] as? [String: Any])
        #expect(identity["finding"] as? String == finding)
        #expect(markdown.contains("Finding: \(finding)"))
        #expect(markdown.contains("microphoneIndependence: NOT_TESTED"))
        #expect(markdown.contains("do not prove microphone identity or independence"))
    }
}

@Test func identityReportRejectsUnboundSyntheticTruncatedAndWrongModeEvidence() throws {
    let valid = try reportIdentityMeasurement("separated")
    let store = try identityReportStore(valid)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    func rejected() {
        #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
        #expect(throws: (any Error).self) { try ReportRenderer.markdown(directory: store.directory) }
    }
    try saveIdentityReport(store, measurement: valid, runID: "foreign")
    rejected()
    try saveIdentityReport(store, measurement: valid, hash: "foreign")
    rejected()
    try saveIdentityReport(
        store,
        measurement: .init(
            synthetic: true, windows: valid.windows,
            finding: valid.finding, sustainedSeconds: valid.sustainedSeconds, recovered: true, identity: valid.identity)
    )
    rejected()
    try saveIdentityReport(
        store,
        measurement: .init(
            synthetic: false, windows: Array(valid.windows.dropLast()),
            finding: valid.finding, sustainedSeconds: valid.sustainedSeconds, recovered: true, identity: valid.identity)
    )
    rejected()
    try saveIdentityReport(
        store,
        measurement: .init(
            synthetic: false, windows: valid.windows,
            finding: valid.finding, sustainedSeconds: valid.sustainedSeconds, recovered: true))
    rejected()
    try saveIdentityReport(store, measurement: valid)
    let file = store.directory.appendingPathComponent("staged.json")
    var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    var measured = try #require(object["measurement"] as? [String: Any])
    var identity = try #require(measured["identity"] as? [String: Any])
    var segments = try #require(identity["segments"] as? [[String: Any]])
    segments[0]["firstRMS"] = 0.9
    identity["segments"] = segments
    measured["identity"] = identity
    object["measurement"] = measured
    try JSONSerialization.data(withJSONObject: object).write(to: file)
    rejected()
}
