import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func bridgeStartupMeasurement(
    issue: SilentIssue, recovered: Bool = true, failure: InputFailure? = nil, stageCount: Int? = nil
) throws -> VoiceMeasurement {
    let proof = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    let count = stageCount ?? (failure?.stage == .inputA || failure?.stage == .outputA ? 1 : 0)
    let preflight = OutputPreflight(
        synthetic: false, starts: Array(proof.starts.prefix(count == 0 ? 0 : 1)),
        issue: issue, recovered: recovered,
        inputStages: Array((proof.inputStages ?? []).prefix(count)), inputFailure: failure)
    return VoiceMeasurement(
        preflight: nil, phases: [], rounds: [], issue: recovered ? .preflight : .cleanup,
        outputPreflight: preflight)
}

private func bridgeStartupRun(
    _ measurement: VoiceMeasurement, events: [(String, String)]
) throws -> (String, String) {
    let store = try voiceWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectVoice: { _, _, _, event, _ in
            for (name, detail) in events { try event(name, detail) }
            return measurement
        })
    let result = try store.readResult()
    #expect(result.outcome == measurement.outcome(command: "bridge"))
    #expect(code == result.outcome.exitCode)
    let readEvidence = try VoiceEvidence.read(store: store, result: result)
    let evidence = try #require(readEvidence)
    #expect(evidence.measurement.issue == measurement.issue)
    #expect(evidence.measurement.outputPreflight?.issue == measurement.outputPreflight?.issue)
    #expect(evidence.measurement.outputPreflight?.inputFailure == measurement.outputPreflight?.inputFailure)
    let detail = result.limitations.joined(separator: " ")
    let reportData = try ReportRenderer.json(directory: store.directory)
    let reportObject = try JSONSerialization.jsonObject(with: reportData)
    let report = try #require(reportObject as? [String: Any])
    let limitations = try #require(report["limitations"] as? [String])
    #expect(limitations == result.limitations)
    let recorded = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    return (detail, recorded)
}

@Test func t40StartupSoloRejectsBridgeRouteEvents() throws {
    let store = try voiceWorkerStore("solo-ba")
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectVoice: { _, _, _, event, _ in
            for (name, detail) in [
                ("routeProfileB", "voice"), ("routeFailure", "input"),
                ("cleanupRouteFailure", "system"), ("startupDefaults", "changing")
            ] {
                try event(name, detail)
            }
            throw IndependentCapture.Problem.cancelled
        })
    let result = try store.readResult()
    #expect(result.outcome == .cancelled)
    let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    for name in ["routeProfileB", "routeFailure", "cleanupRouteFailure", "startupDefaults"] {
        #expect(!events.contains(name))
    }
}

@Test func t40StartupBridgePersistsOnlyAdmittedRouteEvidence() throws {
    let measurement = try bridgeStartupMeasurement(issue: .route, recovered: false)
    let (detail, recorded) = try bridgeStartupRun(
        measurement, events: [
            ("voiceStage", "inputB"), ("routeProfileB", "media"), ("routeProfileB", "private-profile"),
            ("routeProfileB", "voice"), ("routeFailure", "input"), ("routeFailure", "private-failure"),
            ("routeFailure", "media"), ("cleanupRouteFailure", "system"),
            ("cleanupRouteFailure", "private-cleanup"), ("startupDefaults", "changing"),
            ("startupDefaults", "private-default"), ("incident", "route"), ("incident", "cleanup")
        ])
    #expect(detail.contains("B profile: media to voice."))
    #expect(detail.contains("Route failure: input."))
    #expect(detail.contains("Cleanup route failure: system."))
    #expect(detail.contains("First incident: route."))
    #expect(detail.contains("Cleanup failed."))
    for secret in ["private-profile", "private-failure", "private-cleanup", "private-default", "startupDefaults"] {
        #expect(!detail.contains(secret))
        #expect(!recorded.contains(secret))
    }
    for value in ["routeProfileB", "media", "voice", "routeFailure", "input", "cleanupRouteFailure", "system"] {
        #expect(recorded.contains(value))
    }
}

@Test func bridgeStartupWorkerReportsOnlySanitizedSystemSound() throws {
    let measurement = try bridgeStartupMeasurement(issue: .route, recovered: false)
    let (detail, events) = try bridgeStartupRun(
        measurement,
        events: [
            ("voiceStage", "inputB"), ("bridgeDefaults", "changing"),
            ("bridgeDefaults", "private-device-value"), ("bridgeDefaults", "unsettled"),
            ("incident", "route"), ("incident", "cleanup")
        ])
    #expect(detail.contains("route check failed during microphone B startup"))
    #expect(detail.contains("Startup stopped because the system sound did not reach an accepted stable state"))
    #expect(detail.contains("First incident: route."))
    #expect(detail.contains("Cleanup failed. Do not restart until it is resolved."))
    #expect(events.contains("unsettled"))
    #expect(!detail.contains("private-device-value") && !events.contains("private-device-value"))
}

