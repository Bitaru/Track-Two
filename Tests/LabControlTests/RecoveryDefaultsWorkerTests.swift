import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func t40WorkerStagedDefaultsPreserveTerminalReasonAndPrivacy() throws {
    for mode in 0...2 {
        let store = try physicalWorkerStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
        fixture.stagedReconnect = true
        let inventory = RecoveryInventoryRehearsal(fixture: fixture)
        fixture.inventoryRoutes = try inventory.routes()
        var wall = store.request.deadline.addingTimeInterval(-10)
        var sawChanged = false
        var stopped = false
        var observed: [String] = []
        let code = try Worker.execute(
            store: store, now: { wall }, monotonic: { 0 }, deadline: 100, sleep: { _ in },
            acquire: { {} }, collect: { Data() },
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
                        observed.append("\(name):\(detail)")
                        try event(name, detail)
                        if name == "recoveryDefaults", detail == "changed" { sawChanged = true }
                        let terminal = mode == 2 ? sawChanged && detail == "accepted" : detail == "changed"
                        if name == "recoveryDefaults", terminal, !stopped {
                            stopped = true
                            try event("recoveryDefaults", "changed secret-device")
                            try event("recoveryDefaults", "unavailable:10")
                            if mode == 1 {
                                wall = store.request.deadline
                            } else {
                                try Controller.cancel(directory: store.directory)
                            }
                        }
                    }, cancelled: cancelled, dependencies: deps)
            })
        let expected: RunOutcome = mode == 1 ? .timedOut : .cancelled
        #expect(code == expected.exitCode && stopped)
        #expect(fixture.generations == 1 && fixture.launchedIDs == [fixture.binding.deviceIDs])
        #expect(fixture.lossDefaultReads == 0 && fixture.waiting)
        try checkDefaultsWorkerEvidence(store: store, observed: observed, expected: expected, stable: mode == 2)
    }
}

private func checkDefaultsWorkerEvidence(
    store: RunStore, observed: [String], expected: RunOutcome, stable: Bool
) throws {
    let reads = observed.filter { $0.hasPrefix("recoveryRead:phase=loss role=aInput ") }
    #expect(reads.count == 7)
    let unavailable = try #require(observed.firstIndex(of: "recoveryDefaults:unavailable"))
    let changed = try #require(observed.firstIndex(of: "recoveryDefaults:changed"))
    let lastRead = try #require(observed.lastIndex { $0.hasPrefix("recoveryRead:phase=loss role=aInput ") })
    let lost = try #require(observed.firstIndex(of: "recoveryStage:lostA"))
    let waiting = try #require(observed.firstIndex(of: "recoveryStage:waitingForIdle"))
    #expect(lastRead < lost && lost < waiting && waiting < unavailable && unavailable < changed)
    let reason = stable ? "accepted" : "changed"
    let result = try store.readResult()
    #expect(result.outcome == expected)
    #expect(result.limitations.contains { $0.contains("Recovery defaults: \(reason).") })
    if stable {
        #expect(result.limitations.contains { $0.contains("Recovery presence: idle.") })
        #expect(!result.limitations.contains { $0.contains("Recovery read:") })
        #expect(!result.limitations.contains { $0.contains("Recovery defaults: changed.") })
    }
    let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    #expect(events.contains("\"recoveryDefaults\"") && events.contains("unavailable") && events.contains("changed"))
    for format in ["json", "markdown"] {
        let report = try ReportRenderer.render(directory: store.directory, format: format)
        let replay = try ReportRenderer.render(directory: store.directory, format: format)
        #expect(report.data == replay.data)
        let text = try #require(String(data: report.data, encoding: .utf8))
        #expect(text.contains("Recovery defaults: \(reason)."))
        for secret in ["secret-device", "unavailable:10", store.request.token] {
            #expect(!text.contains(secret) && !events.contains(secret))
        }
    }
}

