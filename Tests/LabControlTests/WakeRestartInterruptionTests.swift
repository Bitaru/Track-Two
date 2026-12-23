import Foundation
import Testing

@testable import LabControl

private func t40WakeRestartInterruptionMeasurement() -> RecoveryMeasurement {
    var value = physicalRestored(.sleepWake)
    value.beforeBRestart = OutputPreflight(
        synthetic: false, starts: [], issue: .input, recovered: true, inputStages: [], localStopSucceeded: true,
        inputFailure: .init(
            stage: .inputB, role: .bInput, reason: .noSignal, aInput: nil,
            bInput: .init(sampleBuffers: 150, frames: 72_000, nonzeroSamples: 0)))
    value.bRestartProof = .init(virtualToVoice: true, silentSeconds: 3, voiceSeconds: 2, idleSeconds: 0.5)
    return value
}

@Test func t40WakeRestartLateInterruptionRetainsMeasurementWithoutSavingPass() throws {
    for expired in [true, false] {
        let store = try physicalWorkerStore(.sleepWake)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let measurement = t40WakeRestartInterruptionMeasurement()
        var collected = false
        var outcome: RunOutcome?
        var detail = ""
        var events: [String] = []
        let operation = RecoveryOperation(
            store: store, scenario: .sleepWake, permission: PermissionSnapshot.map(.authorized),
            collect: { _, _, event, _ in
                try event("recoveryStage", "verificationWarmup")
                try event("recoveryStop", "succeeded")
                try event("recoveryIdle", "confirmed")
                try event("recoveryIdle", "secret-device")
                collected = true
                return measurement
            }, fence: RecoveryShutdownFence())
        let code = try operation.run(
            inventory: voiceWorkerDevices, timedOut: { collected && expired }, cancelled: { collected },
            event: { _, value in events.append(value) }, finish: { result, text in
                outcome = result
                detail = text
                return result.exitCode
            })
        let expected: RunOutcome = expired ? .timedOut : .cancelled
        #expect(code == expected.exitCode && outcome == expected)
        #expect(detail.contains("Before B restart:"))
        #expect(detail.contains("B: 150 buffers, 72000 frames, 0 nonzero samples"))
        #expect(detail.contains("Final local stop: succeeded."))
        #expect(detail.contains("Final cleanup recovered: true."))
        #expect(detail.contains("Final route idle: confirmed."))
        #expect(detail.contains("Fresh route idle: confirmed."))
        #expect(!detail.contains("secret-device") && !events.contains("secret-device"))
        #expect(!detail.contains(store.request.token))
        #expect(!detail.contains("11-22-33-44-55-66"))
        #expect(!detail.contains("AA-BB-CC-DD-EE-FF"))
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("recovery.json").path))
    }
}

@Test func t40WakeRestartLateInterruptionDoesNotInventFinalStop() throws {
    let store = try physicalWorkerStore(.sleepWake)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var measurement = t40WakeRestartInterruptionMeasurement()
    measurement.finding = .verificationFailed
    measurement.second = nil
    var collected = false
    var detail = ""
    let operation = RecoveryOperation(
        store: store, scenario: .sleepWake, permission: PermissionSnapshot.map(.authorized),
        collect: { _, _, _, _ in collected = true; return measurement }, fence: RecoveryShutdownFence())
    let code = try operation.run(
        inventory: voiceWorkerDevices, timedOut: { false }, cancelled: { collected }, event: { _, _ in },
        finish: { result, text in detail = text; return result.exitCode })
    #expect(code == RunOutcome.cancelled.exitCode)
    #expect(detail.contains("Before B restart:"))
    #expect(detail.contains("Final fresh preflight was not completed."))
    #expect(!detail.contains("Final local stop:"))
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("recovery.json").path))
}

@Test func t40WakeRestartLateInterruptionRetainsFailedStop() throws {
    let store = try physicalWorkerStore(.sleepWake)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var measurement = t40WakeRestartInterruptionMeasurement()
    let final = try #require(measurement.second)
    measurement.second = OutputPreflight(
        synthetic: false, starts: final.starts, issue: .cleanup, recovered: false,
        inputStages: final.inputStages, localStopSucceeded: false)
    measurement.finding = .stopFailed
    var collected = false
    var detail = ""
    let operation = RecoveryOperation(
        store: store, scenario: .sleepWake, permission: PermissionSnapshot.map(.authorized),
        collect: { _, _, _, _ in collected = true; return measurement }, fence: RecoveryShutdownFence())
    let code = try operation.run(
        inventory: voiceWorkerDevices, timedOut: { collected }, cancelled: { false }, event: { _, _ in },
        finish: { result, text in detail = text; return result.exitCode })
    #expect(code == RunOutcome.timedOut.exitCode)
    #expect(detail.contains("Before B restart:"))
    #expect(detail.contains("Final local stop: failed."))
    #expect(detail.contains("Do not restart until it is resolved."))
    #expect(detail.contains("Final cleanup recovered: false."))
    #expect(!detail.contains("Final route idle: confirmed."))
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("recovery.json").path))
}

@Test func t40WakeRestartThrownCancellationDoesNotClaimMeasurement() throws {
    let store = try physicalWorkerStore(.sleepWake)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var detail = ""
    let operation = RecoveryOperation(
        store: store, scenario: .sleepWake, permission: PermissionSnapshot.map(.authorized),
        collect: { _, _, event, _ in
            try event("recoveryStage", "verificationWarmup")
            try event("recoveryStop", "unconfirmed")
            try event("recoveryIdle", "unavailable")
            throw IndependentCapture.Problem.cancelled
        }, fence: RecoveryShutdownFence())
    let code = try operation.run(
        inventory: voiceWorkerDevices, timedOut: { false }, cancelled: { false }, event: { _, _ in },
        finish: { result, text in detail = text; return result.exitCode })
    #expect(code == RunOutcome.cancelled.exitCode)
    #expect(detail.contains("Local stop is unconfirmed. Do not restart."))
    #expect(detail.contains("Fresh route idle: unavailable."))
    #expect(!detail.contains("Before B restart:"))
    #expect(!detail.contains("Final local stop: succeeded."))
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("recovery.json").path))
}
