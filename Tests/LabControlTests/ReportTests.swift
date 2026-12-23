import Foundation
import Testing
@testable import LabControl

private func reportStore() throws -> RunStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return try RunStore.create(directory: directory, command: "doctor", selectionJSON: nil, inventory: nil,
                               build: Data("build".utf8), durationSeconds: 1)
}

private func reportChange(_ directory: URL, file: String, key: String, value: Any) throws {
    let url = directory.appendingPathComponent(file)
    var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    object[key] = value
    try JSONSerialization.data(withJSONObject: object).write(to: url)
}

@Test func reportRendersCompletedEvidenceWithoutToken() throws {
    let store = try reportStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let gate = GateEvidence(status: .inconclusive, reason: "Synthetic observation", kind: .syntheticTest,
                            reference: "events.jsonl")
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .pending, gates: [.inputTransport: gate],
                                    limitations: ["Identity not verified", "Private \(store.request.token)"]))
    let json = try ReportRenderer.json(directory: store.directory)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(json == (try ReportRenderer.json(directory: store.directory)))
    #expect(markdown == (try ReportRenderer.markdown(directory: store.directory)))
    let decoded = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    #expect(decoded["outcome"] as? String == "pending")
    let gates = try #require(decoded["gates"] as? [[String: Any]])
    #expect(gates.compactMap { $0["name"] as? String } == GateName.allCases.map(\.rawValue))
    #expect(gates[0]["status"] as? String == "INCONCLUSIVE")
    #expect(gates[0]["kind"] as? String == "syntheticTest")
    #expect(gates[0]["reference"] as? String == "events.jsonl")
    #expect(gates[1]["status"] as? String == "NOT_TESTED")
    #expect(markdown.contains("Identity not verified"))
    #expect(markdown.contains("microphoneIndependence: NOT_TESTED"))
    #expect(!markdown.contains(store.request.token))
    #expect(!(try #require(String(data: json, encoding: .utf8))).contains(store.request.token))
}

private func dualReportStore(outcome: RunOutcome) throws -> RunStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let selection = Data("""
        {"schemaVersion":1,"a":{"inputUID":"private-first","outputUID":"private-first"},
        "b":{"inputUID":"private-second","outputUID":"private-second"}}
        """.utf8)
    let inventory = [
        Endpoint(uid: "private-first", deviceID: 1, name: "private-first", transport: 0,
                 inputChannels: 1, outputChannels: 1),
        Endpoint(uid: "private-second", deviceID: 2, name: "private-second", transport: 0,
                 inputChannels: 1, outputChannels: 1)
    ]
    let store = try RunStore.create(directory: directory, command: "capture-control-both", selectionJSON: selection,
                                    inventory: inventory, build: Data("build".utf8), durationSeconds: 1)
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: outcome, limitations: ["private-first"]))
    return store
}

private func saveDualReport(_ store: RunStore, signal: GateStatus, wrongIdentity: Bool = false,
                            synthetic: Bool = false) throws {
    let firstUID = "private-first"
    let secondUID = "private-second"
    let silent = signal == .inconclusive
    func capture(_ uid: String) -> IndependentCaptureReport {
        IndependentCaptureReport(requestedUID: uid, resolvedUniqueID: wrongIdentity ? "wrong" : uid,
                                 resolvedName: uid, backend: "AVFoundation", sampleBuffers: 1, frames: 10,
                                 zeroSamples: silent ? 10 : 0, nonzeroSamples: silent ? 0 : 10,
                                 rms: silent ? 0 : 0.5, peak: silent ? 0 : 0.5,
                                 observedFormat: nil, completedSeconds: 1, disposition: "complete", limitations: [])
    }
    func endpoint(_ uid: String) -> DualCaptureEndpointWindow {
        DualCaptureEndpointWindow(uid: uid, name: uid, sampleBuffers: 1, frames: 10,
                                  zeroSamples: silent ? 10 : 0, nonzeroSamples: silent ? 0 : 10,
                                  rms: silent ? 0 : 0.5, observedFormat: nil)
    }
    let window = DualCaptureWindow(startSeconds: 0, endSeconds: 1,
                                   first: endpoint(firstUID), second: endpoint(secondUID))
    let orders = ["A->B", "B->A"].map {
        DualCaptureOrder(order: $0, status: .pass, overlapSeconds: 1, reason: "private-first",
                         windows: [window], first: capture(firstUID), second: capture(secondUID), signal: signal)
    }
    let report = DualCaptureReport(outcome: signal == .pass ? .passed : .pending, limitations: [],
                                   orders: orders, synthetic: synthetic, microphoneIndependence: .notTested)
    try JSONEncoder().encode(report).write(to: store.directory.appendingPathComponent("dual-capture.json"))
}

