import Foundation
import Testing
@testable import LabControl

@Test func t61DirectLaunchRequiresVisibleIdleValidPair() {
    #expect(TrackTwoLaunchPolicy.openDirectly(mode: .idle, visible: true, valid: true))
    #expect(!TrackTwoLaunchPolicy.openDirectly(mode: .idle, visible: false, valid: true))
    #expect(!TrackTwoLaunchPolicy.openDirectly(mode: .idle, visible: true, valid: false))
    #expect(!TrackTwoLaunchPolicy.openDirectly(mode: .blocked, visible: true, valid: true))
    #expect(!TrackTwoLaunchPolicy.openDirectly(mode: .retry, visible: true, valid: true))
    #expect(!TrackTwoLaunchPolicy.openDirectly(mode: .uncertain, visible: true, valid: true))
}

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

@Test func t60TrackTwoReturnRespectsDismissalAndUnconfirmedShutdown() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try RunStore.create(directory: directory, command: "permission", selectionJSON: nil,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    func returned(_ outcome: RunOutcome, _ reason: String, _ exit: TrackTwoSession.Exit?,
                  visible: Bool = false, started: Bool = true) -> TrackTwoReturn {
        let result = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                               complete: true, outcome: outcome, limitations: [reason])
        let receipt = TrackTwoReceipt(runID: result.runID, visible: visible, started: started, exit: exit)
        return TrackTwoReturn(result: result, receipt: receipt)
    }
    let sleeping = returned(.cancelled, "Cancelled", .sleep, visible: true)
    #expect(sleeping.mode == .resume && !sleeping.present && !sleeping.notice)
    let normal = returned(.passed, "Finished", nil)
    #expect(normal.mode == .stopped && !normal.notice && !normal.present)
    let lost = returned(.failed, ListeningSelection.Feedback.reconnect, nil)
    #expect(lost.mode == .interrupted && !lost.present && lost.notice)
    let quit = returned(.cancelled, "Cancelled", .quit)
    #expect(quit.exit == .quit && !quit.notice)
    #expect(returned(.cancelled, "Cancelled", .updates, started: false).exit == .updates)
    #expect(returned(.cancelled, "Cancelled", .updates, started: true).exit == nil)
    #expect(returned(.cancelled, Controller.listenReleaseFailure, .updates, started: false).exit == nil)
    #expect(returned(.error, "Missing worker", .updates, started: false).exit == nil)
    let blocked = returned(.pending, ListeningSelection.Feedback.bluetoothPermission, nil,
                           visible: true, started: false)
    #expect(blocked.present && !blocked.notice && blocked.mode == .blocked)
    let active = returned(.pending, ListeningSelection.Feedback.bluetoothPermission, nil, started: true)
    #expect(active.mode == .interrupted && active.notice)
    #expect(blocked.message == ListeningSelection.Feedback.bluetoothPermission)
    let ownership = ListeningOperation.failure(ListeningArbitration.Problem.ownership)
    let ownershipReturn = returned(ownership.0, ownership.1, nil, visible: true, started: false)
    #expect(ownership.0 == .pending)
    #expect(ownershipReturn.mode == .blocked && ownershipReturn.present && !ownershipReturn.notice)
    #expect(ListeningSelection.Feedback.approved.contains(ownershipReturn.message))
    #expect(ownershipReturn.message != ListeningSelection.Feedback.reconnect)
    #expect(ownershipReturn.message.contains("Pause playback"))
    #expect(ownershipReturn.message.contains("other devices"))
    #expect(ownershipReturn.message.contains("Control Center"))
    #expect(ownershipReturn.message.contains("select one pair"))
    #expect(!TrackTwoLaunchPolicy.openDirectly(mode: ownershipReturn.mode, visible: true, valid: true))

    let unsafe = returned(.error, Controller.listenReleaseFailure, .changePair)
    #expect(unsafe.mode == .uncertain && unsafe.exit == nil && unsafe.notice)
    let idle = returned(.timedOut, ListeningSelection.Feedback.startTimeout, nil, visible: true, started: false)
    #expect(idle.mode == .retry && idle.present && !idle.notice)
    #expect(idle.message == ListeningSelection.Feedback.startTimeoutRecovery)
    let hidden = returned(.timedOut, ListeningSelection.Feedback.startTimeout, nil, started: false)
    #expect(!hidden.present && !hidden.notice)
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
        #expect(status.mode == .uncertain && status.notice && !status.present && status.exit == nil)
        #expect(status.message == Controller.listenReleaseFailure)
        #expect(!TrackTwoLaunchPolicy.openDirectly(mode: status.mode, visible: true, valid: true))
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
        let receipt = TrackTwoReceipt(runID: result.runID, visible: true, started: false, exit: nil)
        let status = TrackTwoReturn(result: classified, receipt: receipt)
        #expect(status.mode == .uncertain && status.present && status.notice && status.exit == nil)
        #expect(status.message == expectedMessage && status.message != ownership.1)
        #expect(!TrackTwoLaunchPolicy.openDirectly(mode: status.mode, visible: true, valid: true))
    }
    for outcome in [RunOutcome.passed, .cancelled, .failed] {
        let result = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                               complete: true, outcome: outcome,
                               limitations: [ListeningSelection.Feedback.startTimeout,
                                             ListeningSelection.Feedback.releaseWarning])
        let classified = Controller.classifiedResult(result, store: store, stopOutcome: .timedOut,
                                                     deadlineExpired: true)
        let receipt = TrackTwoReceipt(runID: result.runID, visible: false, started: true, exit: .stop)
        let status = TrackTwoReturn(result: classified, receipt: receipt)
        #expect(classified.outcome == (outcome == .failed ? .failed : .error))
        #expect(status.mode == .uncertain && status.notice && !status.present && status.exit == nil)
        #expect(status.message == ListeningSelection.Feedback.releaseRecovery)
        #expect(!TrackTwoLaunchPolicy.openDirectly(mode: status.mode, visible: true, valid: true))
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
        let receipt = TrackTwoReceipt(runID: result.runID, visible: false, started: true, exit: scenario.exit)
        let status = TrackTwoReturn(result: result, receipt: receipt)
        #expect(status.mode == scenario.expected && status.notice == scenario.notice && !status.present)
        #expect(!TrackTwoLaunchPolicy.openDirectly(mode: status.mode, visible: true, valid: true))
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

