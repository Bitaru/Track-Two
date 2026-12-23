import ConversationCore
import Foundation
import Testing

@testable import LabControl

func physicalWorkerStore(_ scenario: RecoveryScenario = .reconnect) throws -> RunStore {
    try RunStore.create(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        command: scenario.command, selectionJSON: voiceSelection, inventory: nil, build: Data(),
        durationSeconds: RecoveryScenario.duration)
}

@Test func t40PhysicalWorkerRejectsInvalidConfiguration() throws {
    let mixed = Data(
        """
        {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"AA-BB-CC-DD-EE-FF:output"},
        "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"11-22-33-44-55-66:output"}}
        """.utf8)
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        #expect(RunStore.validDuration(RecoveryScenario.duration, command: scenario.command))
        #expect(!RunStore.validDuration(RecoveryScenario.duration - 1, command: scenario.command))
        for selection in [mixed, Data("{}".utf8)] {
            #expect(throws: (any Error).self) {
                try RunStore.validateConfiguration(command: scenario.command, selectionJSON: selection, inventory: nil)
            }
        }
        #expect(throws: (any Error).self) {
            try RunStore.validateConfiguration(command: scenario.command, selectionJSON: nil, inventory: nil)
        }
    }
    for command in ["recovery", "recovery-reconnect-extra", "recovery-sleep"] {
        #expect(!RunStore.validDuration(RecoveryScenario.duration, command: command))
    }
}

@Test func t40PhysicalWorkerStopsBeforeTrialForPermissionAndRoutes() throws {
    for mode in 0...3 {
        let store = try physicalWorkerStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let devices = voiceWorkerDevices()
        var releases = 0
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
            collectPermission: { command, _, _ in
                try Worker.selectPermission(
                    command: command,
                    status: {
                        PermissionSnapshot.map(mode == 0 ? .denied : .authorized)
                    },
                    request: {
                        Issue.record("Recovery must not request permission")
                        return nil
                    })
            },
            captureInventory: {
                if mode == 0 {
                    Issue.record("Denied permission must stop inventory")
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
            collectRecovery: { _, _, _, _ in
                Issue.record("Invalid routes must not start recovery")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (mode < 2 ? RunOutcome.pending : .invalid).exitCode)
        #expect(releases == 1)
        #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
    }
}

@Test func t40PhysicalWorkerCannotEnterTwice() throws {
    let store = try physicalWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var calls = 0
    func execute() throws -> Int32 {
        try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectRecovery: { _, scenario, _, _ in
                calls += 1
                return RecoveryMeasurement(scenario: scenario, synthetic: false)
            })
    }
    #expect(try execute() == RunOutcome.pending.exitCode)
    #expect(throws: (any Error).self) { try execute() }
    #expect(calls == 1)
}

@Test func t40PhysicalWorkerPreservesFailedPartialMeasurement() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        let store = try physicalWorkerStore(scenario)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var measurement = RecoveryMeasurement(scenario: scenario, synthetic: false)
        measurement.finding = .preflightFailed
        measurement.first = OutputPreflight(
            synthetic: false, starts: [], issue: .route, recovered: true,
            inputStages: [], localStopSucceeded: true)
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectRecovery: { _, _, event, _ in
                try event("incident", "route: interrupted")
                return measurement
            })
        #expect(code == RunOutcome.failed.exitCode)
        let result = try store.readResult()
        let evidence = try RecoveryEvidence.read(store: store, result: result)
        let saved = try #require(evidence)
        #expect(saved.measurement.first?.issue == .route)
        #expect(result.limitations.contains { $0.contains(measurement.detail) })
    }
}

private func emitStartupRecoveryEvidence(_ event: (String, String) throws -> Void) throws {
    for (name, detail) in [
        ("routeProfileB", "media"), ("routeProfileB", "secret-profile"), ("routeProfileB", "voice"),
        ("startupDefaults", "changing"), ("startupDefaults", "secret-default"),
        ("routeFailure", "input"), ("routeFailure", "secret-route"), ("routeFailure", "media"),
        ("cleanupRouteFailure", "system"), ("cleanupRouteFailure", "secret-cleanup")
    ] {
        try event(name, detail)
    }
}

