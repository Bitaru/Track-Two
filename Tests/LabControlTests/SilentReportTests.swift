import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func silentReportMeasurement(_ order: StagedOrder, fail: Bool = false) throws -> SilentMeasurement {
    var policy = SilentPlayback(order: order)
    var windows: [SilentPlayback.Window] = []
    var transitions: [SilentTransition] = []
    let input = StagedPair.Input(frames: 4000, nonzeroSamples: 4000, rms: 0.1)
    let output = SilentPlayback.Output(callbacks: 4, frames: 4000)
    let stalled = SilentPlayback.Output(callbacks: 0, frames: 0)
    let mono = SilentRoutes.Format(rate: 48000, channels: 1)
    let stereo = SilentRoutes.Format(rate: 48000, channels: 2)
    let routes = SilentRoutes.Snapshot(aInput: mono, bInput: mono, aOutput: stereo, bOutput: stereo)
    while policy.finding == nil {
        if transitions.last?.stage != policy.stage {
            transitions.append(.init(stage: policy.stage, routes: routes))
        }
        let progress = fail && policy.stage == .first ? stalled : output
        let window = SilentPlayback.Window(
            stage: policy.stage, seconds: 0.25, aInput: input,
            bInput: policy.stage == .anchor ? nil : input,
            aOutput: policy.wantsAOutput ? progress : nil,
            bOutput: policy.wantsBOutput ? progress : nil)
        try policy.observe(window)
        windows.append(window)
    }
    return .init(
        synthetic: false, order: order, windows: windows, transitions: transitions,
        finding: policy.finding, stage: policy.stage, issue: nil, recovered: true)
}

private func silentReportStore(_ order: StagedOrder, outcome: RunOutcome) throws -> RunStore {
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
        command: order == .ab ? "silent-playback-ab" : "silent-playback-ba",
        selectionJSON: selection, inventory: devices, build: Data("build".utf8),
        durationSeconds: SilentEvidence.duration)
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: outcome))
    return store
}

private func silentSave(
    _ measurement: SilentMeasurement, store: RunStore,
    runID: String? = nil, hash: String? = nil
) throws {
    try SilentEvidence(
        runID: runID ?? store.request.runID,
        requestHash: hash ?? store.manifest.requestHash, measurement: measurement
    ).save(store: store)
}

@Test func silentReportBothOutputOrders() throws {
    for order in [StagedOrder.ab, .ba] {
        let store = try silentReportStore(order, outcome: .passed)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let measurement = try silentReportMeasurement(order)
        try silentSave(measurement, store: store)
        let json = try ReportRenderer.json(directory: store.directory)
        let root = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let evidence = try #require(root["silent"] as? [String: Any])
        let rendered = try #require(evidence["measurement"] as? [String: Any])
        #expect(rendered["order"] as? String == order.rawValue)
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        #expect(markdown.contains("Output order: \(order.rawValue)"))
        #expect(markdown.contains("Both outputs elapsed: 10.0 seconds"))
        #expect(markdown.contains("Silence only; output destinations and voices are untested"))
        #expect(!markdown.contains(store.request.token))
    }
}

@Test func silentReportRejectsMissingAndInvalidEvidence() throws {
    let store = try silentReportStore(.ab, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try silentReportMeasurement(.ab)
    func rejected() {
        #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    }
    rejected()
    try silentSave(valid, store: store, runID: "foreign")
    rejected()
    try silentSave(valid, store: store, hash: "foreign")
    rejected()
    let truncated = SilentMeasurement(
        synthetic: false, order: .ab, windows: Array(valid.windows.dropLast()),
        transitions: valid.transitions, finding: valid.finding, stage: valid.stage, issue: nil, recovered: true)
    try silentSave(truncated, store: store)
    rejected()
    let noTransitions = SilentMeasurement(
        synthetic: false, order: .ab, windows: valid.windows,
        transitions: [], finding: valid.finding, stage: valid.stage, issue: nil, recovered: true)
    try silentSave(noTransitions, store: store)
    rejected()
    let synthetic = SilentMeasurement(
        synthetic: true, order: .ab, windows: valid.windows,
        transitions: valid.transitions, finding: valid.finding, stage: valid.stage, issue: nil, recovered: true)
    try silentSave(synthetic, store: store)
    rejected()
    let cleanup = SilentMeasurement(
        synthetic: false, order: .ab, windows: valid.windows,
        transitions: valid.transitions, finding: valid.finding, stage: valid.stage, issue: .cleanup, recovered: false)
    try silentSave(cleanup, store: store)
    rejected()
}

@Test func silentReportRejectsGatePromotionAndFormatChanges() throws {
    let store = try silentReportStore(.ab, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try silentReportMeasurement(.ab)
    try silentSave(valid, store: store)
    for name in GateName.allCases {
        let gate = GateEvidence(
            status: .pass, reason: "claimed", kind: .automaticMeasurement,
            reference: "silent.json")
        try store.writeResult(
            .init(
                request: store.request, requestHash: store.manifest.requestHash,
                complete: true, outcome: .passed, gates: [name: gate]))
        #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    }
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: .passed))
    var transitions = valid.transitions
    let old = transitions[1].routes
    let changed = SilentRoutes.Snapshot(
        aInput: .init(rate: old.aInput.rate + 1, channels: old.aInput.channels),
        bInput: old.bInput, aOutput: old.aOutput, bOutput: old.bOutput)
    transitions[1] = .init(stage: transitions[1].stage, routes: changed)
    let altered = SilentMeasurement(
        synthetic: false, order: .ab, windows: valid.windows,
        transitions: transitions, finding: valid.finding, stage: valid.stage, issue: nil, recovered: true)
    try silentSave(altered, store: store)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }

    let reverse = try silentReportMeasurement(.ba)
    let swapped = SilentMeasurement(
        synthetic: false, order: .ab, windows: reverse.windows,
        transitions: reverse.transitions, finding: reverse.finding, stage: reverse.stage, issue: nil, recovered: true)
    try silentSave(swapped, store: store)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}

@Test func silentReportRejectsTerminalFindingWithInterruption() throws {
    let store = try silentReportStore(.ab, outcome: .failed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try silentReportMeasurement(.ab)
    let interrupted = SilentMeasurement(
        synthetic: false, order: .ab, windows: valid.windows,
        transitions: valid.transitions, finding: valid.finding, stage: valid.stage, issue: .route, recovered: true)
    try silentSave(interrupted, store: store)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}

@Test func silentReportAcceptsFailedCleanup() throws {
    let store = try silentReportStore(.ab, outcome: .failed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try silentReportMeasurement(.ab)
    let cleanup = SilentMeasurement(
        synthetic: false, order: .ab, windows: valid.windows,
        transitions: valid.transitions, finding: valid.finding, stage: valid.stage, issue: .cleanup, recovered: false)
    try silentSave(cleanup, store: store)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("issue: cleanup"))
    #expect(markdown.contains("Idle restored: false"))
}

@Test func silentReportReplaysFailureAndAllowsAbsentPreflight() throws {
    for order in [StagedOrder.ab, .ba] {
        let store = try silentReportStore(order, outcome: .failed)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        _ = try ReportRenderer.json(directory: store.directory)
        let failure = try silentReportMeasurement(order, fail: true)
        try silentSave(failure, store: store)
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        #expect(markdown.contains("Stop stage: first"))
        #expect(markdown.contains(order == .ab ? "stalledAOutput" : "stalledBOutput"))
    }
}
