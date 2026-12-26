import ConversationCore
import Foundation
import Testing
@testable import LabControl

private func controllerTestStore() throws -> RunStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return try RunStore.create(directory: directory, command: "doctor", selectionJSON: nil,
                               inventory: nil, build: Data("build".utf8), durationSeconds: 1)
}

@Test func completedStartupCancellationSurvivesWorkerExit() throws {
    let store = try controllerTestStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let heartbeat = RunHeartbeat(request: store.request, requestHash: store.manifest.requestHash,
                                 workerPID: 123, sequence: 1, progress: "starting")
    try store.writeHeartbeat(heartbeat)
    try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                    complete: true, outcome: .cancelled))

    let result = try #require(Controller.completedResult(store: store, workerPID: 123))
    #expect(result.outcome == .cancelled)
    #expect(result.outcome.exitCode == 130)
    #expect(Controller.completedResult(store: store, workerPID: 456)?.outcome == nil)
}

@Test func startupRejectsResultFromAnotherRun() throws {
    let store = try controllerTestStore()
    let other = try controllerTestStore()
    defer {
        try? FileManager.default.removeItem(at: store.directory)
        try? FileManager.default.removeItem(at: other.directory)
    }
    try store.writeHeartbeat(RunHeartbeat(request: store.request, requestHash: store.manifest.requestHash,
                                          workerPID: 123, sequence: 1, progress: "starting"))
    try other.writeResult(RunResult(request: other.request, requestHash: other.manifest.requestHash,
                                    complete: true, outcome: .cancelled))
    let foreignResult = try Data(contentsOf: other.directory.appendingPathComponent("result.json"))
    try foreignResult.write(to: store.directory.appendingPathComponent("result.json"))
    #expect(Controller.completedResult(store: store, workerPID: 123)?.outcome == nil)
}

@Test func shutdownStopsWaitingAtMonotonicDeadlineWhenTerminationIsStale() {
    var clock: TimeInterval = 10
    var signals = 0
    var waits = 0
    let result = Controller.escalateShutdown(isAlive: { true }, matchesIdentity: { true },
                                              terminate: { signals += 1 }, now: { clock },
                                              wait: { waits += 1; clock += 0.25 })
    guard case .timedOut = result else {
        Issue.record("Expected shutdown to stop waiting at its deadline")
        return
    }
    #expect(signals == 1)
    #expect(waits == 8)
    #expect(clock == 12)
}

@Test func shutdownDoesNotSignalReusedWorkerPID() {
    var signals = 0
    var waits = 0
    let result = Controller.escalateShutdown(isAlive: { true }, matchesIdentity: { false },
                                              terminate: { signals += 1 }, now: { 0 },
                                              wait: { waits += 1 })
    guard case .notSignalled = result else {
        Issue.record("Expected stale worker identity to be rejected")
        return
    }
    #expect(signals == 0)
    #expect(waits == 0)
}

private func checkCanonicalAdmission(root: URL, bundle: URL, executable: URL, resolved: URL) throws {
    let canonicalExecutable = try Controller.validatedExecutable(
        bundle: bundle, identifier: Controller.expectedBundleIdentifier, executable: executable)
    #expect(canonicalExecutable.path == executable.standardizedFileURL.resolvingSymlinksInPath().path)
    let canonicalBundlePath = bundle.standardizedFileURL.resolvingSymlinksInPath().path
    if canonicalBundlePath.hasPrefix("/private/var/") {
        let normalBundle = URL(fileURLWithPath: String(canonicalBundlePath.dropFirst("/private".count)))
        let normalExecutable = normalBundle.appendingPathComponent("Contents/MacOS/intercom-lab")
        #expect(try Controller.validatedExecutable(
            bundle: normalBundle, identifier: Controller.expectedBundleIdentifier,
            executable: executable).path == canonicalExecutable.path)
        #expect(try Controller.validatedExecutable(bundle: bundle, identifier: Controller.expectedBundleIdentifier,
                                                    executable: normalExecutable).path == canonicalExecutable.path)
        #expect(try Controller.bundleURL(mainBundle: normalBundle, identifier: Controller.expectedBundleIdentifier,
                                         executable: executable, argument: normalExecutable.path).path
                == resolved.path)
    }
    #expect(throws: (any Error).self) {
        try Controller.validatedExecutable(bundle: bundle, identifier: "foreign", executable: executable)
    }
    let outside = root.appendingPathComponent("outside")
    try FileManager.default.moveItem(at: executable, to: outside)
    try FileManager.default.createSymbolicLink(at: executable, withDestinationURL: outside)
    #expect(throws: (any Error).self) {
        try Controller.validatedExecutable(
            bundle: bundle, identifier: Controller.expectedBundleIdentifier, executable: executable)
    }
    try FileManager.default.removeItem(at: executable)
    try FileManager.default.moveItem(at: outside, to: executable)
}