@Test func reportIncludesDualCaptureAndSilentSignal() throws {
    for signal: GateStatus in [.pass, .inconclusive] {
        let store = try dualReportStore(outcome: signal == .pass ? .passed : .pending)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try saveDualReport(store, signal: signal)
        let json = try ReportRenderer.json(directory: store.directory)
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        #expect(json == (try ReportRenderer.json(directory: store.directory)))
        #expect(markdown == (try ReportRenderer.markdown(directory: store.directory)))
        let root = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let dual = try #require(root["dualCapture"] as? [String: Any])
        #expect(dual["microphoneIndependence"] as? String == "NOT_TESTED")
        let orders = try #require(dual["orders"] as? [[String: Any]])
        #expect(orders.compactMap { $0["order"] as? String } == ["A->B", "B->A"])
        #expect(orders.allSatisfy { $0["signal"] as? String == signal.rawValue })
        #expect(orders[0]["windowCount"] as? Int == 1)
        #expect(orders[0]["firstBackend"] as? String == "AVFoundation")
        #expect(markdown.contains("signal: \(signal.rawValue)"))
        #expect(markdown.contains("Microphone independence: NOT_TESTED"))
        #expect(!markdown.contains("private-first") && !markdown.contains("private-second"))
        #expect(!markdown.contains(store.request.token))
    }
}

@Test func reportRejectsWrongDualIdentityAndSyntheticEvidence() throws {
    let store = try dualReportStore(outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try saveDualReport(store, signal: .pass, wrongIdentity: true)
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: store.directory) }
    try saveDualReport(store, signal: .pass, synthetic: true)
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.markdown(directory: store.directory) }
    try saveDualReport(store, signal: .inconclusive)
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: store.directory) }
    try saveDualReport(store, signal: .pass)
    try reportChange(store.directory, file: "dual-capture.json", key: "orders", value: [])
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: store.directory) }
}