@Test func t40PhysicalWorkerAbortPreservesSanitizedRecoveryState() throws {
    for mode in 0...2 {
        let store = try physicalWorkerStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectRecovery: { _, scenario, event, _ in
                try event("recoveryStage", "initialWarmup")
                try emitStartupRecoveryEvidence(event)
                try event("voiceStage", "monitoring")
                try event("recoveryStage", "armed")
                try event("recoveryStage", "confirmingLoss")
                try event("incident", "route: secret-device")
                try event("recoveryRead", "phase=loss role=unknown selector=123 status=-42")
                try event("recoveryRead", "phase=loss role=secret-device selector=123 status=-42")
                try event("recoveryRead", "phase=loss role=aInput selector=123 status=secret-status")
                try event("recoveryStopFailure", "role=secret-stop status=-13")
                try event("recoveryPresence", "partial")
                try event("recoveryStopFailure", "role=aOutput status=-13")
                try event("recoveryStop", "failed")
                try event("recoveryIdle", "unavailable")
                try event("unknown-secret", "secret-device")
                if mode == 0 { throw IndependentCapture.Problem.cancelled }
                if mode == 1 { throw SilentSinkError(operation: "secret-device", status: -13, stopStatus: nil) }
                var measurement = RecoveryMeasurement(scenario: scenario, synthetic: false)
                measurement.finding = .preflightFailed
                return measurement
            })
        let expected: RunOutcome = mode == 0 ? .cancelled : (mode == 1 ? .error : .failed)
        #expect(code == expected.exitCode)
        let result = try store.readResult()
        let text = result.limitations.joined(separator: " ")
        #expect(text.contains("confirmingLoss"))
        #expect(text.contains("First incident: route"))
        #expect(text.contains("phase=loss role=unknown selector=123 status=-42"))
        #expect(text.contains("Recovery stop: failed"))
        #expect(text.contains("role=aOutput status=-13"))
        #expect(text.contains("Original route idle: unavailable"))
        #expect(text.contains("B profile: media to voice."))
        #expect(text.contains("Startup defaults: changing."))
        #expect(text.contains("Route failure: input."))
        #expect(text.contains("Cleanup route failure: system."))
        #expect(!text.contains("secret-device"))
        #expect(!text.contains("could not start"))
        if mode == 2 { try checkSanitizedRecoveryReport(store: store, result: result) }
    }
}

private func checkSanitizedRecoveryReport(store: RunStore, result: RunResult) throws {
    let evidence = try RecoveryEvidence.read(store: store, result: result)
    let saved = try #require(evidence)
    let rereadEvidence = try RecoveryEvidence.read(store: store, result: result)
    let reread = try #require(rereadEvidence)
    #expect(saved.measurement.finding == .preflightFailed)
    #expect(reread.measurement.finding == .preflightFailed)
    let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    #expect(events.contains("phase=loss role=unknown selector=123 status=-42"))
    #expect(events.contains("role=aOutput status=-13"))
    for value in ["routeProfileB", "media", "voice", "startupDefaults", "changing",
                  "routeFailure", "input", "cleanupRouteFailure", "system"] {
        #expect(events.contains(value))
    }
    for secret in [
        "secret-device", "secret-status", "secret-stop", "secret-profile", "secret-default", "secret-route",
        "secret-cleanup", "unknown-secret"
    ] {
        #expect(!events.contains(secret))
    }
    for format in ["json", "markdown"] {
        let report = try ReportRenderer.render(directory: store.directory, format: format)
        let replay = try ReportRenderer.render(directory: store.directory, format: format)
        #expect(report.exitCode == 0)
        #expect(report.data == replay.data)
        let rendered = try #require(String(data: report.data, encoding: .utf8))
        if format == "json" {
            let object = try JSONSerialization.jsonObject(with: report.data)
            let root = try #require(object as? [String: Any])
            #expect(root["outcome"] as? String == "failed")
        } else {
            #expect(rendered.contains("Outcome: failed"))
        }
        #expect(rendered.contains("Recovery stop: failed"))
        #expect(rendered.contains("A local stop failed"))
        #expect(rendered.contains("role=aOutput status=-13"))
        #expect(rendered.contains("B profile: media to voice."))
        #expect(rendered.contains("Route failure: input."))
        #expect(rendered.contains("Cleanup route failure: system."))
        for secret in [
            "secret-device", "secret-status", "secret-stop", "secret-profile", "secret-default", "secret-route",
            "secret-cleanup", "unknown-secret", store.request.token
        ] {
            #expect(!rendered.contains(secret))
        }
    }
}

@Test func t40PhysicalWorkerRecoveryGenerationClearsPriorStopAndIdle() {
    var state = VoiceRunState()
    state.observe(name: "recoveryStage", detail: "initialWarmup")
    state.observe(name: "voiceStage", detail: "outputA")
    state.observe(name: "voiceStage", detail: "monitoring")
    #expect(!state.recoveryDetail("Cancelled.").contains("Stage: outputA"))
    state.observe(name: "recoveryStop", detail: "succeeded")
    state.observe(name: "recoveryIdle", detail: "unavailable")
    state.observe(name: "recoveryStage", detail: "verificationWarmup")
    let detail = state.recoveryDetail("Cancelled.")
    #expect(detail.contains("verificationWarmup"))
    #expect(!detail.contains("Recovery stop:"))
    #expect(!detail.contains("Original route idle:"))
    state.observe(name: "recoveryIdle", detail: "confirmed")
    #expect(state.recoveryDetail("Cancelled.").contains("Fresh route idle: confirmed"))
    #expect(
        VoiceRunState.sanitizedRecoveryEvent(
            name: "recoveryRead", detail: "phase=monitor role=unknown selector=1 status=-2 secret") == nil)
    #expect(VoiceRunState.sanitizedRecoveryEvent(name: "recoveryPresence", detail: "private-name") == nil)
}

