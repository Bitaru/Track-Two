import ConversationCore
import Foundation
import Testing

@testable import LabControl

private final class T40WorkerPrompts: VoicePrompts {
    let approved: Bool
    var readyCalls = 0
    var closeCount = 0

    init(approved: Bool) { self.approved = approved }
    func ready() -> Bool {
        readyCalls += 1
        return approved
    }
    func cancelled() -> Bool { false }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() { closeCount += 1 }
}

private final class T40SeenDevices {
    var values: [UInt32] = []
}

private func t40RestartWorker(
    store: RunStore, offset: UInt32, fixture: BridgeFixture, prompts: T40WorkerPrompts,
    seen: T40SeenDevices
) throws -> Int32 {
    try Worker.execute(
        store: store, now: Date.init, monotonic: fixture.now, deadline: 100,
        sleep: fixture.sleep, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: {
            voiceWorkerDevices().map {
                Endpoint(
                    uid: $0.uid, deviceID: $0.deviceID + offset, name: $0.name, transport: $0.transport,
                    inputChannels: $0.inputChannels, outputChannels: $0.outputChannels)
            }
        },
        collectVoice: { endpoints, _, duration, event, cancelled in
            seen.values.append(try #require(endpoints["aInput"]).deviceID)
            return try VoiceTrial.runBridge(
                duration: duration, prompts: prompts,
                event: { name, detail in
                    try event(name, detail)
                    if offset == 0 && name == "voiceStage" && detail == "outputB" {
                        try Controller.cancel(directory: store.directory)
                    }
                }, cancelled: cancelled,
                dependencies: .init(
                    now: fixture.now, sleep: fixture.sleep,
                    outputs: { event, cancelled, body in
                        try fixture.transport().runBridge(event: event, cancelled: cancelled, body: body)
                    }))
        })
}

@Test func t40VoiceRunCannotReplayAfterClaimOrCompletion() throws {
    for completed in [false, true] {
        let store = try voiceWorkerStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var leases = 0
        if completed {
            let code = try Worker.execute(
                store: store, now: Date.init, sleep: { _ in },
                acquire: {
                    leases += 1
                    return {}
                },
                collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.denied) })
            #expect(code == RunOutcome.pending.exitCode)
        } else {
            try Data().write(to: store.directory.appendingPathComponent("worker.claim"))
        }
        let heartbeat = store.directory.appendingPathComponent("heartbeat.json")
        let before = try? Data(contentsOf: heartbeat)
        #expect(throws: (any Error).self) {
            try Worker.execute(
                store: store, now: Date.init, sleep: { _ in },
                acquire: {
                    leases += 1
                    return {}
                }, collect: { Data() },
                collectPermission: { _, _, _ in
                    Issue.record("Replayed permission")
                    return PermissionSnapshot.map(.authorized)
                })
        }
        #expect(leases == (completed ? 1 : 0))
        #expect((try? Data(contentsOf: heartbeat)) == before)
    }
}

@Test func t40VoiceLinkedRestartResolvesFreshInventoryAndReadiness() throws {
    let parent = try voiceWorkerStore()
    defer { try? FileManager.default.removeItem(at: parent.directory) }
    let seen = T40SeenDevices()
    let parentFixture = BridgeFixture()
    let childFixture = BridgeFixture()
    let parentPrompts = T40WorkerPrompts(approved: true)
    let childPrompts = T40WorkerPrompts(approved: false)
    #expect(
        try t40RestartWorker(store: parent, offset: 0, fixture: parentFixture, prompts: parentPrompts, seen: seen)
            == RunOutcome.cancelled.exitCode)
    let child = try RunStore.create(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        command: "bridge", selectionJSON: voiceSelection, inventory: nil, build: Data(),
        durationSeconds: 5, resumingFrom: parent.directory)
    defer { try? FileManager.default.removeItem(at: child.directory) }
    #expect(
        try t40RestartWorker(store: child, offset: 100, fixture: childFixture, prompts: childPrompts, seen: seen)
            == RunOutcome.pending.exitCode)
    #expect(seen.values == [10, 110])
    #expect(parentPrompts.readyCalls > 0 && childPrompts.readyCalls > 0)
    #expect(parentPrompts.closeCount == 1 && childPrompts.closeCount == 1)
    #expect(!parentFixture.sessions.isEmpty)
    #expect(childFixture.sessions.isEmpty && childFixture.silent.sinks.isEmpty)
    #expect(child.request.resumedFrom?.runID == parent.request.runID)
}