@Test func reportRetainsFirstOrderWhenSecondRouteDoesNotRecover() throws {
    let store = try dualReportStore(outcome: .pending)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try saveDualReport(store, signal: .inconclusive)
    let file = "dual-capture.json"
    let data = try Data(contentsOf: store.directory.appendingPathComponent(file))
    let source = try JSONDecoder().decode(DualCaptureReport.self, from: data)
    let blocked = DualCaptureOrder(order: "B->A", status: .notTested, overlapSeconds: 0,
        reason: RouteIsolation.Blocked.unstable.rawValue, windows: [], first: nil, second: nil, signal: .inconclusive)
    let orders = try JSONSerialization.jsonObject(with: JSONEncoder().encode([source.orders[0], blocked]))
    try reportChange(store.directory, file: file, key: "orders", value: orders)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains(#"A-\>B: PASS"#))
    #expect(markdown.contains(#"B-\>A: NOT_TESTED"#))
    #expect(markdown.contains(RouteIsolation.Blocked.unstable.rawValue))
}

@Test func reportReplaysStagedWindowsAndRejectsForeignOrSyntheticSuccess() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = Data("""
        {"schemaVersion":1,"a":{"inputUID":"first-in","outputUID":"first-out"},
         "b":{"inputUID":"second-in","outputUID":"second-out"}}
        """.utf8)
    let devices = ["first-in", "first-out", "second-in", "second-out"].enumerated().map {
        Endpoint(uid: $1, deviceID: UInt32($0 + 1), name: $1, transport: 0, inputChannels: 1, outputChannels: 2)
    }
    let store = try RunStore.create(directory: directory, command: "capture-control-staged", selectionJSON: selection,
                                    inventory: devices, build: Data(), durationSeconds: 10)
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .passed))
    #expect(throws: RunContractError.incompleteResult) { try ReportRenderer.json(directory: directory) }
    let measured = try StagedSimulation.run(scenario: "staged-slow").report
    let file = directory.appendingPathComponent("staged.json")
    func save(_ value: StagedCapture.Measurement, hash: String) throws {
        let evidence = StagedEvidence(runID: store.request.runID, requestHash: hash, measurement: value)
        try JSONEncoder().encode(evidence).write(to: file)
    }
    try save(measured, hash: store.manifest.requestHash)
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
    let fixture = StagedCapture.Measurement(synthetic: false, windows: measured.windows, finding: .sustained,
                                            sustainedSeconds: 10, recovered: true)
    try save(fixture, hash: "unrelated")
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
    try save(fixture, hash: store.manifest.requestHash)
    let text = try ReportRenderer.markdown(directory: directory)
    #expect(text.contains("Sustained paired signal: 10.0 seconds"))
    #expect(!text.contains(store.request.token) && !text.contains("first-in"))
    let truncated = StagedCapture.Measurement(synthetic: false, windows: Array(measured.windows.dropLast()),
                                              finding: .sustained, sustainedSeconds: 10, recovered: true)
    try save(truncated, hash: store.manifest.requestHash)
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
}

@Test func reportRejectsForeignMissingAndSyntheticHandoffEvidence() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = Data(#"{"schemaVersion":1,"a":{"inputUID":"left","outputUID":"left"},"b":{"inputUID":"right","outputUID":"right"}}"#.utf8)
    let devices = ["left", "right"].enumerated().map {
        Endpoint(uid: $1, deviceID: UInt32($0 + 1), name: $1, transport: 0, inputChannels: 1, outputChannels: 2)
    }
    let store = try RunStore.create(directory: directory, command: "capture-control-handoff", selectionJSON: selection,
                                    inventory: devices, build: Data(), durationSeconds: 10)
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .passed))
    #expect(throws: RunContractError.incompleteResult) { try ReportRenderer.json(directory: directory) }
    let simulation = try HandoffSimulation.run(scenario: "handoff-normal")
    let evidence = HandoffEvidence(store: store, report: try #require(simulation.report))
    let file = "handoff.json"
    let url = directory.appendingPathComponent(file)
    try JSONEncoder().encode(evidence).write(to: url)
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
    let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(evidence.report)) as? [String: Any])
    var fixture = json
    fixture["synthetic"] = false
    try reportChange(directory, file: file, key: "report", value: fixture)
    let text = try ReportRenderer.markdown(directory: directory)
    #expect(text.contains("B: 160000 frames"))
    #expect(text.contains("First signal observed"))
    #expect(!text.contains(store.request.token))
    try reportChange(directory, file: file, key: "requestHash", value: "different")
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
}

@Test func reportIgnoresDualArtifactForOtherCommands() throws {
    let store = try reportStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .pending))
    try Data("{".utf8).write(to: store.directory.appendingPathComponent("dual-capture.json"))
    let json = try ReportRenderer.json(directory: store.directory)
    let root = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    #expect(root["dualCapture"] == nil)
}