@Test func t40PhysicalWorkerRestoredReconnectDistinguishesOriginalIdleFromLocalStop() throws {
    let store = try physicalWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let measurement = physicalRestored()
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectRecovery: { _, _, event, _ in
            try event("incident", "cleanup: original routes unavailable")
            return measurement
        })
    #expect(code == RunOutcome.passed.exitCode)
    let result = try store.readResult()
    #expect(result.limitations.contains { $0.contains("Local streams stopped") })
    #expect(!result.limitations.contains { $0.contains("Cleanup failed") })
    let evidence = try RecoveryEvidence.read(store: store, result: result)
    let saved = try #require(evidence)
    #expect(saved.measurement.first?.recovered == false)
    #expect(saved.measurement.second?.recovered == true)
}

final class PhysicalWorkerPanel: RecoveryPrompts {
    let fixture: RecoveryRehearsalFixture
    let verification: Bool

    init(_ fixture: RecoveryRehearsalFixture, verification: Bool) {
        self.fixture = fixture
        self.verification = verification
    }

    func ready() -> Bool {
        if verification { fixture.rechecked = true }
        return true
    }
    func cancelled() -> Bool { false }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() {}
    func action(remainingSeconds: Int) throws { fixture.markActionStart() }
    func waiting() throws { fixture.waiting = true }
}

@Test func t40PhysicalWorkerStopBeforeSecondGeneration() throws {
    for expire in [false, true] {
        let store = try physicalWorkerStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
        var wall = store.request.deadline.addingTimeInterval(-10)
        var released = false
        var stoppedBeforeLaunch = false
        var secondStage = false
        let code = try Worker.execute(
            store: store, now: { wall }, monotonic: { 0 }, deadline: 100, sleep: { _ in },
            acquire: { { released = true } }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectRecovery: { _, scenario, event, cancelled in
                let deps = RecoveryTrial.Dependencies(
                    now: { fixture.clock }, pause: { fixture.advance($0) }, sample: fixture.sample,
                    panel: { PhysicalWorkerPanel(fixture, verification: $0) }, power: { fixture.power },
                    transport: fixture.transport, synthetic: true)
                return try RecoveryTrial.run(
                    scenario: scenario,
                    event: { name, detail in
                        try event(name, detail)
                        if stoppedBeforeLaunch && name == "voiceStage" { secondStage = true }
                        if name == "recoveryStage", detail == "verificationWarmup" {
                            stoppedBeforeLaunch = true
                            if expire {
                                wall = store.request.deadline
                            } else {
                                try Controller.cancel(directory: store.directory)
                            }
                        }
                    }, cancelled: cancelled, dependencies: deps)
            })
        #expect(code == (expire ? RunOutcome.timedOut : .cancelled).exitCode)
        #expect(stoppedBeforeLaunch)
        #expect(!secondStage)
        #expect(fixture.generations == 1)
        #expect(fixture.launchedIDs == [fixture.binding.deviceIDs])
        #expect(released)
    }
}

@Test func t40PhysicalWorkerRejectsSyntheticMeasurement() throws {
    let store = try physicalWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var released = false
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { { released = true } }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectRecovery: { _, scenario, _, _ in
                RecoveryMeasurement(scenario: scenario, synthetic: true)
            })
    }
    #expect(released)
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("recovery.json").path))
}

@Test func t40PhysicalWorkerCancellationAndWallDeadlineStopTrial() throws {
    for mode in 0...3 {
        let store = try physicalWorkerStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var wall = store.request.deadline.addingTimeInterval(-10)
        var releases = 0
        let code = try Worker.execute(
            store: store, now: { wall }, monotonic: { 0 }, deadline: 100, sleep: { _ in },
            acquire: { { releases += 1 } }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectRecovery: { _, scenario, event, cancelled in
                try event("incident", "route: interrupted")
                if mode == 0 { try Controller.cancel(directory: store.directory) }
                if mode == 1 || mode == 3 { wall = store.request.deadline }
                #expect(cancelled() == (mode != 2))
                if mode < 2 { throw IndependentCapture.Problem.cancelled }
                return RecoveryMeasurement(scenario: scenario, synthetic: false)
            })
        let expected: RunOutcome = mode == 0 ? .cancelled : (mode == 2 ? .pending : .timedOut)
        #expect(code == expected.exitCode)
        #expect(releases == 1)
        #expect((try store.readResult()).outcome == expected)
    }
}
