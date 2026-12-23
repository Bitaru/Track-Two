import ConversationCore
import CoreAudio
import Foundation
import Testing

@testable import LabControl

let voiceSelection = Data(
    """
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)

func voiceWorkerDevices() -> [Endpoint] {
    [
        "11-22-33-44-55-66:input", "11-22-33-44-55-66:output",
        "AA-BB-CC-DD-EE-FF:input", "AA-BB-CC-DD-EE-FF:output"
    ].enumerated().map { index, uid in
        Endpoint(
            uid: uid, deviceID: UInt32(index + 10), name: uid,
            transport: kAudioDeviceTransportTypeBluetooth, inputChannels: 1, outputChannels: 2)
    }
}

func voiceWorkerStore(_ command: String = "bridge") throws -> RunStore {
    try RunStore.create(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        command: command, selectionJSON: voiceSelection, inventory: nil, build: Data(),
        durationSeconds: command == "bridge" ? 5 : 60)
}

@Test func voiceStoreRejectsMalformedCommandsAndPairing() throws {
    let invalid = Data(
        """
        {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"AA-BB-CC-DD-EE-FF:output"},
        "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"11-22-33-44-55-66:output"}}
        """.utf8)
    for command in ["solo-ab", "solo-ba", "bridge"] {
        #expect(throws: RunContractError.invalidIdentity) {
            try RunStore.validateConfiguration(command: command, selectionJSON: invalid, inventory: nil)
        }
    }
    for command in ["solo", "solo-AB", "solo-ab-extra", "bridge-extra"] {
        #expect(!RunStore.validDuration(60, command: command))
    }
    #expect(!RunStore.validDuration(5.5, command: "bridge"))
    #expect(!RunStore.validDuration(59, command: "solo-ab"))
}

@Test func voiceWorkerPermissionAndChangedRoutesStopBeforeTrial() throws {
    let devices = voiceWorkerDevices()
    for mode in 0...3 {
        let store = try voiceWorkerStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { command, _, _ in
                try Worker.selectPermission(
                    command: command,
                    status: {
                        PermissionSnapshot.map(mode == 0 ? .denied : .authorized)
                    },
                    request: {
                        Issue.record("Unexpected permission request")
                        return nil
                    })
            },
            captureInventory: {
                if mode == 0 {
                    Issue.record("Unexpected inventory")
                    return []
                }
                if mode == 1 { return Array(devices.dropLast()) }
                if mode == 2 { return devices + [devices[0]] }
                return devices.map {
                    Endpoint(
                        uid: $0.uid, deviceID: $0.deviceID, name: $0.name, transport: 0,
                        inputChannels: $0.inputChannels, outputChannels: $0.outputChannels)
                }
            },
            collectVoice: { _, _, _, _, _ in
                Issue.record("Unexpected voice trial")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (mode < 2 ? RunOutcome.pending : .invalid).exitCode)
        #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
    }
}

@Test func voiceWorkerCancellationDeadlineAndApproval() throws {
    for mode in 0...3 {
        let store = try voiceWorkerStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        if mode == 0 { try Controller.cancel(directory: store.directory) }
        let code = try Worker.execute(
            store: store, now: Date.init, monotonic: { 100 }, deadline: mode == 1 ? 100 : 200,
            sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectVoice: { _, _, _, _, _ in
                if mode == 2 { throw IndependentCapture.Problem.cancelled }
                throw VoiceTrial.Problem.notReady
            })
        let expected: RunOutcome = mode == 1 ? .timedOut : (mode == 3 ? .pending : .cancelled)
        #expect(code == expected.exitCode)
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("voice.json").path))
    }
}

private func voiceWorkerMeasurement(
    _ command: String, synthetic: Bool = false,
    order: StagedOrder? = nil
) throws -> VoiceMeasurement {
    let bridge = command == "bridge"
    let rounds: [SoloRound] =
        bridge
        ? []
        : [
            .init(direction: .aToB, answer: .right), .init(direction: .bToA, answer: .left),
            .init(direction: .both, answer: .both), .init(direction: .silent, answer: .neither)
        ]
    let directions: [VoiceDirection] = bridge ? [.aToB, .bToA, .both] : rounds.map(\.direction)
    return try VoiceMeasurement(
        preflight: bridge ? nil : voicePreflight(order ?? (command == "solo-ba" ? .ba : .ab), synthetic: synthetic),
        phases: voicePhases(directions, bridge: bridge), rounds: rounds, issue: nil,
        outputPreflight: bridge ? outputControlMeasurement(.bAddOutputA).outputPreflight : nil)
}

@Test func voiceWorkerPersistsMeasuredEvidenceForBothModes() throws {
    for command in ["bridge", "solo-ab", "solo-ba"] {
        let store = try voiceWorkerStore(command)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let measurement = try voiceWorkerMeasurement(command)
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectVoice: { endpoints, actual, duration, _, cancelled in
                #expect(endpoints.count == 4)
                #expect(actual == command)
                #expect(duration == (command == "bridge" ? 5 : 60))
                #expect(!cancelled())
                return measurement
            })
        #expect(code == RunOutcome.passed.exitCode)
        let result = try store.readResult()
        #expect(result.gates.values.allSatisfy { $0.status == .notTested })
        let savedEvidence = try VoiceEvidence.read(store: store, result: result)
        let evidence = try #require(savedEvidence)
        #expect(evidence.runID == store.request.runID)
        #expect(evidence.requestHash == store.manifest.requestHash)
        _ = try ReportRenderer.json(directory: store.directory)
        try VoiceEvidence(
            runID: "wrong", requestHash: store.manifest.requestHash,
            measurement: measurement
        ).save(store: store)
        #expect(throws: RunContractError.invalidIdentity) { try ReportRenderer.json(directory: store.directory) }
    }
}

@Test func voiceWorkerReleasesLeaseWhenCollectorThrows() throws {
    let store = try voiceWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var released = false
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { { released = true } }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices, collectVoice: { _, _, _, _, _ in throw RunContractError.invalidIdentity })
    #expect(code == RunOutcome.error.exitCode)
    #expect(released)
}

@Test func voiceBridgeWorkerRejectsHistoricalPreflight() throws {
    let store = try voiceWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let measurement = VoiceMeasurement(
        preflight: try voicePreflight(.ab),
        phases: voicePhases([.aToB, .bToA, .both], bridge: true), rounds: [], issue: nil)
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices, collectVoice: { _, _, _, _, _ in measurement })
    }
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("voice.json").path))
}

@Test func voiceWorkerRejectsSyntheticAndMismatchedOrder() throws {
    for synthetic in [false, true] {
        let store = try voiceWorkerStore("solo-ba")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let measurement = try voiceWorkerMeasurement("solo-ba", synthetic: synthetic, order: synthetic ? .ba : .ab)
        var released = false
        #expect(throws: RunContractError.invalidIdentity) {
            try Worker.execute(
                store: store, now: Date.init, sleep: { _ in }, acquire: { { released = true } }, collect: { Data() },
                collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
                captureInventory: voiceWorkerDevices, collectVoice: { _, _, _, _, _ in measurement })
        }
        #expect(released)
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("voice.json").path))
    }
}