@Test func transitionEvidenceIsScopedAndRedacted() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = Data(#"{"schemaVersion":1,"a":{"inputUID":"private-first","outputUID":"private-first"},"b":{"inputUID":"private-second","outputUID":"private-second"}}"#.utf8)
    let endpoints = [
        Endpoint(uid: "private-first", deviceID: 1, name: "A", transport: 0, inputChannels: 1, outputChannels: 1),
        Endpoint(uid: "private-second", deviceID: 2, name: "B", transport: 0, inputChannels: 1, outputChannels: 1)
    ]
    let store = try RunStore.create(directory: directory, command: "capture-control-transition",
        selectionJSON: selection, inventory: endpoints, build: Data(), durationSeconds: 10)
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .pending, limitations: ["private-first"]))
    let artifact = directory.appendingPathComponent("transition.json")
    let data = Data("""
        {"outcome":"pending","synthetic":false,"limitations":[],"stages":[],"finding":"silent-baseline",
         "firstUID":"private-first","secondUID":"private-second","microphoneIndependence":"NOT_TESTED"}
        """.utf8)
    try data.write(to: artifact)
    let json = try ReportRenderer.json(directory: directory)
    let markdown = try ReportRenderer.markdown(directory: directory)
    let root = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    let transition = try #require(root["transition"] as? [String: Any])
    #expect(transition["finding"] as? String == "silent-baseline")
    #expect(transition["microphoneIndependence"] as? String == "NOT_TESTED")
    #expect(!markdown.contains("private-first") && !markdown.contains("private-second"))
    #expect(!(String(data: json, encoding: .utf8) ?? "").contains("private-first"))
    try reportChange(directory, file: "transition.json", key: "synthetic", value: true)
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
    try data.write(to: artifact)
    try reportChange(directory, file: "transition.json", key: "secondUID", value: "wrong")
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
    try data.write(to: artifact)
    let endpoint: [String: Any] = ["uid": "private-first", "name": "private-first", "sampleBuffers": 1,
        "frames": 10, "zeroSamples": 0, "nonzeroSamples": 10, "rms": 0.5]
    let window: [String: Any] = ["startSeconds": 0, "endSeconds": 0.25, "second": endpoint]
    try reportChange(directory, file: "transition.json", key: "stages",
                     value: [["name": "before", "windows": [window]]])
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
}

@Test func aggregateEvidenceIsScopedAndRedacted() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = Data(#"{"schemaVersion":1,"a":{"inputUID":"private-first","outputUID":"private-first"},"b":{"inputUID":"private-second","outputUID":"private-second"}}"#.utf8)
    let endpoints = [
        Endpoint(uid: "private-first", deviceID: 1, name: "A", transport: 0, inputChannels: 1, outputChannels: 1),
        Endpoint(uid: "private-second", deviceID: 2, name: "B", transport: 0, inputChannels: 1, outputChannels: 1)
    ]
    let store = try RunStore.create(directory: directory, command: "capture-control-aggregate",
        selectionJSON: selection, inventory: endpoints, build: Data(), durationSeconds: 10)
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .pending, limitations: ["private-first"]))
    func input(_ uid: String, _ nonzero: UInt64) -> DualCaptureEndpointWindow {
        DualCaptureEndpointWindow(uid: uid, name: uid, sampleBuffers: 1, frames: 10,
                                  zeroSamples: 10 - nonzero, nonzeroSamples: nonzero,
                                  rms: 0, observedFormat: nil)
    }
    let window = DualCaptureWindow(startSeconds: 0, endSeconds: 0.25,
        first: input("private-first", 5), second: input("private-second", 0))
    let evidence = AggregateReport(outcome: .pending, synthetic: false, limitations: [],
        firstUID: "private-first", secondUID: "private-second", finding: "silent-b",
        microphoneIndependence: .notTested, windows: [window], cleanupVerified: true,
        diagnostics: AggregateDiagnostics())
    let artifact = directory.appendingPathComponent("aggregate.json")
    let data = try JSONEncoder().encode(evidence)
    try data.write(to: artifact)
    let json = try ReportRenderer.json(directory: directory)
    let markdown = try ReportRenderer.markdown(directory: directory)
    #expect(json == (try ReportRenderer.json(directory: directory)))
    let root = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    let aggregate = try #require(root["aggregate"] as? [String: Any])
    #expect(aggregate["firstNonzeroSamples"] as? Int == 5)
    #expect(aggregate["secondNonzeroSamples"] as? Int == 0)
    #expect(aggregate["microphoneIndependence"] as? String == "NOT_TESTED")
    #expect(markdown.contains("Cleanup verified: true"))
    #expect(!markdown.contains("private-first") && !markdown.contains("private-second"))
    #expect(!(String(data: json, encoding: .utf8) ?? "").contains("private-first"))
    try reportChange(directory, file: "aggregate.json", key: "synthetic", value: true)
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
    try data.write(to: artifact)
    try reportChange(directory, file: "aggregate.json", key: "secondUID", value: "wrong")
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: directory) }
}

