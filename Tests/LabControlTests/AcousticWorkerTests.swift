import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func t50AcousticStore(_ program: AcousticProgram) throws -> RunStore {
    try RunStore.create(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        command: program.command, selectionJSON: voiceSelection, inventory: nil, build: Data(),
        durationSeconds: program.duration)
}

@Test func t50AcousticWorkerSavesFreshEvidenceAndReports() throws {
    for direction in ["ab", "ba"] {
        for series in ["pilot", "measure"] {
            let program = try #require(AcousticProgram(direction: direction, series: series))
            let store = try t50AcousticStore(program)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            let code = try Worker.execute(
                store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
                collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
                captureInventory: voiceWorkerDevices,
                collectVoice: { endpoints, command, duration, _, cancelled in
                    #expect(endpoints.count == 4 && command == program.command && duration == program.duration)
                    #expect(!cancelled())
                    return try t50AcousticMeasurement(program)
                })
            #expect(code == RunOutcome.passed.exitCode)
            let result = try store.readResult()
            #expect(result.gates.values.allSatisfy { $0.status == .notTested })
            let storedEvidence = try VoiceEvidence.read(store: store, result: result)
            let evidence = try #require(storedEvidence)
            #expect(evidence.runID == store.request.runID)
            #expect(evidence.requestHash == store.manifest.requestHash)
            #expect(evidence.measurement.phases.map(\.acousticBlock) == [.muted, .normal, .shifted])
            let json = try ReportRenderer.json(directory: store.directory)
            let decoded = try JSONSerialization.jsonObject(with: json)
            let object = try #require(decoded as? [String: Any])
            #expect(object["voice"] != nil)
            let markdown = try ReportRenderer.markdown(directory: store.directory)
            #expect(markdown.contains("NOT_TESTED"))
            #expect(throws: (any Error).self) {
                try Worker.execute(
                    store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
                    collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
                    captureInventory: voiceWorkerDevices,
                    collectVoice: { _, _, _, _, _ in
                        Issue.record("Claimed run must not collect again")
                        throw IndependentCapture.Problem.cancelled
                    })
            }
        }
    }
}

@Test func t50AcousticWorkerPermissionAndSessionCancellation() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "pilot"))
    for mode in 0...2 {
        let store = try t50AcousticStore(program)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let fixture = BridgeFixture()
        let prompts = AcousticFixturePrompts(fixture)
        prompts.approved = mode != 1
        if mode == 2 { prompts.stopAtSlot = 5 }
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(mode == 0 ? .denied : .authorized) },
            captureInventory: voiceWorkerDevices,
            collectVoice: { _, command, duration, _, _ in
                #expect(mode != 0)
                return try VoiceTrial.runBridge(
                    duration: duration, prompts: prompts,
                    callbacks: VoiceTrial.BridgeCallbacks(event: { _, _ in }, cancelled: { false }),
                    dependencies: VoiceTrial.BridgeDependencies(
                        now: fixture.now, sleep: fixture.sleep,
                        outputs: { event, cancelled, body in
                            try fixture.transport().runBridge(event: event, cancelled: cancelled, body: body)
                        }), command: command)
            })
        #expect(code == (mode == 2 ? RunOutcome.cancelled : .pending).exitCode)
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("voice.json").path))
        let result = try store.readResult()
        #expect(result.gates.values.allSatisfy { $0.status == .notTested })
        if mode != 2 { #expect(fixture.sessions.isEmpty) }
        if mode == 2 {
            #expect(prompts.cues.contains { $0.0 == .acousticPulse(5) })
            #expect(fixture.sessions.allSatisfy { !$0.running && $0.lane?.snapshot().invalidated == true })
            #expect(fixture.silent.sinks.allSatisfy { !$0.running })
        }
    }
}

@Test func t50AcousticWorkerMissingRouteStopsBeforeCollection() throws {
    let program = try #require(AcousticProgram(direction: "ba", series: "pilot"))
    let store = try t50AcousticStore(program)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: { Array(voiceWorkerDevices().dropLast()) },
        collectVoice: { _, _, _, _, _ in
            Issue.record("Missing route must not start a voice session")
            throw IndependentCapture.Problem.cancelled
        })
    #expect(code == RunOutcome.pending.exitCode)
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("voice.json").path))
    let result = try store.readResult()
    #expect(result.gates.values.allSatisfy { $0.status == .notTested })
}

@Test func t50AcousticWorkerLongestCommandHasSessionBudget() throws {
    let program = try #require(AcousticProgram(direction: "ba", series: "measure"))
    let before = Date()
    let store = try t50AcousticStore(program)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    #expect(store.request.deadline.timeIntervalSince(before) >= program.duration + 26)
    let fixture = BridgeFixture()
    let prompts = AcousticFixturePrompts(fixture)
    prompts.stopAtSlot = program.total
    let code = try Worker.execute(
        store: store, now: Date.init, monotonic: fixture.now, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectVoice: { _, command, duration, _, _ in
            try VoiceTrial.runBridge(
                duration: duration, prompts: prompts,
                callbacks: VoiceTrial.BridgeCallbacks(event: { _, _ in }, cancelled: { false }),
                dependencies: VoiceTrial.BridgeDependencies(
                    now: fixture.now, sleep: fixture.sleep,
                    outputs: { event, cancelled, body in
                        try fixture.transport().runBridge(event: event, cancelled: cancelled, body: body)
                    }), command: command)
        })
    #expect(code == RunOutcome.cancelled.exitCode)
    #expect(prompts.cues.contains { $0.0 == .acousticPulse(program.total) })
}
