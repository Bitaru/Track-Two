import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func t40SplitMeasurement(_ finding: RecoveryMeasurement.Finding) -> RecoveryMeasurement {
    var value = physicalRestored(.sleepWake)
    value.defaultsBeforeSleep = .init(microphone: .pairA, playback: .pairA, alerts: .pairB)
    value.defaultsAfterWake = .init(microphone: .pairB, playback: .pairB, alerts: .builtIn)
    value.finding = finding
    if finding != .unavailable {
        value.wakePolicy = .splitAlerts
    } else {
        value.returnSeconds = nil
        value.afterIDs = []
        value.afterIdle = nil
    }
    if finding != .restored {
        value.second = nil
        value.verifiedReady = false
    }
    return value
}

private func t40AssertSplitEvidence(
    _ saved: RecoveryMeasurement, measurement: RecoveryMeasurement, finding: RecoveryMeasurement.Finding
) throws {
    try RecoveryEvidence.validate(saved)
    #expect(saved.beforeIDs == [2, 3, 4, 5])
    #expect(saved.afterIDs == (finding == .unavailable ? [] : [2, 3, 4, 5]))
    #expect((saved.returnSeconds != nil) == (finding != .unavailable))
    #expect((saved.afterIdle != nil) == (finding != .unavailable))
    #expect(saved.verifiedReady == (finding == .restored))
    #expect((saved.second != nil) == (finding == .restored))
    #expect(saved.defaultsBeforeSleep == measurement.defaultsBeforeSleep)
    #expect(saved.defaultsAfterWake == measurement.defaultsAfterWake)
    #expect(saved.wakePolicy == measurement.wakePolicy)
}

@Test func t40SplitWorkerSavesAndRendersRoleEvidence() throws {
    for finding in [RecoveryMeasurement.Finding.restored, .recheckDeclined, .unavailable] {
        let store = try physicalWorkerStore(.sleepWake)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let measurement = t40SplitMeasurement(finding)
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: voiceWorkerDevices,
            collectRecovery: { _, _, event, _ in
                try event("recoveryPresence", "idle")
                try event("recoveryDefaults", "changed")
                try event("recoveryDefaults", "acceptedSplitAlerts:secret-device")
                try event("recoveryDefaults", "acceptedSplitAlerts\nsecret-device")
                if finding != .unavailable { try event("recoveryDefaults", "acceptedSplitAlerts") }
                if finding == .recheckDeclined { try event("recoveryStage", "recheckDeclined") }
                return measurement
            })
        #expect(code == measurement.outcome.exitCode)
        let result = try store.readResult()
        let evidence = try RecoveryEvidence.read(store: store, result: result)
        let saved = try #require(evidence)
        try t40AssertSplitEvidence(saved.measurement, measurement: measurement, finding: finding)
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        #expect(markdown.contains("Defaults before sleep: microphone a; playback a; alerts b."))
        #expect(markdown.contains("Defaults after wake: microphone b; playback b; alerts builtIn."))
        #expect(markdown.contains("Wake defaults policy:") == (finding != .unavailable))
        let jsonData = try ReportRenderer.json(directory: store.directory)
        let json = try #require(String(data: jsonData, encoding: .utf8))
        #expect(json.contains("defaultsBeforeSleep") && json.contains("defaultsAfterWake"))
        #expect(json.contains("splitAlerts") == (finding != .unavailable))
        let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
        #expect(!events.contains("secret-device") && !markdown.contains("secret-device"))
        #expect(!json.contains("secret-device"))
        #expect(events.contains("acceptedSplitAlerts") == (finding != .unavailable))
        if finding == .unavailable {
            #expect(result.limitations.contains {
                $0.contains("returned to idle, but the system defaults did not match")
            })
        }
        if finding == .recheckDeclined {
            #expect(result.limitations.contains { $0.contains("Fresh readiness was not confirmed") })
        }
    }
}

@Test func t40SplitEventAdmissionIsExactAndKeepsBlockedState() {
    var state = VoiceRunState()
    #expect(state.admitRecoveryEvent(name: "recoveryPresence", detail: "idle") == "idle")
    #expect(state.admitRecoveryEvent(name: "recoveryDefaults", detail: "changed") == "changed")
    #expect(state.recoveryBlockedByDefaults)
    for invalid in ["", "acceptedSplitAlerts ", "acceptedsplitalerts", "acceptedSplitAlerts:secret-device"] {
        #expect(state.admitRecoveryEvent(name: "recoveryDefaults", detail: invalid) == nil)
        #expect(state.recoveryBlockedByDefaults)
    }
    #expect(state.admitRecoveryEvent(name: "recoveryDefaults", detail: "acceptedSplitAlerts") == "acceptedSplitAlerts")
    #expect(!state.recoveryBlockedByDefaults)
    #expect(state.admitRecoveryEvent(name: "recoveryPresence", detail: "busy") == "busy")
    #expect(state.admitRecoveryEvent(name: "recoveryDefaults", detail: "unavailable") == "unavailable")
    #expect(!state.recoveryBlockedByDefaults)
}

@Test func t40SplitHistoricalEvidenceOmitsOptionalRoles() throws {
    let store = try physicalWorkerStore(.sleepWake)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectRecovery: { _, _, _, _ in physicalRestored(.sleepWake) })
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    let jsonData = try ReportRenderer.json(directory: store.directory)
    let json = try #require(String(data: jsonData, encoding: .utf8))
    #expect(!markdown.contains("Defaults before sleep:") && !markdown.contains("Wake defaults policy:"))
    #expect(!json.contains("defaultsBeforeSleep") && !json.contains("wakePolicy"))
}