@Test func bridgeStartupWorkerDoesNotDiagnoseRestoredOrUntrustedChanges() throws {
    let measurement = try bridgeStartupMeasurement(issue: .route)
    for events in [
        [("voiceStage", "inputB"), ("bridgeDefaults", "private-device-value"), ("incident", "route")],
        [("voiceStage", "inputB"), ("bridgeDefaults", "unsettled"), ("incident", "route")]
    ] {
        let (detail, recorded) = try bridgeStartupRun(measurement, events: events)
        #expect(!detail.contains("system sound"))
        #expect(!recorded.contains("private-device-value"))
        #expect(!detail.contains("route changed"))
    }
}

@Test func bridgeStartupWorkerDoesNotBlameLaterRoutesOnSystemSound() throws {
    let measurement = try bridgeStartupMeasurement(issue: .route, recovered: false, stageCount: 2)
    let (detail, events) = try bridgeStartupRun(
        measurement,
        events: [
            ("voiceStage", "inputB"), ("bridgeDefaults", "changing"), ("bridgeDefaults", "aligned"),
            ("voiceStage", "outputA"), ("incident", "route"), ("incident", "cleanup")
        ])
    #expect(detail.contains("route check failed during output A startup"))
    #expect(detail.contains("Seat both headsets securely."))
    #expect(detail.contains("First incident: route."))
    #expect(detail.contains("Cleanup failed. Do not restart until it is resolved."))
    #expect(events.contains("aligned"))
    #expect(!detail.contains("system sound"))
    #expect(!detail.contains("route changed"))
    var state = VoiceRunState()
    state.observe(name: "voiceStage", detail: "inputB")
    _ = state.admitBridgeDefaults("changing")
    _ = state.admitBridgeDefaults("unsettled")
    state.observe(name: "incident", detail: "input")
    state.observe(name: "incident", detail: "route")
    #expect(state.bridgeGuidance(measurement) == nil)
}

@Test func bridgeStartupWorkerReportsSilentMicrophonesAndCleanup() throws {
    for recovered in [true, false] {
        for role in [InputFailure.Role.aInput, .bInput, .both] {
            let countsA = InputFailure.Counts(
                sampleBuffers: 500, frames: 240_000, nonzeroSamples: role == .bInput ? 240_000 : 0)
            let countsB = InputFailure.Counts(
                sampleBuffers: 500, frames: 240_000, nonzeroSamples: role == .aInput ? 240_000 : 0)
            let failure = InputFailure(stage: .inputA, role: role, reason: .noSignal, aInput: countsA, bInput: countsB)
            let measurement = try bridgeStartupMeasurement(issue: .input, recovered: recovered, failure: failure)
            var events = [("voiceStage", "inputA"), ("incident", "input")]
            if !recovered { events.append(("incident", "cleanup")) }
            let (detail, _) = try bridgeStartupRun(measurement, events: events)
            let microphone = role == .aInput ? "microphone A" : (role == .bInput ? "microphone B" : "both microphones")
            #expect(detail.contains("500 buffers, 240000 frames"))
            #expect(detail.contains("During muted warmup, count aloud near \(microphone)"))
            #expect(detail.contains("connected to the Mac, not nearby phones"))
            #expect(detail.contains("First incident: input."))
            #expect(detail.contains("Cleanup failed. Do not restart until it is resolved.") == !recovered)
            #expect(!detail.contains("system sound"))
        }
    }
}

@Test func bridgeStartupWorkerCleanPassHasNoStartupDiagnosis() throws {
    let proof = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    let measurement = VoiceMeasurement(
        preflight: nil, phases: voicePhases([.aToB, .bToA, .both], bridge: true), rounds: [],
        issue: nil, outputPreflight: proof)
    let (detail, _) = try bridgeStartupRun(
        measurement,
        events: [
            ("voiceStage", "inputB"), ("bridgeDefaults", "changing"), ("bridgeDefaults", "aligned"),
            ("voiceStage", "routing")
        ])
    #expect(!detail.contains("system sound"))
    #expect(!detail.contains("muted warmup"))

    let complete = OutputPreflight(
        synthetic: false, starts: proof.starts, issue: .route, recovered: false,
        inputStages: proof.inputStages)
    let cleanup = VoiceMeasurement(
        preflight: nil, phases: [], rounds: [], issue: .cleanup, outputPreflight: complete)
    var state = VoiceRunState()
    state.observe(name: "voiceStage", detail: "outputA")
    state.observe(name: "incident", detail: "route")
    #expect(state.bridgeGuidance(cleanup) == nil)
}
