import ConversationCore
import Foundation
import Testing

@testable import LabControl

private let t40ArbiterSelection = Data(
    """
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)

@Test func t40DirectAndArbiterStoreContracts() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    for command in ["arbitrate-audio", "arbitrate-output", "arbitrate-hidden", "direct-hidden"] {
    func create(_ name: String, _ selection: Data?, _ duration: Double, resume: URL? = nil) throws -> RunStore {
        try RunStore.create(directory: root.appendingPathComponent(command + name), command: command,
                            selectionJSON: selection, inventory: nil, build: Data(),
                            durationSeconds: duration, resumingFrom: resume)
    }
    let before = Date()
    let store = try create("valid", t40ArbiterSelection, 10)
    let after = Date()
    #expect((before.addingTimeInterval(70)...after.addingTimeInterval(70)).contains(store.request.deadline))
    #expect(store.request.selectionJSON == t40ArbiterSelection)
    #expect(throws: RunContractError.invalidDuration) { try create("duration", t40ArbiterSelection, 9) }
    #expect(throws: RunContractError.invalidIdentity) { try create("missing", nil, 10) }
    #expect(throws: RunContractError.invalidIdentity) { try create("resume", t40ArbiterSelection, 10, resume: root) }
    let invalid = Data("""
        {"schemaVersion":1,"a":{"inputUID":"same:input","outputUID":"same:output"},
        "b":{"inputUID":"same:input","outputUID":"same:output"}}
        """.utf8)
    #expect(throws: RunContractError.invalidIdentity) { try create("invalid", invalid, 10) }
    }
}

@Test func t40DirectAndArbiterWorkerReportsAndRejectsReplay() throws {
    for command in ["arbitrate-audio", "arbitrate-output", "arbitrate-hidden", "direct-hidden"] {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try RunStore.create(directory: directory, command: command,
                                    selectionJSON: t40ArbiterSelection, inventory: nil,
                                    build: Data(), durationSeconds: 10)
    var calls = 0
    var released = false
    let summary = "Scoped synthetic observation."
    let code = try Worker.execute(
        store: store, now: Date.init, monotonic: { 100 }, deadline: 120,
        sleep: { _ in }, acquire: { { released = true } },
        collect: { Issue.record("Unexpected doctor"); return Data() },
        collectPermission: { _, _, _ in Issue.record("Unexpected permission request"); return nil },
        captureInventory: { Issue.record("Unexpected inventory"); return [] },
        bluetoothAuthorize: { _, _, _ in Issue.record("Unexpected authorization"); return (.error, "") },
        aacpChannel: { _, _, _, _, _ in Issue.record("Unexpected pairing"); return (.error, "") },
        connectB: { _, _, _, _ in Issue.record("Unexpected connection"); return ConnectBResult(.error, .inspection) },
        arbiter: { mode, selection, deadline, cancelled, event in
            calls += 1
            #expect(mode.rawValue == command)
            #expect(selection.participantB.inputUID == "AA-BB-CC-DD-EE-FF:input")
            #expect(deadline == 120 && !cancelled())
            try event("routes", "Synthetic route observation.")
            return (.passed, summary)
        })
    #expect(code == RunOutcome.passed.exitCode && calls == 1 && released)
    let result = try store.readResult()
    #expect(result.outcome == .passed)
    #expect(result.limitations.contains(summary))
    #expect(Set(result.gates.keys) == Set(GateName.allCases))
    #expect(result.gates.values.allSatisfy { $0.status == .notTested })
    let events = try String(contentsOf: directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    let json = try #require(String(data: ReportRenderer.json(directory: directory), encoding: .utf8))
    let markdown = try ReportRenderer.markdown(directory: directory)
    for rendered in [events, json, markdown] {
        #expect(!rendered.contains(store.request.token))
        #expect(!rendered.contains("11-22-33-44-55-66"))
        #expect(!rendered.contains("AA-BB-CC-DD-EE-FF"))
    }
    #expect(json.contains(summary) && markdown.contains(summary))
    #expect(throws: VoiceRunState.ClaimError.self) {
        try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
                           collect: { Data() }, arbiter: { _, _, _, _, _ in
            Issue.record("Repeated operation")
            return (.error, "")
        })
    }
    }
}

@Test func t40HiddenWorkerUsesRealFixtureWithoutMicrophone() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try RunStore.create(directory: directory, command: "arbitrate-hidden",
                                    selectionJSON: t40ArbiterSelection, inventory: nil,
                                    build: Data(), durationSeconds: 10)
    let fixture = try ArbiterFixture()
    let code = try Worker.execute(
        store: store, now: Date.init, monotonic: { 100 }, deadline: 120,
        sleep: { _ in }, acquire: { {} },
        collect: { Issue.record("Unexpected doctor"); return Data() },
        collectPermission: { _, _, _ in Issue.record("Unexpected permission request"); return nil },
        captureInventory: { Issue.record("Unexpected inventory"); return [] },
        arbiter: { mode, selection, _, cancelled, event in
            #expect(mode == .hiddenRecovery)
            #expect(selection.participantA.inputUID == ArbiterFixture.selection.participantA.inputUID)
            #expect(!cancelled())
            let result = try fixture.run(mode: mode)
            for (kind, detail) in fixture.events { try event(kind, detail) }
            return result
        })
    #expect(code == RunOutcome.passed.exitCode)
    #expect(fixture.submitted == 1 && fixture.left == 1 && fixture.captures == 0)
    #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
}

@Test func t40DirectAndArbiterWorkerCancellationAndClocks() throws {
    for command in ["arbitrate-audio", "arbitrate-output", "arbitrate-hidden", "direct-hidden"] {
    for mode in ["before", "late", "expired", "wall", "monotonic", "throw"] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RunStore.create(directory: directory, command: command,
                                        selectionJSON: t40ArbiterSelection, inventory: nil,
                                        build: Data(), durationSeconds: 10)
        if mode == "before" { try Controller.cancel(directory: directory) }
        var wall = store.request.deadline.addingTimeInterval(mode == "expired" ? 0 : -10)
        var clock: TimeInterval = 100
        var calls = 0
        let code = try Worker.execute(
            store: store, now: { wall }, monotonic: { clock }, deadline: 120,
            sleep: { _ in }, acquire: { {} }, collect: { Issue.record("Unexpected doctor"); return Data() },
            arbiter: { arbiterMode, _, _, cancelled, _ in
                #expect(arbiterMode.rawValue == command)
                calls += 1
                if mode == "late" { try Controller.cancel(directory: directory) }
                if mode == "wall" { wall = store.request.deadline }
                if mode == "monotonic" { clock = 120 }
                if mode == "throw" { throw RunContractError.invalidIdentity }
                #expect(cancelled())
                return (.passed, "Default change observed.")
            })
        let expected: RunOutcome = mode == "before" || mode == "late" ? .cancelled
            : mode == "throw" ? .error : .timedOut
        #expect(code == expected.exitCode)
        let result = try store.readResult()
        #expect(result.outcome == expected)
        #expect(result.gates.values.allSatisfy { $0.status == .notTested })
        #expect(calls == (mode == "before" || mode == "expired" ? 0 : 1))
        if ["late", "wall", "monotonic"].contains(mode) {
            #expect(result.limitations.contains { $0.contains("Default change observed.") })
        }
    }
    }
}
