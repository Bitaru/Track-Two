import Foundation
import Testing
@testable import LabControl

@Test func evidenceCannotTurnSyntheticIntoHardwarePass() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let store = try RunStore.create(directory: url, command: "doctor", selectionJSON: nil, inventory: nil,
                                    build: Data("build".utf8), durationSeconds: 30)
    let synthetic = GateEvidence(status: .pass, reason: "Synthetic input", kind: .syntheticTest, reference: "events.jsonl")
    let result = RunResult(request: store.request, requestHash: store.manifest.requestHash, complete: true,
                           outcome: .passed, gates: [.inputTransport: synthetic])
    #expect(throws: RunContractError.invalidGate) { try store.writeResult(result) }
    let measured = GateEvidence(status: .pass, reason: "Observed", kind: .automaticMeasurement, reference: "events.jsonl")
    let valid = RunResult(request: store.request, requestHash: store.manifest.requestHash, complete: true,
                          outcome: .passed, gates: [.inputTransport: measured])
    try store.writeResult(valid)
    let read = try store.readResult()
    #expect(read.gates[.inputTransport]?.status == .pass)
    #expect(read.gates[.latency]?.status == .notTested)
    #expect(read.gates[.mediaCompatibility]?.status == .notTested)
}

@Test func runOutcomeExitCodes() {
    #expect(RunOutcome.passed.exitCode == 0)
    #expect(RunOutcome.failed.exitCode == 2)
    #expect(RunOutcome.pending.exitCode == 3)
    #expect(RunOutcome.invalid.exitCode == 4)
    #expect(RunOutcome.error.exitCode == 5)
    #expect(RunOutcome.busy.exitCode == 6)
    #expect(RunOutcome.timedOut.exitCode == 124)
    #expect(RunOutcome.cancelled.exitCode == 130)
}

@Test func permissionCommandsNeedNoSelection() throws {
    let first = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let second = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let third = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let probeDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: first)
        try? FileManager.default.removeItem(at: second)
        try? FileManager.default.removeItem(at: third)
        try? FileManager.default.removeItem(at: probeDirectory)
    }
    let doctor = try RunStore.create(directory: first, command: "doctor", selectionJSON: nil, inventory: nil,
                                     build: Data("build".utf8), durationSeconds: 30)
    let authorize = try RunStore.create(directory: second, command: "authorize", selectionJSON: nil, inventory: nil,
                                        build: Data("build".utf8), durationSeconds: 30)
    let permission = try RunStore.create(directory: third, command: "permission", selectionJSON: nil, inventory: nil,
                                         build: Data("build".utf8), durationSeconds: 30)
    #expect(throws: RunContractError.invalidIdentity) {
        try RunStore.create(directory: probeDirectory, command: "probe", selectionJSON: nil, inventory: nil,
                            build: Data("build".utf8), durationSeconds: 60)
    }
    #expect(doctor.request.configHash == authorize.request.configHash)
    #expect(doctor.request.configHash == permission.request.configHash)
    #expect(doctor.request.runID != authorize.request.runID)
    #expect(doctor.request.token != authorize.request.token)
    #expect(doctor.request.runID != permission.request.runID)
    #expect(doctor.request.token != permission.request.token)
    _ = try RunStore.open(directory: first, runID: doctor.request.runID, token: doctor.request.token,
                          requestHash: doctor.manifest.requestHash, configHash: doctor.request.configHash,
                          buildHash: doctor.request.buildHash)
    _ = try RunStore.open(directory: third, runID: permission.request.runID, token: permission.request.token,
                          requestHash: permission.manifest.requestHash, configHash: permission.request.configHash,
                          buildHash: permission.request.buildHash)
}