@Test func t60RelocatedBundleResolutionAndLaunchIdentity() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("intercom \(UUID().uuidString)")
    let bundle = root.appendingPathComponent("other checkout/Renamed Lab.app")
    let executable = bundle.appendingPathComponent("Contents/MacOS/intercom-lab")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try Data("binary".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let info: [String: String] = [
        "CFBundleIdentifier": Controller.expectedBundleIdentifier, "CFBundleExecutable": "intercom-lab",
        "CFBundlePackageType": "APPL"
    ]
    let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try plist.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    try Data().write(to: root.appendingPathComponent("Package.swift"))
    let resolved = try Controller.bundleURL(mainBundle: bundle, identifier: Controller.expectedBundleIdentifier,
                                            executable: executable, argument: executable.path)
    #expect(resolved.path == bundle.standardizedFileURL.resolvingSymlinksInPath().path)
    try checkCanonicalAdmission(root: root, bundle: bundle, executable: executable, resolved: resolved)
    #expect(throws: (any Error).self) {
        try Controller.bundleURL(mainBundle: bundle, identifier: "foreign", executable: executable,
                                 argument: executable.path)
    }
    #expect(throws: (any Error).self) {
        try Controller.bundleURL(mainBundle: bundle, identifier: Controller.expectedBundleIdentifier,
                                 executable: executable.deletingLastPathComponent().appendingPathComponent("other"),
                                 argument: executable.path)
    }
    let directoryBundle = URL(fileURLWithPath: bundle.path + "/", isDirectory: true)
    let fileBundle = URL(fileURLWithPath: bundle.path, isDirectory: false)
    #expect(Controller.matchesLaunch(bundle: fileBundle, applicationBundle: directoryBundle, executable: executable))
    #expect(Controller.matchesLaunch(bundle: bundle, applicationBundle: bundle, executable: executable))
    if bundle.path.hasPrefix("/var/") {
        let privateBundle = URL(fileURLWithPath: "/private" + bundle.path, isDirectory: true)
        let privateExecutable = privateBundle.appendingPathComponent("Contents/MacOS/intercom-lab")
        #expect(Controller.matchesLaunch(bundle: bundle, applicationBundle: privateBundle,
                                         executable: privateExecutable))
    }
    #expect(Controller.launchIdentity(bundle: bundle, applicationBundle: nil, executable: nil) == .unavailable)
    #expect(Controller.launchIdentity(bundle: bundle, applicationBundle: root, executable: nil) == .mismatch)
    #expect(Controller.launchIdentity(bundle: bundle, applicationBundle: bundle,
                                      executable: root) == .mismatch)
    #expect(!Controller.matchesLaunch(bundle: bundle, applicationBundle: root, executable: executable))
    #expect(!Controller.matchesLaunch(bundle: bundle, applicationBundle: bundle, executable: nil))
    #expect(Controller.matchesLaunch(bundle: bundle, applicationBundle: nil, executable: nil,
                                     completedAndTerminated: true))
    #expect(!Controller.matchesLaunch(bundle: bundle, applicationBundle: root, executable: nil,
                                      completedAndTerminated: true))
}

@Test func t62RejectsOtherBundleIdentity() throws {
    #if TRACK_TWO_BETA && !TRACK_TWO_LOCAL
    let otherIdentifier = "local.intercom.lab"
    #else
    let otherIdentifier = "com.bitaru.tracktwo"
    #endif
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bundle = root.appendingPathComponent("Other.app")
    let executable = bundle.appendingPathComponent("Contents/MacOS/intercom-lab")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try Data("binary".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let info = ["CFBundleIdentifier": otherIdentifier, "CFBundleExecutable": "intercom-lab",
                "CFBundlePackageType": "APPL"]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    #expect(throws: RunContractError.invalidIdentity) {
        try Controller.validatedExecutable(bundle: bundle, identifier: otherIdentifier, executable: executable)
    }
    #expect(throws: RunContractError.invalidIdentity) {
        try Controller.validatedExecutable(bundle: bundle, identifier: Controller.expectedBundleIdentifier,
                                           executable: executable)
    }
}

