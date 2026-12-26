import Foundation
import Testing
@testable import LabControl

@Test func t60TrackTwoQuitWinsBeforeAndAfterRequestCreation() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let early = TrackTwoCancellation()
    early.cancel()
    #expect(throws: CancellationError.self) { try early.arm(directory: directory) }
    let store = try RunStore.create(directory: directory, command: "permission", selectionJSON: nil,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    let running = TrackTwoCancellation()
    try running.arm(directory: directory)
    running.cancel()
    running.cancel()
    let data = try Data(contentsOf: directory.appendingPathComponent("cancel.json"))
    let token = try JSONDecoder().decode(Cancellation.self, from: data)
    #expect(token.runID == store.request.runID && token.token == store.request.token)
}

@Test func t62PrivateRunCleanupPreservesOwnershipAndLiveWorkers() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }

    func create(_ name: String) throws -> URL {
        let directory = root.appendingPathComponent(name)
        _ = try RunStore.create(directory: directory, command: "bluetooth-authorize",
                                selectionJSON: nil, inventory: nil, build: Data("build".utf8),
                                durationSeconds: 1)
        return directory
    }

    let completed = try create("completed")
    let attributes = try FileManager.default.attributesOfItem(atPath: completed.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    let cancellation = TrackTwoCancellation()
    try cancellation.arm(directory: completed)
    cancellation.launching()
    cancellation.admitted { true }
    cancellation.cleanup()
    let next = try create("next")
    try cancellation.arm(directory: next)
    #expect(!FileManager.default.fileExists(atPath: completed.path))
    #expect(FileManager.default.fileExists(atPath: next.path))
    cancellation.launching()
    cancellation.admitted { false }
    cancellation.cleanup()
    #expect(FileManager.default.fileExists(atPath: next.path))

    let unknown = try create("unknown")
    try cancellation.arm(directory: unknown)
    cancellation.launching()
    cancellation.cleanup()
    #expect(FileManager.default.fileExists(atPath: unknown.path))

    let replaced = try create("replaced")
    try cancellation.arm(directory: replaced)
    try FileManager.default.moveItem(at: replaced, to: root.appendingPathComponent("original"))
    try FileManager.default.createDirectory(at: replaced, withIntermediateDirectories: false)
    cancellation.cleanup()
    #expect(FileManager.default.fileExists(atPath: replaced.path))
}

@Test func t62PrivateWorkerRejectsRedirectedAndPublicFiles() throws {
    let directory = TrackTwoRunDirectory.newURL()
    let files = FileManager.default
    let store = try RunStore.create(directory: directory, command: "bluetooth-authorize",
                                    selectionJSON: nil, inventory: nil, build: Data("build".utf8),
                                    durationSeconds: 1)
    defer { try? files.removeItem(at: directory) }
    try TrackTwoRunDirectory.validateWorkerInput(store.directory)
    let request = directory.appendingPathComponent("request.json")
    try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: request.path)
    #expect(throws: RunContractError.invalidPath) { try TrackTwoRunDirectory.validateWorkerInput(directory) }
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: request.path)
    let log = directory.appendingPathComponent("events.jsonl")
    try files.removeItem(at: log)
    try files.createSymbolicLink(at: log, withDestinationURL: request)
    #expect(throws: RunContractError.invalidPath) { try TrackTwoRunDirectory.validateWorkerInput(directory) }
    try files.removeItem(at: log)
    try files.linkItem(at: request, to: log)
    #expect(throws: RunContractError.invalidPath) { try TrackTwoRunDirectory.validateWorkerInput(directory) }
}

