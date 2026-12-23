import Foundation
import Testing

@testable import LabControl

private func t40WakeRestartPrior(
    synthetic: Bool = false, issue: SilentIssue? = .input, recovered: Bool = true,
    stop: Bool? = true, stages: [OutputInputStage]? = [], failure: InputFailure? = nil
) -> OutputPreflight {
    OutputPreflight(
        synthetic: synthetic, starts: [], issue: issue, recovered: recovered,
        inputStages: stages, localStopSucceeded: stop,
        inputFailure: failure ?? .init(
            stage: .inputB, role: .bInput, reason: .noSignal, aInput: nil,
            bInput: .init(sampleBuffers: 150, frames: 72_000, nonzeroSamples: 0)))
}

private func t40WakeRestartMeasurement() -> RecoveryMeasurement {
    var value = physicalRestored(.sleepWake)
    value.beforeBRestart = t40WakeRestartPrior()
    value.bRestartProof = .init(virtualToVoice: true, silentSeconds: 3, voiceSeconds: 1, idleSeconds: 0.5)
    return value
}

@Test func t40WakeRestartEvidenceAcceptsFinalAndPartialOutcomes() throws {
    var value = t40WakeRestartMeasurement()
    try RecoveryEvidence.validate(value)
    let decoded = try JSONDecoder().decode(RecoveryMeasurement.self, from: JSONEncoder().encode(value))
    try RecoveryEvidence.validate(decoded)
    for finding in [RecoveryMeasurement.Finding.unexpectedChange, .timing, .unavailable, .verificationFailed] {
        value.finding = finding
        value.second = nil
        try RecoveryEvidence.validate(value)
    }
    value.finding = .shutdownTimedOut
    value.shutdown = .init(phase: .inputB, elapsedSeconds: 2)
    try RecoveryEvidence.validate(value)
    value.finding = .restored
    value.shutdown = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40WakeRestartEvidenceRejectsInvalidPriorAndWitnesses() throws {
    var value = t40WakeRestartMeasurement()
    for prior in [
        t40WakeRestartPrior(synthetic: true), t40WakeRestartPrior(issue: .route),
        t40WakeRestartPrior(recovered: false), t40WakeRestartPrior(stop: false),
        t40WakeRestartPrior(stop: nil), t40WakeRestartPrior(stages: nil),
        t40WakeRestartPrior(failure: .init(
            stage: .inputB, role: .bInput, reason: .noSignal, aInput: nil,
            bInput: .init(sampleBuffers: 150, frames: 72_000, nonzeroSamples: 1))),
        t40WakeRestartPrior(failure: .init(
            stage: .inputB, role: .bInput, reason: .noSignal, aInput: nil,
            bInput: .init(sampleBuffers: 0, frames: 0, nonzeroSamples: 0)))
    ] {
        value.beforeBRestart = prior
        #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    }
    value = t40WakeRestartMeasurement()
    value.verifiedReady = false
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored(.reconnect)
    value.beforeBRestart = t40WakeRestartPrior()
    value.bRestartProof = .init(virtualToVoice: true, silentSeconds: 3, voiceSeconds: 1, idleSeconds: 0.5)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = t40WakeRestartMeasurement()
    value.finding = .noWake
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
}

@Test func t40WakeRestartEvidenceRejectsMissingAndInvalidProof() throws {
    var value = t40WakeRestartMeasurement()
    value.bRestartProof = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = physicalRestored(.sleepWake)
    value.bRestartProof = .init(virtualToVoice: true, silentSeconds: 3, voiceSeconds: 1, idleSeconds: 0.5)
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    value = t40WakeRestartMeasurement()
    for proof: RecoveryBRestartProof in [
        .init(virtualToVoice: false, silentSeconds: 3, voiceSeconds: 1, idleSeconds: 0.5),
        .init(virtualToVoice: true, silentSeconds: 2.99, voiceSeconds: 1, idleSeconds: 0.5),
        .init(virtualToVoice: true, silentSeconds: 3.36, voiceSeconds: 1, idleSeconds: 0.5),
        .init(virtualToVoice: true, silentSeconds: .nan, voiceSeconds: 1, idleSeconds: 0.5),
        .init(virtualToVoice: true, silentSeconds: 3, voiceSeconds: 0.49, idleSeconds: 0.5),
        .init(virtualToVoice: true, silentSeconds: 3, voiceSeconds: .infinity, idleSeconds: 0.5),
        .init(virtualToVoice: true, silentSeconds: 3, voiceSeconds: 1, idleSeconds: 0.49),
        .init(virtualToVoice: true, silentSeconds: 3, voiceSeconds: 1, idleSeconds: 3),
        .init(virtualToVoice: true, silentSeconds: 3, voiceSeconds: 1, idleSeconds: .nan)
    ] {
        value.bRestartProof = proof
        #expect(throws: (any Error).self) { try RecoveryEvidence.validate(value) }
    }
}

@Test func t40WakeRestartLegacyEvidenceWithoutProofDecodes() throws {
    let value = physicalRestored(.sleepWake)
    let decoded = try JSONDecoder().decode(RecoveryMeasurement.self, from: JSONEncoder().encode(value))
    #expect(decoded.beforeBRestart == nil && decoded.bRestartProof == nil)
    try RecoveryEvidence.validate(decoded)
}

@Test func t40WakeRestartSafeEventsReplaceStaleIncident() {
    var state = VoiceRunState()
    _ = state.admitRecoveryEvent(name: "voiceStage", detail: "inputB")
    _ = state.admitRecoveryEvent(name: "incident", detail: "input:private")
    _ = state.admitRecoveryEvent(name: "routeProfileB", detail: "voice")
    _ = state.admitRecoveryEvent(name: "startupDefaults", detail: "builtInAligned")
    _ = state.admitRecoveryEvent(name: "recoveryStop", detail: "failed")
    _ = state.admitRecoveryEvent(name: "recoveryStopFailure", detail: "role=bOutput status=-1")
    _ = state.admitRecoveryEvent(name: "recoveryShutdown", detail: "inputB")
    _ = state.admitRecoveryEvent(name: "recoveryIdle", detail: "confirmed")
    #expect(state.admitRecoveryEvent(name: "recoveryRestartB", detail: "rechecking") == "rechecking")
    let aborted = state.recoveryDetail("Failed.")
    #expect(aborted.contains("incident: input"))
    #expect(aborted.contains("Stage: inputB."))
    #expect(aborted.contains("B profile: voice to voice."))
    #expect(aborted.contains("Startup defaults: builtInAligned."))
    #expect(aborted.contains("Recovery stop: failed."))
    #expect(aborted.contains("Stop failure: role=bOutput status=-1."))
    #expect(aborted.contains("shutdown phase: inputB."))
    #expect(aborted.contains("route idle: confirmed."))
    #expect(state.admitRecoveryEvent(name: "recoveryRestartB", detail: "reopening") == "reopening")
    _ = state.admitRecoveryEvent(name: "incident", detail: "format:private")
    let detail = state.recoveryDetail("Failed.")
    #expect(detail.contains("incident: format"))
    #expect(!detail.contains("incident: input"))
    #expect(detail.contains("Stop failure: role=bOutput status=-1."))
    #expect(state.admitRecoveryEvent(name: "recoveryRestartB", detail: "verified") == "verified")
    for event in ["", "rechecking ", "verified:private", "allZero"] {
        #expect(state.admitRecoveryEvent(name: "recoveryRestartB", detail: event) == nil)
    }
    #expect(state.admitRecoveryEvent(name: "recoveryBWindow", detail: "3.0") == nil)
}

@Test func t40WakeRestartReportRejectsTamperedProof() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try RunStore.create(
        directory: root.appendingPathComponent("run"), command: "recovery-sleep-wake",
        selectionJSON: voiceSelection, inventory: nil, build: Data("build".utf8),
        durationSeconds: RecoveryScenario.duration)
    var value = t40WakeRestartMeasurement()
    try RecoveryEvidence(runID: store.request.runID, requestHash: store.manifest.requestHash, measurement: value)
        .save(store: store)
    try store.writeResult(.init(
        request: store.request, requestHash: store.manifest.requestHash, complete: true, outcome: .passed))
    value.bRestartProof = .init(virtualToVoice: false, silentSeconds: 3, voiceSeconds: 1, idleSeconds: 0.5)
    try JSONEncoder().encode(RecoveryEvidence(
        runID: store.request.runID, requestHash: store.manifest.requestHash, measurement: value))
        .write(to: store.directory.appendingPathComponent("recovery.json"))
    #expect(throws: (any Error).self) { try ReportRenderer.markdown(directory: store.directory) }
}

@Test func t40WakeRestartReportReplayKeepsPriorAndFinalDistinct() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try RunStore.create(
        directory: root.appendingPathComponent("run"), command: "recovery-sleep-wake",
        selectionJSON: voiceSelection, inventory: nil, build: Data("build".utf8),
        durationSeconds: RecoveryScenario.duration)
    var value = t40WakeRestartMeasurement()
    try RecoveryEvidence(runID: store.request.runID, requestHash: store.manifest.requestHash, measurement: value)
        .save(store: store)
    try store.writeResult(.init(
        request: store.request, requestHash: store.manifest.requestHash, complete: true, outcome: .passed))
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("Before B restart: issue input"))
    #expect(markdown.contains("150 buffers, 72000 frames, 0 nonzero samples"))
    #expect(markdown.contains("Fresh preflight: issue none"))
    #expect(!markdown.contains("Final fresh preflight: not completed"))
    let json = try ReportRenderer.json(directory: store.directory)
    #expect(try #require(String(data: json, encoding: .utf8)).contains("beforeBRestart"))
    value.second = nil
    let file = store.directory.appendingPathComponent("recovery.json")
    try JSONEncoder().encode(RecoveryEvidence(
        runID: store.request.runID, requestHash: store.manifest.requestHash, measurement: value)).write(to: file)
    #expect(throws: (any Error).self) { try ReportRenderer.markdown(directory: store.directory) }

    let partial = try RunStore.create(
        directory: root.appendingPathComponent("partial"), command: "recovery-sleep-wake",
        selectionJSON: voiceSelection, inventory: nil, build: Data("build".utf8),
        durationSeconds: RecoveryScenario.duration)
    value.finding = .shutdownTimedOut
    value.shutdown = .init(phase: .inputB, elapsedSeconds: 2)
    try RecoveryEvidence(runID: partial.request.runID, requestHash: partial.manifest.requestHash, measurement: value)
        .save(store: partial)
    try partial.writeResult(.init(
        request: partial.request, requestHash: partial.manifest.requestHash, complete: true, outcome: .failed))
    let partialReport = try ReportRenderer.markdown(directory: partial.directory)
    #expect(partialReport.contains("Fresh shutdown timed out"))
    #expect(partialReport.contains("Final fresh preflight: not completed."))
    #expect(partialReport.contains("150 buffers, 72000 frames, 0 nonzero samples"))
}
