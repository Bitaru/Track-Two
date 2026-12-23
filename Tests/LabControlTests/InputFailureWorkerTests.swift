import Foundation
import Testing

@testable import LabControl

private func t40MicWorkerPreflight(
    stage: InputFailure.Stage, reason: InputFailure.Reason, role: InputFailure.Role,
    aInput: InputFailure.Counts?, bInput: InputFailure.Counts, recovered: Bool = true,
    localStop: Bool? = nil, synthetic: Bool = false
) throws -> OutputPreflight {
    let routes = try #require(voicePreflight(.ba).transitions.last?.routes)
    let start = OutputStart(destinationA: false, routes: routes, seconds: 3, frames: 100, callbacks: 2)
    let first = OutputInputStage(
        withA: false, routes: routes, seconds: 3, bFrames: 100, bNonzeroSamples: 50,
        aFrames: nil, aNonzeroSamples: nil, outputFrames: 100, outputCallbacks: 2)
    let hasFirst = stage == .inputA || stage == .outputA
    return OutputPreflight(
        synthetic: synthetic, starts: hasFirst ? [start] : [], issue: .input, recovered: recovered,
        inputStages: hasFirst ? [first] : [], localStopSucceeded: localStop,
        inputFailure: .init(stage: stage, role: role, reason: reason, aInput: aInput, bInput: bInput))
}

private struct T40MicWorkerExpectation {
    let section: String
    let preflight: String
    let role: String
    let reason: String
    let counts: [String]
    var absent: [String] = []
}

private func t40MicWorkerCheckCounts(_ counts: [String: Any], expected: InputFailure.Counts) {
    #expect(counts["sampleBuffers"] as? UInt64 == expected.sampleBuffers)
    #expect(counts["frames"] as? UInt64 == expected.frames)
    #expect(counts["nonzeroSamples"] as? UInt64 == expected.nonzeroSamples)
}

private func t40MicWorkerCheckJSON(
    _ data: Data, failure: InputFailure, expected: T40MicWorkerExpectation
) throws {
    let json = try JSONSerialization.jsonObject(with: data)
    let root = try #require(json as? [String: Any])
    #expect(root["outcome"] as? String == RunOutcome.failed.rawValue)
    let evidence = try #require(root[expected.section] as? [String: Any])
    let measurement = try #require(evidence["measurement"] as? [String: Any])
    let saved = try #require(measurement[expected.preflight] as? [String: Any])
    let input = try #require(saved["inputFailure"] as? [String: Any])
    #expect(input["stage"] as? String == failure.stage.rawValue)
    #expect(input["role"] as? String == failure.role.rawValue)
    #expect(input["reason"] as? String == failure.reason.rawValue)
    let bCounts = try #require(input["bInput"] as? [String: Any])
    t40MicWorkerCheckCounts(bCounts, expected: failure.bInput)
    if let expectedCounts = failure.aInput {
        let aCounts = try #require(input["aInput"] as? [String: Any])
        t40MicWorkerCheckCounts(aCounts, expected: expectedCounts)
    } else {
        #expect(input["aInput"] == nil)
    }
}