@Test func t62WorkerAdmissionRejectsUnsafeDeadlines() throws {
    let now = Date()
    func request(_ deadline: Date, explicitStart: Bool = true) -> RunRequest {
        RunRequest(schemaVersion: 1, runID: "run", token: "token", command: "listen",
                   selectionJSON: nil, configHash: "", buildHash: "",
                   durationSeconds: ListeningDuration.standalone.rawValue, deadline: deadline, resumedFrom: nil,
                   trackTwoStart: explicitStart ? .init(conversation: false, mix: ListeningMix()) : nil)
    }
    #expect(try Worker.admissionRemaining(request(now.addingTimeInterval(60)), diagnostics: "0", now: now) == 60)
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.admissionRemaining(request(now.addingTimeInterval(60), explicitStart: false),
                                      diagnostics: "0", now: now)
    }
    #expect(throws: RunContractError.invalidDuration) {
        try Worker.admissionRemaining(request(now.addingTimeInterval(Double(UInt32.max) + 1)),
                                      diagnostics: "0", now: now)
    }
    #if TRACK_TWO_BETA
    #expect(throws: RunContractError.invalidDuration) {
        try Worker.admissionRemaining(request(now.addingTimeInterval(ListeningDuration.standalone.rawValue + 151)),
                                      diagnostics: "0", now: now)
    }
    #endif
}

#if TRACK_TWO_BETA
@Test func t62BluetoothAuthorizationWorkerMarker() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try RunStore.create(directory: directory, command: "bluetooth-authorize",
                                    selectionJSON: nil, inventory: nil, build: Data(), durationSeconds: 1)
    let standalone = Controller.Client.trackTwo(TrackTwoCancellation()).workerConfiguration(for: store)
    let laboratory = Controller.Client.laboratory.workerConfiguration(for: store)
    #expect(standalone.environment[ListeningSelection.diagnosticsKey] == "0")
    #expect(laboratory.environment[ListeningSelection.diagnosticsKey] == nil)
}

@Test func t62WorkerAdmissionRejectsNonStandaloneRequests() throws {
    let now = Date()
    func request(_ command: String, _ duration: Double, selection: Data? = nil,
                 remaining: Double = 60) -> RunRequest {
        RunRequest(schemaVersion: 1, runID: "run", token: "token", command: command,
                   selectionJSON: selection, configHash: "", buildHash: "", durationSeconds: duration,
                   deadline: now.addingTimeInterval(remaining), resumedFrom: nil,
                   trackTwoStart: command == "listen" ? .init(conversation: false, mix: ListeningMix()) : nil)
    }
    let duration = ListeningDuration.standalone.rawValue
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.admissionRemaining(request("doctor", duration), diagnostics: "0", now: now)
    }
    for diagnostics in [nil, "1", ""] as [String?] {
        #expect(throws: RunContractError.invalidIdentity) {
            try Worker.admissionRemaining(request("listen", duration), diagnostics: diagnostics, now: now)
        }
    }
    #expect(throws: RunContractError.invalidDuration) {
        try Worker.admissionRemaining(request("listen", ListeningDuration.trial.rawValue), diagnostics: "0", now: now)
    }
    #expect(try Worker.admissionRemaining(request("bluetooth-authorize", 1, remaining: 61),
                                          diagnostics: "0", now: now) == 61)
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.admissionRemaining(request("bluetooth-authorize", 1), diagnostics: nil, now: now)
    }
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.admissionRemaining(request("bluetooth-authorize", 1, selection: Data()),
                                      diagnostics: "0", now: now)
    }
    #expect(throws: RunContractError.invalidDuration) {
        try Worker.admissionRemaining(request("bluetooth-authorize", 2), diagnostics: "0", now: now)
    }
    #expect(throws: RunContractError.invalidDuration) {
        try Worker.admissionRemaining(request("bluetooth-authorize", 1, remaining: 62),
                                      diagnostics: "0", now: now)
    }
}
#endif

@Test func t60WorkerAdmissionUsesVerifiedHeartbeatBeforeCallback() {
    #expect(Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: nil,
                                     identity: .matching, state: (terminated: false, completed: false)))
    #expect(Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 123,
                                     identity: .matching, state: (terminated: false, completed: false)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 456,
                                      identity: .matching, state: (terminated: false, completed: false)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 456, candidatePID: 123, callbackPID: nil,
                                      identity: .matching, state: (terminated: false, completed: false)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 456, candidatePID: 123, callbackPID: 123,
                                      identity: .matching, state: (terminated: false, completed: false)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: nil,
                                      identity: .mismatch, state: (terminated: false, completed: false)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 123,
                                      identity: .mismatch, state: (terminated: false, completed: false)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: nil,
                                      identity: .unavailable, state: (terminated: false, completed: false)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 123,
                                      identity: .unavailable, state: (terminated: false, completed: false)))
}