@Test func t61HandoffRequiresCleanUnstartedValidReceipt() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try RunStore.create(directory: directory, command: "permission", selectionJSON: nil,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    let replacement = Data("""
    {"schemaVersion":1,
     "a":{"inputUID":"AA-BB-CC-00-00-01:input","outputUID":"AA-BB-CC-00-00-01:output"},
     "b":{"inputUID":"AA-BB-CC-00-00-02:input","outputUID":"AA-BB-CC-00-00-02:output"}}
    """.utf8)
    #expect(TrackTwoPair(replacement) != nil)
    func status(_ outcome: RunOutcome, started: Bool, data: Data?, reason: String = "Cancelled") -> TrackTwoReturn {
        let result = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                               complete: true, outcome: outcome, limitations: [reason])
        let receipt = TrackTwoReceipt(runID: result.runID, visible: true, started: started,
                                      exit: .changePair, replacement: data)
        return TrackTwoReturn(result: result, receipt: receipt)
    }
    #expect(status(.cancelled, started: false, data: replacement).exit == .changePair)
    #expect(status(.cancelled, started: true, data: replacement).exit == nil)
    #expect(status(.cancelled, started: false, data: nil).exit == nil)
    #expect(status(.cancelled, started: false, data: Data("bad".utf8)).mode == .blocked)
    let unsafe = status(.error, started: false, data: replacement, reason: Controller.listenReleaseFailure)
    #expect(unsafe.exit == nil && unsafe.mode == .uncertain)
}