@Test func t40VoiceWorkerStopsDuringStartupAndCleanup() throws {
    for stopping in [false, true] {
        let store = try voiceWorkerStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let fixture = BridgeFixture()
        let prompts = T40WorkerPrompts(approved: true)
        var releases = 0
        var stages: [String] = []
        var stops = 0
        let code = try Worker.execute(
            store: store, now: Date.init, monotonic: fixture.now, deadline: 100,
            sleep: fixture.sleep, acquire: { { releases += 1 } }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectVoice: { _, _, duration, event, cancelled in
                try VoiceTrial.runBridge(
                    duration: duration, prompts: prompts,
                    event: { name, detail in
                        if name == "voiceStage" { stages.append(detail) }
                        if name == "stopped" { stops += 1 }
                        let trigger = stopping ? name == "stopped" : name == "voiceStage" && detail == "outputB"
                        if trigger {
                            try Controller.cancel(directory: store.directory)
                            try Controller.cancel(directory: store.directory)
                        }
                        try event(name, detail)
                    }, cancelled: cancelled,
                    dependencies: .init(
                        now: fixture.now, sleep: fixture.sleep,
                        outputs: { event, cancelled, body in
                            try fixture.transport().runBridge(event: event, cancelled: cancelled, body: body)
                        }))
            })
        #expect(code == 130 && releases == 1 && prompts.closeCount == 1)
        #expect(
            stopping
                ? stages == ["inputB", "outputB", "inputA", "outputA", "routing"]
                : stages == ["inputB", "outputB"])
        #expect(stops == 1 && !fixture.sessions.isEmpty)
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
        #expect(stopping ? !fixture.silent.sinks.isEmpty : fixture.silent.sinks.isEmpty)
        #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        let detail = try store.readResult().limitations.joined()
        #expect(detail.contains("Cancelled") && detail.contains(stopping ? "routing" : "outputB"))
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("voice.json").path))
    }
}

@Test func t40VoicePriorHeartbeatBlocksClaim() throws {
    let store = try voiceWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let heartbeat = store.directory.appendingPathComponent("heartbeat.json")
    let prior = Data("prior".utf8)
    try prior.write(to: heartbeat)
    var leases = 0
    #expect(throws: (any Error).self) {
        try Worker.execute(
            store: store, now: Date.init, sleep: { _ in },
            acquire: {
                leases += 1
                return {}
            }, collect: { Data() })
    }
    #expect(leases == 0)
    #expect(try Data(contentsOf: heartbeat) == prior)
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("worker.claim").path))
}

@Test func t40VoiceDeadlineRetainsIncidentAndCleanupFailure() throws {
    let store = try voiceWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var clock: TimeInterval = 0
    var releases = 0
    let code = try Worker.execute(
        store: store, now: Date.init, monotonic: { clock }, deadline: 10,
        sleep: { clock += $0 }, acquire: { { releases += 1 } }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectVoice: { _, _, _, event, cancelled in
            try event("voiceStage", "inputB")
            try event("incident", "input")
            clock = 10
            #expect(cancelled())
            try event("stopped", "Stopped.")
            try event("stopped", "Stopped.")
            try event("incident", "cleanup")
            throw IndependentCapture.Problem.cancelled
        })
    #expect(code == RunOutcome.timedOut.exitCode)
    #expect(releases == 1)
    let detail = try store.readResult().limitations.joined()
    #expect(detail.contains("inputB"))
    #expect(detail.contains("input"))
    #expect(detail.contains("Cleanup failed"))
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("voice.json").path))
}