private func t40MicWorkerCheckReport(
    store: RunStore, result: RunResult, failure: InputFailure, expected: T40MicWorkerExpectation
) throws {
    let detail = try #require(result.limitations.first { $0.contains(expected.role) })
    let values = [failure.stage.rawValue, expected.role, expected.reason] + expected.counts
    for value in values { #expect(detail.contains(value)) }
    for value in expected.absent { #expect(!detail.contains(value)) }
    let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    let finished = try #require(events.split(separator: "\n").last)
    let json = try JSONSerialization.jsonObject(with: Data(finished.utf8))
    let event = try #require(json as? [String: Any])
    #expect(event["name"] as? String == "finished")
    #expect(event["detail"] as? String == detail)
    for format in ["json", "markdown"] {
        let report = try ReportRenderer.render(directory: store.directory, format: format)
        #expect(report.exitCode == 0)
        let replay = try ReportRenderer.render(directory: store.directory, format: format)
        #expect(report.data == replay.data)
        let text = try #require(String(data: report.data, encoding: .utf8))
        if format == "json" {
            try t40MicWorkerCheckJSON(report.data, failure: failure, expected: expected)
        } else {
            #expect(text.contains("Outcome: failed"))
        }
        for value in values { #expect(text.contains(value)) }
        for secret in [store.request.token, "11-22-33-44-55-66", "AA-BB-CC-DD-EE-FF"] {
            #expect(!text.contains(secret))
            #expect(!detail.contains(secret))
            #expect(!events.contains(secret))
        }
    }
}

@Test func t40MicWorkerInitialSilentBAfterSuccessfulB() throws {
    let store = try physicalWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let aCounts = InputFailure.Counts(sampleBuffers: 2, frames: 100, nonzeroSamples: 30)
    let bCounts = InputFailure.Counts(sampleBuffers: 3, frames: 120, nonzeroSamples: 0)
    let preflight = try t40MicWorkerPreflight(
        stage: .inputA, reason: .noSignal, role: .bInput, aInput: aCounts, bInput: bCounts, localStop: true)
    var measurement = RecoveryMeasurement(scenario: .reconnect, synthetic: false)
    measurement.finding = .preflightFailed
    measurement.first = preflight
    var releases = 0
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices, collectRecovery: { _, _, _, _ in measurement })
    #expect(code == RunOutcome.failed.exitCode && releases == 1)
    let result = try store.readResult()
    let readEvidence = try RecoveryEvidence.read(store: store, result: result)
    let evidence = try #require(readEvidence)
    let failure = try #require(evidence.measurement.first?.inputFailure)
    #expect(failure.stage == .inputA && failure.role == .bInput && failure.reason == .noSignal)
    #expect(failure.aInput == aCounts && failure.bInput == bCounts)
    #expect(evidence.measurement.first?.inputStages?.count == 1)
    #expect(evidence.measurement.second == nil && !evidence.measurement.armed)
    #expect(evidence.measurement.first?.localStopSucceeded == true && evidence.measurement.first?.recovered == true)
    #expect(result.gates.values.allSatisfy { $0.status == .notTested })
    try t40MicWorkerCheckReport(
        store: store, result: result, failure: failure,
        expected: .init(
            section: "recovery", preflight: "first", role: "Microphone B", reason: "zero samples only",
            counts: [
                "A: 2 buffers, 100 frames, 30 nonzero samples",
                "B: 3 buffers, 120 frames, 0 nonzero samples"
            ]))
}

@Test func t40MicWorkerFreshNoProgressRetainsPartialCountsAndCleanup() throws {
    let store = try physicalWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let aCounts = InputFailure.Counts(sampleBuffers: 2, frames: 80, nonzeroSamples: 25)
    let bCounts = InputFailure.Counts(sampleBuffers: 3, frames: 90, nonzeroSamples: 40)
    let preflight = try t40MicWorkerPreflight(
        stage: .inputA, reason: .noProgress, role: .aInput, aInput: aCounts, bInput: bCounts,
        recovered: false, localStop: false)
    var measurement = physicalRestored()
    measurement.finding = .stopFailed
    measurement.second = preflight
    var releases = 0
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices, collectRecovery: { _, _, _, _ in measurement })
    #expect(code == RunOutcome.failed.exitCode && releases == 1)
    let result = try store.readResult()
    let readEvidence = try RecoveryEvidence.read(store: store, result: result)
    let evidence = try #require(readEvidence)
    let saved = evidence.measurement
    let failure = try #require(saved.second?.inputFailure)
    #expect(failure.stage == .inputA && failure.role == .aInput && failure.reason == .noProgress)
    #expect(failure.aInput == aCounts && failure.bInput == bCounts)
    #expect(saved.armed && saved.lostA && saved.verifiedReady)
    #expect(saved.first?.localStopSucceeded == true && saved.second?.localStopSucceeded == false)
    #expect(saved.second?.recovered == false && saved.finding == .stopFailed)
    #expect(saved.second?.inputStages?.count == 1)
    #expect(result.gates.values.allSatisfy { $0.status == .notTested })
    try t40MicWorkerCheckReport(
        store: store, result: result, failure: failure,
        expected: .init(
            section: "recovery", preflight: "second", role: "Microphone A", reason: "no new frames",
            counts: [
                "A: 2 buffers, 80 frames, 25 nonzero samples",
                "B: 3 buffers, 90 frames, 40 nonzero samples"
            ]))
}

@Test func t40MicWorkerBridgeAndOutputFailuresDoNotInventA() throws {
    for bridge in [true, false] {
        let mode = OutputMode.bDuplex
        let store =
            try bridge
            ? voiceWorkerStore()
            : RunStore.create(
                directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                command: mode.command, selectionJSON: voiceSelection, inventory: nil, build: Data(),
                durationSeconds: mode.duration)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let bCounts = InputFailure.Counts(sampleBuffers: 0, frames: 0, nonzeroSamples: 0)
        let preflight = try t40MicWorkerPreflight(
            stage: .inputB, reason: .start, role: .bInput, aInput: nil, bInput: bCounts)
        let voice = VoiceMeasurement(
            preflight: nil, phases: [], rounds: [], issue: .preflight, outputPreflight: preflight)
        let output = OutputMeasurement(
            mode: mode, microphonePreflight: nil, outputPreflight: preflight, phases: [], rounds: [], issue: .preflight)
        var releases = 0
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices, collectVoice: { _, _, _, _, _ in voice },
            collectOutput: { _, _, _, _ in output })
        #expect(code == RunOutcome.failed.exitCode && releases == 1)
        let result = try store.readResult()
        let saved: OutputPreflight?
        if bridge {
            let readEvidence = try VoiceEvidence.read(store: store, result: result)
            let evidence = try #require(readEvidence)
            #expect(evidence.measurement.phases.isEmpty && evidence.measurement.rounds.isEmpty)
            saved = evidence.measurement.outputPreflight
        } else {
            let readEvidence = try OutputEvidence.read(store: store, result: result)
            let evidence = try #require(readEvidence)
            #expect(evidence.measurement.phases.isEmpty && evidence.measurement.rounds.isEmpty)
            saved = evidence.measurement.outputPreflight
        }
        let failure = try #require(saved?.inputFailure)
        #expect(failure.stage == .inputB && failure.role == .bInput && failure.reason == .start)
        #expect(failure.aInput == nil && failure.bInput == bCounts && saved?.inputStages?.isEmpty == true)
        #expect(result.gates.values.allSatisfy { $0.status == .notTested })
        try t40MicWorkerCheckReport(
            store: store, result: result, failure: failure,
            expected: .init(
                section: bridge ? "voice" : "outputControl", preflight: "outputPreflight",
                role: "Microphone B", reason: "start",
                counts: ["B: 0 buffers, 0 frames, 0 nonzero samples"], absent: ["Microphone A", "A: "]))
    }
}

@Test func t40MicWorkerRejectsSyntheticFailureEvidence() throws {
    let store = try physicalWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var measurement = RecoveryMeasurement(scenario: .reconnect, synthetic: false)
    measurement.finding = .preflightFailed
    measurement.first = try t40MicWorkerPreflight(
        stage: .inputB, reason: .start, role: .bInput, aInput: nil, bInput: .init(),
        localStop: true, synthetic: true)
    var released = false
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { { released = true } }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices, collectRecovery: { _, _, _, _ in measurement })
    }
    #expect(released)
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("recovery.json").path))
}