@Test func t40PhysicalWorkerIdleBlockedByDefaults() throws {
    let store = try physicalWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.stagedReconnect = true
    fixture.stagedFailure = "returnChanged"
    fixture.inventoryRoutes = try RecoveryInventoryRehearsal(fixture: fixture).routes()
    var changed = false
    var stopped = false
    let code = try Worker.execute(
        store: store, now: Date.init, monotonic: { 0 }, deadline: 100, sleep: { _ in },
        acquire: { {} }, collect: { Data() },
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
                    if name == "recoveryDefaults", detail == "changed" { changed = true }
                    if name == "recoveryPresence", detail == "idle", changed, !stopped {
                        stopped = true
                        try Controller.cancel(directory: store.directory)
                    }
                }, cancelled: cancelled, dependencies: deps)
        })
    #expect(code == RunOutcome.cancelled.exitCode && stopped)
    #expect(fixture.generations == 1)
    let result = try store.readResult()
    #expect(result.limitations.contains { $0.contains("Recovery presence: idle.") })
    #expect(result.limitations.contains { $0.contains("Recovery defaults: changed.") })
    #expect(!result.limitations.contains { $0.contains("Recovery read:") })
    for format in ["json", "markdown"] {
        let report = try ReportRenderer.render(directory: store.directory, format: format)
        let replay = try ReportRenderer.render(directory: store.directory, format: format)
        #expect(report.data == replay.data)
        let text = try #require(String(data: report.data, encoding: .utf8))
        #expect(text.contains("Recovery presence: idle."))
        #expect(text.contains("Recovery defaults: changed."))
        #expect(!text.contains(store.request.token))
    }
}

@Test func t40WorkerRejectsCompletedStagedSyntheticRecovery() throws {
    let store = try physicalWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.stagedReconnect = true
    let inventory = RecoveryInventoryRehearsal(fixture: fixture)
    fixture.inventoryRoutes = try inventory.routes()
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectRecovery: { _, scenario, event, cancelled in
                let deps = RecoveryTrial.Dependencies(
                    now: { fixture.clock }, pause: { fixture.advance($0) }, sample: fixture.sample,
                    panel: { PhysicalWorkerPanel(fixture, verification: $0) }, power: { fixture.power },
                    transport: fixture.transport, synthetic: true)
                return try RecoveryTrial.run(
                    scenario: scenario, event: event, cancelled: cancelled, dependencies: deps)
            })
    }
    #expect(fixture.generations == 2)
    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("recovery.json").path))
}

@Test func t40PhysicalWorkerDefaultAllowlistRejectsIdentifiers() {
    for value in ["partial", "missingA", "missingOther", "busy", "idle", "unreadable"] {
        #expect(VoiceRunState.sanitizedRecoveryEvent(name: "recoveryPresence", detail: value) == value)
    }
    for value in ["changed", "unavailable", "accepted", "acceptedAtoB"] {
        #expect(VoiceRunState.sanitizedRecoveryEvent(name: "recoveryDefaults", detail: value) == value)
    }
    for value in [
        "changed:10", "changed secret-device", "unavailable:10", "unknown", "",
        "acceptedAtoB:10", "acceptedAtoB secret-device", "acceptedaToB", " acceptedAtoB"
    ] {
        #expect(VoiceRunState.sanitizedRecoveryEvent(name: "recoveryDefaults", detail: value) == nil)
        #expect(VoiceRunState.sanitizedRecoveryEvent(name: "recoveryPresence", detail: value) == nil)
    }
    #expect(VoiceRunState.sanitizedRecoveryEvent(name: "recoveryPresence", detail: "defaultsChanged") == nil)
}

@Test func t40PhysicalWorkerIdleBlockedDefaultsAndResolution() {
    var state = VoiceRunState()
    state.observe(name: "recoveryRead", detail: "phase=return role=aOutput selector=1 status=-1")
    state.observe(name: "recoveryPresence", detail: "unreadable")
    state.observe(name: "recoveryPresence", detail: "idle")
    state.observe(name: "recoveryDefaults", detail: "changed")
    #expect(state.recoveryBlockedByDefaults)
    let blocked = state.recoveryDetail("Stopped.")
    #expect(blocked.contains("Recovery presence: idle."))
    #expect(blocked.contains("Recovery defaults: changed."))
    #expect(!blocked.contains("Recovery read:"))
    state.observe(name: "recoveryDefaults", detail: "accepted")
    #expect(!state.recoveryBlockedByDefaults)
    let resolved = state.recoveryDetail("Stopped.")
    #expect(resolved.contains("Recovery defaults: accepted."))
    #expect(!resolved.contains("Recovery defaults: changed."))
}