@Test func t62PrivateRunCleanupAfterEarlyCancellation() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    _ = try RunStore.create(directory: directory, command: "bluetooth-authorize", selectionJSON: nil,
                            inventory: nil, build: Data("build".utf8), durationSeconds: 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cancellation = TrackTwoCancellation()
    cancellation.cancel()
    #expect(throws: CancellationError.self) { try cancellation.arm(directory: directory) }
    cancellation.cleanup()
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@Test func t60TrackTwoReturnClassifiesConfirmedAndUnconfirmedShutdown() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try RunStore.create(directory: directory, command: "permission", selectionJSON: nil,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    func returned(_ outcome: RunOutcome, _ reason: String, _ exit: TrackTwoSession.Exit?,
                  started: Bool = true, complete: Bool = true) -> TrackTwoReturn {
        let result = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                               complete: complete, outcome: outcome, limitations: [reason])
        let receipt = TrackTwoReceipt(runID: result.runID, started: started, exit: exit)
        return TrackTwoReturn(result: result, receipt: receipt)
    }
    let sleeping = returned(.cancelled, "Cancelled", .sleep)
    #expect(sleeping.mode == .resume && !sleeping.notice)
    let normal = returned(.passed, "Finished", nil)
    #expect(normal.mode == .stopped && !normal.notice)
    let lost = returned(.failed, ListeningSelection.Feedback.reconnect, nil)
    #expect(lost.mode == .interrupted && lost.notice)
    let blocked = returned(.pending, ListeningSelection.Feedback.bluetoothPermission, nil, started: false)
    #expect(!blocked.notice && blocked.mode == .blocked)
    #expect(blocked.message == ListeningSelection.Feedback.bluetoothPermission)
    let active = returned(.pending, ListeningSelection.Feedback.bluetoothPermission, nil)
    #expect(active.mode == .interrupted && active.notice)
    let ownership = ListeningOperation.failure(ListeningArbitration.Problem.ownership)
    let ownershipReturn = returned(ownership.0, ownership.1, nil, started: false)
    #expect(ownershipReturn.mode == .blocked && !ownershipReturn.notice)
    #expect(ownershipReturn.message.contains("Control Center > Sound"))

    let incomplete = returned(.cancelled, "Cancelled", .stop, complete: false)
    #expect(incomplete.mode == .uncertain && incomplete.notice)
    let unsafe = returned(.error, Controller.listenReleaseFailure, .stop)
    #expect(unsafe.mode == .uncertain && unsafe.notice)
    let idle = returned(.timedOut, ListeningSelection.Feedback.startTimeout, nil, started: false)
    #expect(idle.mode == .retry && !idle.notice)
    #expect(idle.message == ListeningSelection.Feedback.startTimeoutRecovery)
}