@Test func t60TerminatedWorkerAdmissionRequiresVerifiedResult() {
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 123,
                                      identity: .matching, state: (terminated: true, completed: false)))
    #expect(Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 123,
                                     identity: .matching, state: (terminated: true, completed: true)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 123,
                                      identity: .mismatch, state: (terminated: true, completed: true)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 123,
                                      identity: .unavailable, state: (terminated: true, completed: false)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: nil,
                                      identity: .unavailable, state: (terminated: true, completed: true)))
    #expect(Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 123,
                                     identity: .unavailable, state: (terminated: true, completed: true)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 456,
                                      identity: .unavailable, state: (terminated: true, completed: true)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 456, candidatePID: 123, callbackPID: 123,
                                      identity: .unavailable, state: (terminated: true, completed: true)))
    #expect(!Controller.acceptsWorker(heartbeatPID: 123, candidatePID: 123, callbackPID: 123,
                                      identity: .unavailable, state: (terminated: false, completed: true)))
}

@Test func t60UnbundledResolverKeepsProjectLookup() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("Package.swift"))
    let executable = root.appendingPathComponent(".build/debug/intercom-lab")
    let result = try Controller.bundleURL(mainBundle: root, identifier: nil, executable: executable,
                                          argument: executable.path)
    #expect(result == root.appendingPathComponent(".local/IntercomLab.app"))
}

@Test func t60FinalResultPreservesFailureAndReleaseWarnings() throws {
    let store = try controllerTestStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let failure = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                            complete: true, outcome: .failed, limitations: ["failure"])
    let warning = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                            complete: true, outcome: .cancelled,
                            limitations: [ListeningSelection.Feedback.releaseWarning])
    let cancelled = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                              complete: true, outcome: .cancelled)
    #expect(Controller.finalOutcome(failure, stopOutcome: .timedOut, deadlineExpired: true, listening: true) == .failed)
    #expect(Controller.finalOutcome(warning, stopOutcome: .timedOut, deadlineExpired: true,
                                    listening: true) == .error)
    #expect(Controller.finalOutcome(cancelled, stopOutcome: .timedOut, deadlineExpired: true,
                                    listening: true) == .timedOut)
    #expect(Controller.finalOutcome(cancelled, stopOutcome: .cancelled, deadlineExpired: false,
                                    listening: true) == .cancelled)
    let passed = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                           complete: true, outcome: .passed)
    let normalCancellation = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                       complete: true, outcome: .cancelled, limitations: ["Listening cancelled."])
    #expect(Controller.finalOutcome(passed, stopOutcome: .timedOut, deadlineExpired: true,
                                    listening: true) == .timedOut)
    #expect(Controller.finalOutcome(normalCancellation, stopOutcome: .timedOut, deadlineExpired: true,
                                    listening: true) == .timedOut)
    let classified = Controller.classifiedResult(passed, store: store, stopOutcome: .timedOut,
                                                 deadlineExpired: true)
    #expect(classified.outcome == .timedOut)
    #expect(classified.limitations.contains("Controller deadline expired"))
}

@Test func t60ListeningMissingResultAndClassifiedReleaseWarning() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = Data("""
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)
    let store = try RunStore.create(directory: directory, command: "listen", selectionJSON: selection,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 30)
    let missing = Controller.missingResult(store: store, outcome: .timedOut)
    #expect(missing.outcome == .error)
    #expect(missing.limitations == [Controller.listenReleaseFailure])
    let warning = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                            complete: true, outcome: .cancelled,
                            limitations: [ListeningSelection.Feedback.releaseWarning])
    let classified = Controller.classifiedResult(warning, store: store, stopOutcome: .timedOut,
                                                 deadlineExpired: true)
    #expect(classified.outcome == .error)
    #expect(classified.limitations == warning.limitations)
    #expect(ListeningSelection.Feedback.message(for: classified.limitations)
            == ListeningSelection.Feedback.releaseRecovery)
    let cancelled = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                              complete: true, outcome: .cancelled, limitations: ["Listening cancelled."])
    let timedOut = Controller.classifiedResult(cancelled, store: store, stopOutcome: .timedOut,
                                               deadlineExpired: true)
    #expect(timedOut.outcome == .timedOut)
    #expect(ListeningSelection.Feedback.message(for: timedOut.limitations) == ListeningSelection.Feedback.timeout)
}

@Test func shutdownReturnsWhenWorkerTerminates() {
    var clock: TimeInterval = 0
    var signals = 0
    let result = Controller.escalateShutdown(isAlive: { clock < 0.5 }, matchesIdentity: { true },
                                              terminate: { signals += 1 }, now: { clock },
                                              wait: { clock += 0.25 })
    guard case .terminated = result else {
        Issue.record("Expected shutdown to observe worker termination")
        return
    }
    #expect(signals == 1)
    #expect(clock == 0.5)
}