@Test func reportRejectsInvalidArtifacts() throws {
    let store = try reportStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let resultURL = store.directory.appendingPathComponent("result.json")
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .pending))
    try reportChange(store.directory, file: "result.json", key: "complete", value: false)
    #expect(throws: RunContractError.incompleteResult) { try ReportRenderer.markdown(directory: store.directory) }
    try reportChange(store.directory, file: "result.json", key: "complete", value: true)
    try reportChange(store.directory, file: "result.json", key: "runID", value: "stale")
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: store.directory) }
    try Data("{".utf8).write(to: resultURL)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .pending))
    try reportChange(store.directory, file: "manifest.json", key: "buildHash", value: "stale")
    #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: store.directory) }
}

@Test func reportIncludesProbeStagesWithoutPromotingIndependence() throws {
    let selection = Data("""
        {"schemaVersion":1,"a":{"inputUID":"private-first","outputUID":"private-first"},
         "b":{"inputUID":"private-second","outputUID":"private-second"}}
        """.utf8)
    let endpoints = [
        Endpoint(uid: "private-first", deviceID: 1, name: "A", transport: 0, inputChannels: 1, outputChannels: 1),
        Endpoint(uid: "private-second", deviceID: 2, name: "B", transport: 0, inputChannels: 1, outputChannels: 1)
    ]
    let store = try RunStore.create(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                    command: "probe", selectionJSON: selection, inventory: endpoints,
                                    build: Data(), durationSeconds: 60)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .pending))
    let transport = GateEvidence(status: .pass, reason: "Both inputs delivered frames", kind: .automaticMeasurement)
    let independence = GateEvidence(status: .notTested, reason: "Separate stimuli required", kind: .none)
    let probe = InputProbeReport(stages: [InputProbeStage(name: "A alone", status: .pass, reason: "Frames",
                                                          overlapSeconds: 1, snapshots: []),
                                          InputProbeStage(name: "B alone", status: .notTested, reason: "Pending",
                                                          overlapSeconds: 0, snapshots: [])],
                                 inputTransport: transport, microphoneIndependence: independence,
                                 outputs: .notTested, missingHardware: [], firstFailingTransition: nil)
    let url = store.directory.appendingPathComponent("probe.json")
    try JSONEncoder().encode(probe).write(to: url)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("A alone: PASS"))
    #expect(markdown.contains("B alone: NOT_TESTED"))
    #expect(markdown.contains("Separate stimuli required"))
    #expect(markdown.contains("not independently bound"))
    let json = try ReportRenderer.json(directory: store.directory)
    let decoded = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    let inputProbe = try #require(decoded["inputProbe"] as? [String: Any])
    let findings = try #require(inputProbe["findings"] as? [[String: Any]])
    #expect(findings[1]["status"] as? String == "NOT_TESTED")
    try Data("{".utf8).write(to: url)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}