@Test func t62UnsafeWorkerResultsRequireAttentionAndNeverReopen() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = Data("""
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)
    let store = try RunStore.create(directory: directory, command: "listen", selectionJSON: selection,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 30)
    for outcome in [RunOutcome.cancelled, .timedOut, .error] {
        let missing = Controller.missingResult(store: store, outcome: outcome)
        let status = TrackTwoReturn(result: missing, receipt: nil)
        #expect(missing.outcome == .error)
        #expect(status.mode == .uncertain && status.notice)
        #expect(status.message == Controller.listenReleaseFailure)
    }
    let ownership = ListeningOperation.failure(ListeningArbitration.Problem.ownership)
    let unsafe = ListeningOperation.failure(ListeningArbitration.Problem.unsafe)
    for (outcome, limitation, expectedMessage) in [
        (ownership.0, ListeningSelection.Feedback.releaseWarning, ListeningSelection.Feedback.releaseRecovery),
        (unsafe.0, unsafe.1, ListeningSelection.Feedback.unsafe),
        (ownership.0, Controller.listenReleaseFailure, Controller.listenReleaseFailure)
    ] {
        let result = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                               complete: true, outcome: outcome, limitations: [ownership.1, limitation])
        let classified = Controller.classifiedResult(result, store: store, stopOutcome: nil,
                                                     deadlineExpired: false)
        let receipt = TrackTwoReceipt(runID: result.runID, started: false, exit: nil)
        let status = TrackTwoReturn(result: classified, receipt: receipt)
        #expect(status.mode == .uncertain && status.notice)
        #expect(status.message == expectedMessage && status.message != ownership.1)
    }
    for outcome in [RunOutcome.passed, .cancelled, .failed] {
        let result = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                               complete: true, outcome: outcome,
                               limitations: [ListeningSelection.Feedback.startTimeout,
                                             ListeningSelection.Feedback.releaseWarning])
        let classified = Controller.classifiedResult(result, store: store, stopOutcome: .timedOut,
                                                     deadlineExpired: true)
        let receipt = TrackTwoReceipt(runID: result.runID, started: true, exit: .stop)
        let status = TrackTwoReturn(result: classified, receipt: receipt)
        #expect(classified.outcome == (outcome == .failed ? .failed : .error))
        #expect(status.mode == .uncertain && status.notice)
        #expect(status.message == ListeningSelection.Feedback.releaseRecovery)
    }
}

@Test func t62InterruptionAndPermissionLossRequireExplicitRestart() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = Data("""
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)
    let store = try RunStore.create(directory: directory, command: "listen", selectionJSON: selection,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 30)
    struct Case {
        let outcome: RunOutcome
        let reason: String
        let exit: TrackTwoSession.Exit?
        let expected: TrackTwoHome.Mode
        let notice: Bool
    }
    let route = ListeningOperation.preflightFailure(issue: .route, recovered: true)
    let unconfirmed = ListeningOperation.preflightFailure(issue: .route, recovered: false)
    let cases: [Case] = [
        .init(outcome: route.0, reason: route.1, exit: nil, expected: .interrupted, notice: true),
        .init(outcome: unconfirmed.0, reason: unconfirmed.1, exit: nil, expected: .uncertain, notice: true),
        .init(outcome: .failed, reason: ListeningSelection.Feedback.reconnect,
              exit: nil, expected: .interrupted, notice: true),
        .init(outcome: .pending, reason: ListeningSelection.Feedback.audioPermission,
              exit: nil, expected: .interrupted, notice: true),
        .init(outcome: .cancelled, reason: "Cancelled", exit: .permissionLost, expected: .interrupted, notice: true),
        .init(outcome: .cancelled, reason: "Cancelled", exit: .stop, expected: .stopped, notice: false)
    ]
    for scenario in cases {
        let result = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                               complete: true, outcome: scenario.outcome, limitations: [scenario.reason])
        let receipt = TrackTwoReceipt(runID: result.runID, started: true, exit: scenario.exit)
        let status = TrackTwoReturn(result: result, receipt: receipt)
        #expect(status.mode == scenario.expected && status.notice == scenario.notice)
        if scenario.exit == .permissionLost {
            #expect(status.message == ListeningSelection.Feedback.microphonePermission)
        }
        if scenario.reason == route.1 {
            #expect(status.message.contains("playback paused") && status.message.contains("sharing starts"))
        } else if scenario.reason == unconfirmed.1 {
            #expect(status.message == ListeningSelection.Feedback.releaseRecovery)
        }
    }
}

#if TRACK_TWO_UPDATES
@Test @MainActor func t62UpdatesNeverInterruptWorkerOrUnconfirmedRelease() {
    typealias Access = TrackTwoUpdates.Access
    let ready = Access(mode: .idle, opening: false, hasWorker: false, quitting: false)
    let listening = Access(mode: .idle, opening: false, hasWorker: true, quitting: false)
    let released = Access(mode: .stopped, opening: false, hasWorker: false, quitting: false)
    #expect(ready.permits(background: false))
    #expect(listening.permits(background: true))
    #expect(!listening.permits(background: false))
    #expect(released.permits(background: false))
    for blocked in [
        Access(mode: .idle, opening: true, hasWorker: false, quitting: false),
        Access(mode: .idle, opening: false, hasWorker: true, quitting: true),
        Access(mode: .uncertain, opening: false, hasWorker: false, quitting: false)
    ] {
        #expect(!blocked.permits(background: true))
        #expect(!blocked.permits(background: false))
    }
}
#endif

@Test func t61StaleReceiptCannotEstablishActiveSessionOrRelease() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try RunStore.create(directory: directory, command: "permission", selectionJSON: nil,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    let result = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                           complete: true, outcome: .pending, limitations: [ListeningSelection.Feedback.reconnect])
    let stale = TrackTwoReceipt(runID: "previous-session", started: true, exit: .stop)
    let status = TrackTwoReturn(result: result, receipt: stale)
    #expect(status.mode == .blocked && !status.notice)
}
