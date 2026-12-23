import ConversationCore
import CoreAudio
import Foundation
import Testing

@testable import LabControl

private let outputControlSelection = Data(
    """
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)

private func outputControlDevices() -> [Endpoint] {
    [
        "11-22-33-44-55-66:input", "11-22-33-44-55-66:output",
        "AA-BB-CC-DD-EE-FF:input", "AA-BB-CC-DD-EE-FF:output"
    ].enumerated().map { index, uid in
        Endpoint(
            uid: uid, deviceID: UInt32(index + 10), name: uid,
            transport: kAudioDeviceTransportTypeBluetooth, inputChannels: 1, outputChannels: 2)
    }
}

private func outputControlStore(_ mode: OutputMode) throws -> RunStore {
    try RunStore.create(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        command: mode.command, selectionJSON: outputControlSelection, inventory: nil,
        build: Data(), durationSeconds: mode.duration)
}

@Test func outputControlCommandsAndSelectionAreStrict() throws {
    let invalid = Data(
        """
        {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"AA-BB-CC-DD-EE-FF:output"},
        "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"11-22-33-44-55-66:output"}}
        """.utf8)
    for mode in [OutputMode.bOnly, .baMics, .abNoMics, .bDuplex, .bAddMicA, .bAddOutputA, .pitchPairs] {
        #expect(OutputMode(command: mode.command) == mode)
        #expect(RunStore.validDuration(mode.duration, command: mode.command))
        #expect(!RunStore.validDuration(mode == .pitchPairs ? 60 : 180, command: mode.command))
        #expect(!RunStore.validDuration(mode.duration - 1, command: mode.command))
        #expect(throws: (any Error).self) {
            try RunStore.validateConfiguration(command: mode.command, selectionJSON: invalid, inventory: nil)
        }
        #expect(throws: (any Error).self) {
            try RunStore.validateConfiguration(command: mode.command, selectionJSON: nil, inventory: nil)
        }
    }
    for command in ["output", "output-b-only-extra", "output-BA-mics", "output-control"] {
        #expect(!RunStore.validDuration(60, command: command))
    }
}

@Test func outputControlPermissionBoundaryAndLeaseRelease() throws {
    for mode in [OutputMode.bOnly, .baMics, .abNoMics, .bDuplex, .bAddMicA, .bAddOutputA, .pitchPairs] {
        for status in 0...2 {
            let authorized = status == 2
            let store = try outputControlStore(mode)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            var permissionCalls = 0
            var trialCalls = 0
            var releases = 0
            let code = try Worker.execute(
                store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
                collectPermission: { command, _, _ in
                    permissionCalls += 1
                    return try Worker.selectPermission(
                        command: command,
                        status: {
                            PermissionSnapshot.map(authorized ? .authorized : (status == 0 ? .denied : .notDetermined))
                        },
                        request: {
                            Issue.record("Output control must never request permission")
                            return nil
                        })
                }, captureInventory: outputControlDevices,
                collectOutput: { _, actual, _, _ in
                    trialCalls += 1
                    #expect(actual == mode)
                    throw VoiceTrial.Problem.notReady
                })
            #expect(code == RunOutcome.pending.exitCode)
            let requiresPermission = mode.usesMicrophones
            #expect(permissionCalls == (requiresPermission ? 1 : 0))
            #expect(trialCalls == (requiresPermission && !authorized ? 0 : 1))
            #expect(releases == 1)
            #expect(
                !FileManager.default.fileExists(
                    atPath: store.directory.appendingPathComponent("output-control.json").path))
            #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
        }
    }
}

@Test func outputControlRejectsChangedAndMissingRoutes() throws {
    for scenario in 0...2 {
        let store = try outputControlStore(.bOnly)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let devices = outputControlDevices()
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            captureInventory: {
                if scenario == 0 { return Array(devices.dropLast()) }
                if scenario == 1 { return devices + [devices[0]] }
                return devices.map {
                    Endpoint(
                        uid: $0.uid, deviceID: $0.deviceID, name: $0.name, transport: $0.transport,
                        inputChannels: 0, outputChannels: $0.outputChannels)
                }
            },
            collectOutput: { _, _, _, _ in
                Issue.record("Invalid routes must not start a trial")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (scenario == 0 ? RunOutcome.pending : .invalid).exitCode)
    }
}

@Test func outputControlSavesFailedPreflightEvidence() throws {
    for mode in [OutputMode.bOnly, .abNoMics] {
        let store = try outputControlStore(mode)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let measurement = OutputMeasurement(
            mode: mode, microphonePreflight: nil,
            outputPreflight: OutputPreflight(synthetic: false, starts: [], issue: .route, recovered: true),
            phases: [], rounds: [], issue: .preflight)
        var releases = 0
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
            captureInventory: outputControlDevices, collectOutput: { _, _, _, _ in measurement })
        #expect(code == RunOutcome.failed.exitCode)
        #expect(releases == 1)
        let result = try store.readResult()
        let savedEvidence = try OutputEvidence.read(store: store, result: result)
        let evidence = try #require(savedEvidence)
        #expect(evidence.measurement.mode == mode)
        #expect(evidence.measurement.issue == .preflight)
        #expect(result.gates.values.allSatisfy { $0.status == .notTested })
    }
}

private func outputControlVerifyPartialReplay(
    store: RunStore, mode: OutputMode, stageCount: Int
) throws {
    let replay = try ReportRenderer.json(directory: store.directory)
    let report = try #require(JSONSerialization.jsonObject(with: replay) as? [String: Any])
    let output = try #require(report["outputControl"] as? [String: Any])
    let replayMeasurement = try #require(output["measurement"] as? [String: Any])
    let replayPreflight = try #require(replayMeasurement["outputPreflight"] as? [String: Any])
    let replayStages = try #require(replayPreflight["inputStages"] as? [[String: Any]])
    #expect(replayStages.count == stageCount)
    if mode == .bAddOutputA {
        #expect(replayStages.compactMap { $0["withA"] as? Bool } == [false, true])
    }
}

@Test func outputControlDuplexSavesPartialStartupEvidence() throws {
    let routes = try #require(voicePreflight(.ba).transitions.last?.routes)
    for (mode, stageCount) in [
        (OutputMode.bDuplex, 0), (.bAddMicA, 0), (.bAddMicA, 1), (.bAddOutputA, 2)
    ] {
        let store = try outputControlStore(mode)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let start = OutputStart(destinationA: false, routes: routes, seconds: 3, frames: 100, callbacks: 2)
        let stage = OutputInputStage(
            withA: false, routes: routes, seconds: 3, bFrames: 100, bNonzeroSamples: 50,
            aFrames: nil, aNonzeroSamples: nil, outputFrames: 100, outputCallbacks: 2)
        let addedMicrophone = OutputInputStage(
            withA: true, routes: routes, seconds: 10, bFrames: 200, bNonzeroSamples: 80,
            aFrames: 150, aNonzeroSamples: 60, outputFrames: 200, outputCallbacks: 4)
        let stages = Array([stage, addedMicrophone].prefix(stageCount))
        let measurement = OutputMeasurement(
            mode: mode, microphonePreflight: nil,
            outputPreflight: OutputPreflight(
                synthetic: false, starts: stageCount == 0 ? [] : [start],
                issue: mode == .bAddOutputA ? .output : .input,
                recovered: true, inputStages: stages),
            phases: [], rounds: [], issue: .preflight)
        var releases = 0
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
            collectPermission: { command, _, _ in
                try Worker.selectPermission(
                    command: command, status: { PermissionSnapshot.map(.authorized) },
                    request: {
                        Issue.record("Output control must never request permission")
                        return nil
                    })
            },
            captureInventory: outputControlDevices, collectOutput: { _, _, _, _ in measurement })
        #expect(code == RunOutcome.failed.exitCode)
        #expect(releases == 1)
        let result = try store.readResult()
        let savedEvidence = try OutputEvidence.read(store: store, result: result)
        let evidence = try #require(savedEvidence)
        let preflight = try #require(evidence.measurement.outputPreflight)
        #expect(preflight.inputStages?.count == stageCount)
        #expect(preflight.starts.map(\.destinationA) == (stageCount == 0 ? [] : [false]))
        if mode == .bAddOutputA {
            #expect(preflight.issue == .output)
            #expect(preflight.inputStages?.map(\.withA) == [false, true])
        }
        try outputControlVerifyPartialReplay(store: store, mode: mode, stageCount: stageCount)
        #expect(result.gates.values.allSatisfy { $0.status == .notTested })
    }
}

@Test func outputControlPitchWorkerSavesWrongAndMissingAnswers() throws {
    let store = try outputControlStore(.pitchPairs)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let cues = ToneCue.references + Array(ToneCue.deck.prefix(2))
    var phases = voicePhases(cues.map(\.direction))
    for index in phases.indices { phases[index].toneCue = cues[index] }
    let measurement = OutputMeasurement(
        mode: .pitchPairs, microphonePreflight: nil,
        outputPreflight: try outputControlMeasurement(.bAddOutputA).outputPreflight,
        phases: phases, rounds: [.init(direction: cues[2].direction, answer: .high)],
        issue: .responseTimeout)
    var releases = 0
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
        collectPermission: { command, _, _ in
            try Worker.selectPermission(
                command: command, status: { PermissionSnapshot.map(.authorized) },
                request: {
                    Issue.record("Output control must never request permission")
                    return nil
                })
        },
        captureInventory: outputControlDevices,
        collectOutput: { _, mode, _, _ in
            #expect(mode == .pitchPairs)
            return measurement
        })
    #expect(code == RunOutcome.failed.exitCode && releases == 1)
    let result = try store.readResult()
    let saved = try OutputEvidence.read(store: store, result: result)
    let evidence = try #require(saved)
    #expect(result.outcome == .failed)
    #expect(result.gates.values.allSatisfy { $0.status == .notTested })
    #expect(evidence.measurement.mode == .pitchPairs)
    #expect(evidence.measurement.phases.compactMap(\.toneCue) == cues)
    #expect(evidence.measurement.issue == .responseTimeout)
    #expect(evidence.trials.count == 2)
    #expect(evidence.trials[0].matches == false && !evidence.trials[0].noAnswer)
    #expect(evidence.trials[1].noAnswer && evidence.trials[1].response == nil)
}

@Test func outputControlRejectsMismatchedEvidenceAndReleasesLease() throws {
    let store = try outputControlStore(.bOnly)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var releases = 0
    let measurement = OutputMeasurement(
        mode: .abNoMics, microphonePreflight: nil,
        outputPreflight: OutputPreflight(synthetic: false, starts: [], issue: .route, recovered: true),
        phases: [], rounds: [], issue: .preflight)
    #expect(throws: (any Error).self) {
        try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
            captureInventory: outputControlDevices, collectOutput: { _, _, _, _ in measurement })
    }
    #expect(releases == 1)
    #expect(
        !FileManager.default.fileExists(
            atPath: store.directory.appendingPathComponent("output-control.json").path))
}

@Test func outputControlIgnoresStaleCancellation() throws {
    let store = try outputControlStore(.bOnly)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let cancellation = Cancellation(runID: store.request.runID, token: "stale")
    try JSONEncoder().encode(cancellation).write(to: store.directory.appendingPathComponent("cancel.json"))
    var trialCalled = false
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        captureInventory: outputControlDevices,
        collectOutput: { _, _, _, cancelled in
            trialCalled = true
            #expect(!cancelled())
            throw VoiceTrial.Problem.notReady
        })
    #expect(trialCalled)
    #expect(code == RunOutcome.pending.exitCode)
}

@Test func outputControlCancellationTimeoutAndFailureReleaseLease() throws {
    for mode in [OutputMode.abNoMics, .bDuplex, .bAddMicA, .bAddOutputA, .pitchPairs] {
        for scenario in 0...4 {
            let store = try outputControlStore(mode)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            if scenario == 0 { try Controller.cancel(directory: store.directory) }
            var releases = 0
            let code = try Worker.execute(
                store: store, now: Date.init, monotonic: { 100 }, deadline: scenario == 1 ? 100 : 200,
                sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
                collectPermission: { command, _, _ in
                    try Worker.selectPermission(
                        command: command, status: { PermissionSnapshot.map(.authorized) },
                        request: {
                            Issue.record("Output control must never request permission")
                            return nil
                        })
                },
                captureInventory: outputControlDevices,
                collectOutput: { _, _, _, _ in
                    if scenario == 2 { throw IndependentCapture.Problem.cancelled }
                    if scenario == 3 { throw VoiceTrial.Problem.notReady }
                    throw RunContractError.invalidIdentity
                })
            let expected: RunOutcome =
                scenario == 1 ? .timedOut : (scenario == 3 ? .pending : (scenario == 4 ? .error : .cancelled))
            #expect(code == expected.exitCode)
            #expect(releases == (scenario < 2 ? 0 : 1))
            #expect(
                !FileManager.default.fileExists(
                    atPath: store.directory.appendingPathComponent("output-control.json").path))
        }
    }
}
