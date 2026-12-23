import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func t40WakeAlertWorkerPersistsSeparateFailures() throws {
    let store = try physicalWorkerStore(.sleepWake)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectRecovery: { _, _, event, _ in
            try event("recoveryStage", "initialWarmup")
            try event("routeProfileB", "media")
            try event("routeProfileB", "voice")
            try event("incident", "cleanup: secret-device")
            try event("cleanupRouteFailure", "alerts=read selector=42 status=-7")
            try event("recoveryDefaults", "acceptedSplitAlerts")
            try event("recoveryStage", "verificationWarmup")
            try event("incident", "route: secret-device")
            try event("routeFailure", "microphone=changed playback=missing alerts=changed")
            try event("cleanupRouteFailure", "alerts=unverified")
            try event("routeFailure", "alerts=identity uid=secret-device")
            throw SilentSinkError(operation: "secret-device", status: -13, stopStatus: nil)
        })
    #expect(code == RunOutcome.error.exitCode)
    let result = try store.readResult()
    let detail = result.limitations.joined(separator: " ")
    #expect(detail.contains("Original incident: cleanup."))
    #expect(detail.contains("Original B profile: media to voice."))
    #expect(!detail.contains("Fresh B profile:"))
    #expect(detail.contains("Fresh incident: route."))
    #expect(detail.contains("Fresh route failure: microphone=changed playback=missing alerts=changed."))
    #expect(detail.contains("Original cleanup route failure: alerts=read selector=42 status=-7."))
    #expect(detail.contains("Fresh cleanup route failure: alerts=unverified."))
    let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    let json = try #require(String(data: ReportRenderer.json(directory: store.directory), encoding: .utf8))
    for text in [detail, events, markdown, json] {
        #expect(!text.contains("secret-device"))
        #expect(!text.contains("uid="))
    }
}

@Test func t40WakeAlertWorkerKeepsPrimaryAndCleanupReadsDistinct() throws {
    let store = try physicalWorkerStore(.sleepWake)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectRecovery: { _, _, event, _ in
            try event("recoveryDefaults", "acceptedSplitAlerts")
            try event("recoveryStage", "verificationWarmup")
            try event("routeFailure", "alerts=read selector=42 status=-7")
            try event("cleanupRouteFailure", "alerts=read selector=43 status=-8")
            throw SilentSinkError(operation: "secret-device", status: -13, stopStatus: nil)
        })
    let result = try store.readResult()
    let detail = result.limitations.joined(separator: " ")
    #expect(detail.contains("Fresh route failure: alerts=read selector=42 status=-7."))
    #expect(detail.contains("Fresh cleanup route failure: alerts=read selector=43 status=-8."))
    #expect(!detail.contains("secret-device"))
}

@Test func t40WakeAlertWorkerPersistsAlignmentAndFrozenRoles() throws {
    let store = try physicalWorkerStore(.sleepWake)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var measurement = physicalRestored(.sleepWake)
    measurement.defaultsBeforeSleep = .init(microphone: .pairA, playback: .pairA, alerts: .pairB)
    measurement.defaultsAfterWake = .init(microphone: .pairB, playback: .pairB, alerts: .builtIn)
    measurement.wakePolicy = .splitAlerts
    let code = try Worker.execute(
        store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: voiceWorkerDevices,
        collectRecovery: { _, _, event, _ in
            try event("recoveryDefaults", "acceptedSplitAlerts")
            try event("recoveryStage", "verificationWarmup")
            try event("startupDefaults", "builtInAligned")
            return measurement
        })
    #expect(code == RunOutcome.passed.exitCode)
    let result = try store.readResult()
    #expect(result.limitations.contains { $0.contains("Fresh startup defaults: builtInAligned.") })
    let evidence = try RecoveryEvidence.read(store: store, result: result)
    let saved = try #require(evidence)
    #expect(saved.measurement.defaultsBeforeSleep == measurement.defaultsBeforeSleep)
    #expect(saved.measurement.defaultsAfterWake == measurement.defaultsAfterWake)
    #expect(saved.measurement.wakePolicy == .splitAlerts)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("Fresh startup defaults: builtInAligned."))
    #expect(markdown.contains("Defaults after wake: microphone b; playback b; alerts builtIn."))
    let replay = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown == replay)
    let json = try ReportRenderer.json(directory: store.directory)
    let jsonReplay = try ReportRenderer.json(directory: store.directory)
    #expect(json == jsonReplay)
    let jsonText = try #require(String(data: json, encoding: .utf8))
    #expect(jsonText.contains("Fresh startup defaults: builtInAligned."))
}
