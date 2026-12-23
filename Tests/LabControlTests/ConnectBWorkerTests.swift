import ConversationCore
import Foundation
import Testing

@testable import LabControl

private let t40ConnectBSelection = Data(
    """
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)

@Test func t40ConnectBStoreContracts() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    func create(_ name: String, _ selection: Data?, _ duration: Double) throws -> RunStore {
        try RunStore.create(
            directory: root.appendingPathComponent(name), command: "connect-b",
            selectionJSON: selection, inventory: nil, build: Data(), durationSeconds: duration)
    }
    let before = Date()
    let store = try create("valid", t40ConnectBSelection, 10)
    let after = Date()
    #expect(store.request.command == "connect-b")
    #expect(store.request.selectionJSON == t40ConnectBSelection)
    #expect(store.request.durationSeconds == 10)
    #expect((before.addingTimeInterval(20)...after.addingTimeInterval(20)).contains(store.request.deadline))
    #expect(throws: RunContractError.invalidDuration) { try create("duration", t40ConnectBSelection, 9) }
    #expect(throws: RunContractError.invalidIdentity) { try create("missing", nil, 10) }
    let invalid = Data(
        """
        {"schemaVersion":1,"a":{"inputUID":"A","outputUID":"A"},
        "b":{"inputUID":"B","outputUID":"B"}}
        """.utf8)
    #expect(throws: RunContractError.invalidIdentity) { try create("invalid", invalid, 10) }
}

@Test func t40ConnectBWorkerOutcomeAndClaim() throws {
    let cases: [(RunOutcome, ConnectBReason)] = [
        (.passed, .restored), (.pending, .authorization), (.failed, .defaultsChanged), (.error, .inspection)
    ]
    for (outcome, reason) in cases {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RunStore.create(
            directory: directory, command: "connect-b", selectionJSON: t40ConnectBSelection,
            inventory: nil, build: Data(), durationSeconds: 10)
        var released = false
        var calls = 0
        let code = try Worker.execute(
            store: store, now: Date.init, monotonic: { 100 }, deadline: 120,
            sleep: { _ in }, acquire: { { released = true } },
            collect: {
                Issue.record("Unexpected doctor")
                return Data()
            },
            collectPermission: { _, _, _ in
                Issue.record("Unexpected microphone access")
                return nil
            },
            captureInventory: {
                Issue.record("Unexpected inventory")
                return []
            },
            bluetoothAuthorize: { _, _, _ in
                Issue.record("Unexpected authorization")
                return (.error, "")
            },
            aacpChannel: { _, _, _, _, _ in
                Issue.record("Unexpected channel")
                return (.error, "")
            },
            connectB: { selection, deadline, cancelled, event in
                calls += 1
                #expect(selection.participantB.inputUID == "AA-BB-CC-DD-EE-FF:input")
                #expect(deadline == 120)
                #expect(!cancelled())
                try event("submission", "Request submitted")
                return ConnectBResult(outcome, reason)
            })
        #expect(code == outcome.exitCode)
        #expect(released && calls == 1)
        try checkConnectionReport(store, outcome: outcome, reason: reason)
        try checkConnectionClaim(store)
    }
}

private func checkConnectionReport(_ store: RunStore, outcome: RunOutcome, reason: ConnectBReason) throws {
    let result = try store.readResult()
    #expect(result.outcome == outcome)
    #expect(result.gates.values.allSatisfy { $0.status == .notTested })
    let hasReason = result.limitations.contains(reason.rawValue)
    #expect(hasReason)
    let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    let json = try #require(String(data: ReportRenderer.json(directory: store.directory), encoding: .utf8))
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    for report in [json, markdown, events] {
        let hasReason = report.contains(reason.rawValue)
        let hasIdentifier = [store.request.token, "AA-BB-CC-DD-EE-FF", "11-22-33-44-55-66"]
            .contains { report.contains($0) }
        #expect(hasReason)
        #expect(!hasIdentifier)
    }
}

private func checkConnectionClaim(_ store: RunStore) throws {
    #expect(throws: VoiceRunState.ClaimError.self) {
        try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
            collect: { Data() },
            connectB: { _, _, _, _ in
                Issue.record("Repeated operation")
                return ConnectBResult(.passed, .restored)
            })
    }
}

@Test func t40ConnectBClaimBlocksReplayBeforeHeartbeat() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try RunStore.create(
        directory: directory, command: "connect-b", selectionJSON: t40ConnectBSelection,
        inventory: nil, build: Data(), durationSeconds: 10)
    try VoiceRunState.claim(store: store)
    try checkConnectionClaim(store)
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("heartbeat.json").path))
}

@Test func t40ConnectBCancellationAndDeadline() throws {
    for mode in ["before", "expired", "late", "wall", "monotonic", "throw"] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RunStore.create(
            directory: directory, command: "connect-b", selectionJSON: t40ConnectBSelection,
            inventory: nil, build: Data(), durationSeconds: 10)
        if mode == "before" { try Controller.cancel(directory: directory) }
        var clock: TimeInterval = 100
        var wall = store.request.deadline.addingTimeInterval(mode == "expired" ? 0 : -10)
        var calls = 0
        let code = try Worker.execute(
            store: store, now: { wall }, monotonic: { clock }, deadline: 120,
            sleep: { _ in }, acquire: { {} },
            collect: {
                Issue.record("Unexpected doctor")
                return Data()
            },
            connectB: { _, _, cancelled, _ in
                calls += 1
                if mode == "late" { try Controller.cancel(directory: directory) }
                if mode == "wall" { wall = store.request.deadline }
                if mode == "monotonic" { clock = 120 }
                if mode == "throw" { throw RunContractError.invalidIdentity }
                #expect(cancelled())
                let summary = ConnectBSummary(
                    inputChanged: true, outputChanged: false, systemOutputChanged: false,
                    routesStable: true, defaultsStable: true)
                return ConnectBResult(.passed, .restored, observation: summary)
            })
        let expected: RunOutcome =
            mode == "before" || mode == "late"
            ? .cancelled
            : mode == "throw" ? .error : .timedOut
        #expect(code == expected.exitCode)
        let result = try store.readResult()
        #expect(result.outcome == expected)
        if mode == "late" || mode == "wall" || mode == "monotonic" {
            let detail = result.limitations.joined(separator: " ")
            let hasChanges = detail.contains("Defaults changed at least once: input")
            let routesUnconfirmed = detail.contains("Routes: not confirmed")
            let defaultsUnconfirmed = detail.contains("Current defaults: not confirmed")
            let hasRestoredReason = detail.contains(ConnectBReason.restored.rawValue)
            #expect(hasChanges)
            #expect(routesUnconfirmed)
            #expect(defaultsUnconfirmed)
            #expect(!hasRestoredReason)
        }
        #expect(calls == (mode == "before" || mode == "expired" ? 0 : 1))
    }
}

@Test func t40ConnectBFixtureReportsObservedDefaults() throws {
    for mode in ["unchanged", "switched", "reverted", "partial", "unstable", "input", "output", "system"] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RunStore.create(
            directory: directory, command: "connect-b", selectionJSON: t40ConnectBSelection,
            inventory: nil, build: Data(), durationSeconds: 10)
        let fixture = ConnectBFixture()
        let original = fixture.defaults
        fixture.defaultsOverride = { time in
            if mode == "unchanged" || time < 1 || (mode == "reverted" && time >= 2) { return original }
            return AudioDefaults(
                input: mode == "output" || mode == "system" ? original.input : 4,
                output: mode == "input" || mode == "system" ? original.output : 5,
                systemOutput: mode == "input" || mode == "output" ? original.systemOutput : 5)
        }
        if mode == "partial" { fixture.outputAt = 20 }
        if mode == "unstable" { fixture.connectedOverride = { $0 >= 0.2 && $0 < 2 } }
        let code = try Worker.execute(
            store: store, now: Date.init, monotonic: { 100 }, deadline: 120,
            sleep: { _ in }, acquire: { {} }, collect: { Data() },
            connectB: { _, _, _, event in
                try withoutActuallyEscaping(event) { emit in
                    fixture.eventOverride = emit
                    defer { fixture.eventOverride = nil }
                    return try fixture.run(deadline: 20)
                }
            })
        let result = try store.readResult()
        let expected: RunOutcome = mode == "unchanged" ? .passed : mode == "partial" ? .timedOut : .failed
        #expect(code == expected.exitCode && result.outcome == expected)
        let reason: ConnectBReason =
            mode == "unchanged"
            ? .restored
            : mode == "partial" ? .missingAudio : mode == "unstable" ? .instability : .defaultsChanged
        guard let detail = result.limitations.first(where: { $0.contains(reason.rawValue) }) else {
            throw RunContractError.invalidIdentity
        }
        t40ConnectBCheckFindings(detail, mode: mode)
        try t40ConnectBCheckRendered(store, detail: detail)
        #expect(fixture.requests == 1)
    }
}

private func t40ConnectBCheckFindings(_ detail: String, mode: String) {
    let hasRoutes = detail.contains("Routes: \(mode == "partial" || mode == "unstable" ? "not confirmed" : "stable")")
    let hasDefaults = detail.contains("Current defaults: \(mode == "unstable" ? "not confirmed" : "stable")")
    #expect(hasRoutes)
    #expect(hasDefaults)
    if mode == "unchanged" {
        let hasNoChanges = detail.contains("No default changes observed.")
        #expect(hasNoChanges)
    } else {
        let slots =
            mode == "input"
            ? "input"
            : mode == "output"
                ? "output"
                : mode == "system" ? "system output" : "input, output, system output"
        let hasChanges = detail.contains("Defaults changed at least once: \(slots);")
        let hasReversalExplanation = detail.contains("A later reversal does not clear this change.")
        #expect(hasChanges)
        #expect(hasReversalExplanation)
    }
    let hasNumber = detail.contains(where: { $0.isNumber })
    #expect(!hasNumber)
}

private func t40ConnectBCheckRendered(_ store: RunStore, detail: String) throws {
    let result = try store.readResult()
    let tokenMatches = result.token == store.request.token
    let detailMatches = result.limitations.contains(detail)
    #expect(tokenMatches)
    #expect(detailMatches)
    #expect(Set(result.gates.keys) == Set(GateName.allCases))
    #expect(result.gates.values.allSatisfy { $0.status == .notTested })

    let resultData = try Data(contentsOf: store.directory.appendingPathComponent("result.json"))
    guard var resultFields = try JSONSerialization.jsonObject(with: resultData) as? [String: Any] else {
        throw RunContractError.invalidIdentity
    }
    resultFields.removeValue(forKey: "token")
    let remainingResult = try JSONSerialization.data(withJSONObject: resultFields)
    let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    let jsonData = try ReportRenderer.json(directory: store.directory)
    guard let json = String(data: jsonData, encoding: .utf8),
        let resultWithoutToken = String(data: remainingResult, encoding: .utf8)
    else {
        throw RunContractError.invalidIdentity
    }
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    let jsonReplays = try ReportRenderer.json(directory: store.directory) == jsonData
    let markdownReplays = try ReportRenderer.markdown(directory: store.directory) == markdown
    #expect(jsonReplays)
    #expect(markdownReplays)
    for report in [events, json, markdown] {
        let containsDetail = report.contains(detail)
        #expect(containsDetail)
    }
    let identifiers = [
        store.request.token, "AA-BB-CC-DD-EE-FF", "11-22-33-44-55-66",
        "AA-BB-CC-DD-EE-01", "AA-BB-CC-DD-EE-02"
    ]
    for content in [detail, resultWithoutToken, events, json, markdown] {
        let containsIdentifier = identifiers.contains { content.contains($0) }
        #expect(!containsIdentifier)
    }
}
