import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func t40ShutdownWorkerMeasurement(fresh: Bool) -> RecoveryMeasurement {
    var value = physicalRestored(.sleepWake)
    value.finding = .shutdownTimedOut
    let source = fresh ? value.second! : value.first!
    let pending = OutputPreflight(
        synthetic: false, starts: source.starts, issue: source.issue ?? .cleanup, recovered: false,
        inputStages: source.inputStages, localStopSucceeded: nil, inputFailure: source.inputFailure)
    if fresh {
        value.second = pending
        value.wakeSeconds = 2
    } else {
        value.first = pending
        value.second = nil
        value.afterIDs = []
        value.afterIdle = nil
        value.returnSeconds = nil
        value.verifiedReady = false
        value.wakeSeconds = 46
        value.didWake = false
    }
    value.shutdown = .init(phase: .inputA, elapsedSeconds: 4)
    return value
}

@Test func t40ShutdownWorkerReportsOriginalAndFreshEvidence() throws {
    for fresh in [false, true] {
        let store = try physicalWorkerStore(.sleepWake)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let measurement = t40ShutdownWorkerMeasurement(fresh: fresh)
        var releases = 0
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectRecovery: { _, _, event, _ in
                try event("recoveryStage", fresh ? "verificationWarmup" : "initialWarmup")
                try event("recoveryShutdown", "secret-device")
                try event("recoveryShutdown", "inputA")
                try event("recoveryStop", "unconfirmed")
                try event("recoveryIdle", "unavailable")
                try event("recoveryStage", "shutdownTimedOut")
                return measurement
            })
        #expect(code == RunOutcome.failed.exitCode && releases == 1)
        let result = try store.readResult()
        let evidence = try RecoveryEvidence.read(store: store, result: result)
        let saved = try #require(evidence)
        #expect(saved.measurement.shutdown?.phase == .inputA)
        #expect(saved.measurement.wakeSeconds == measurement.wakeSeconds)
        let label = fresh ? "Fresh" : "Original"
        #expect(result.limitations.contains { $0.contains("\(label) shutdown phase: inputA.") })
        #expect(result.limitations.contains { $0.contains("Local stop is unconfirmed. Do not restart.") })
        let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
        #expect(!events.contains("secret-device"))
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        #expect(markdown.contains("\(label) shutdown timed out in inputA after 4.0 seconds."))
        #expect(markdown.contains("Wake observed after \(measurement.wakeSeconds!) seconds."))
        let json = try ReportRenderer.json(directory: store.directory)
        let jsonText = try #require(String(data: json, encoding: .utf8))
        #expect(!jsonText.contains("secret-device"))
    }
}

@Test func t40ShutdownWorkerRejectsUntrustedEvidenceAndEvents() throws {
    var state = VoiceRunState()
    for phase in RecoveryStopPhase.allShutdownTestValues {
        #expect(state.admitRecoveryEvent(name: "recoveryShutdown", detail: phase) == phase)
    }
    #expect(state.admitRecoveryEvent(name: "recoveryShutdown", detail: "inputA:secret") == nil)
    #expect(state.admitRecoveryEvent(name: "recoveryStage", detail: "shutdownTimedOut:secret") == nil)
    var measurement = t40ShutdownWorkerMeasurement(fresh: false)
    measurement.shutdown = nil
    #expect(throws: (any Error).self) { try RecoveryEvidence.validate(measurement) }
}

private extension RecoveryStopPhase {
    static let allShutdownTestValues = ["queued", "outputA", "outputB", "inputA", "inputB", "idle", "release"]
}

@Test func t40ShutdownWorkerCancellationRetainsSafeState() throws {
    let store = try physicalWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var releases = 0
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectRecovery: { _, _, event, _ in
            try event("recoveryStage", "initialWarmup")
            try event("recoveryShutdown", "inputB")
            try event("recoveryStop", "unconfirmed")
            try event("recoveryIdle", "unavailable")
            throw IndependentCapture.Problem.cancelled
        })
    #expect(code == RunOutcome.cancelled.exitCode && releases == 1)
    let result = try store.readResult()
    #expect(result.limitations.contains { $0.contains("Original shutdown phase: inputB.") })
    #expect(result.limitations.contains { $0.contains("Do not restart.") })
}
