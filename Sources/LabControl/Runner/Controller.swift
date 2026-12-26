import AppKit
import ConversationCore
import Foundation

public enum Controller {
    public static let identityDuration = StagedIdentity.duration
    public static let stagedDuration = StagedOrder.duration
    public static let silentDuration = SilentEvidence.duration

    public enum ConfigurationError: Error, Equatable {
        case invalid
    }

    public struct Report: Encodable {
        public let runDirectory: String
        public let result: RunResult
        public let doctor: DoctorSnapshot?
        public let probe: InputProbeReport?
    }

    private final class Launch: @unchecked Sendable {
        let semaphore = DispatchSemaphore(value: 0)
        var application: NSRunningApplication?
        var error: Error?
    }

    public static func bundleURL() throws -> URL {
        try bundleURL(mainBundle: Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier,
                      executable: Bundle.main.executableURL, argument: CommandLine.arguments[0])
    }

    public static func cancel(directory: URL) throws {
        let decoder = JSONDecoder()
        let request = try decoder.decode(
            RunRequest.self, from: Data(contentsOf: directory.appendingPathComponent("request.json")))
        let manifest = try decoder.decode(
            RunManifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        let store = try RunStore.open(
            directory: directory, runID: request.runID, token: request.token,
            requestHash: manifest.requestHash, configHash: request.configHash,
            buildHash: request.buildHash)
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent("result.json").path) {
            _ = try store.readResult()
            return
        }
        let cancelURL = directory.appendingPathComponent("cancel.json")
        if FileManager.default.fileExists(atPath: cancelURL.path) {
            let existing = try decoder.decode(Cancellation.self, from: Data(contentsOf: cancelURL))
            guard existing.runID == request.runID, existing.token == request.token else {
                throw RunContractError.invalidIdentity
            }
            return
        }
        let data = try JSONEncoder().encode(Cancellation(runID: request.runID, token: request.token))
        try data.write(to: directory.appendingPathComponent("cancel.json"), options: .atomic)
    }

    public static func doctor(directory: URL, duration: Double) throws -> Report {
        try run(command: "doctor", directory: directory, duration: duration)
    }

    public static func run(
        command: String, directory: URL, duration: Double,
        selectionJSON: Data? = nil, resumingFrom: URL? = nil
    ) throws -> Report {
        try run(command: command, directory: directory, duration: duration, selectionJSON: selectionJSON,
                resumingFrom: resumingFrom, client: .laboratory)
    }

    static func run(
        command: String, directory: URL, duration: Double,
        selectionJSON: Data? = nil, resumingFrom: URL? = nil, client: Client,
        trackTwoStart: TrackTwoStart? = nil,
        onSession: (@Sendable (TrackTwoSessionChannel) -> Void)? = nil
    ) throws -> Report {
        if command == "listen", case .trackTwo = client {
            guard trackTwoStart?.isValid == true else { throw ConfigurationError.invalid }
        } else if trackTwoStart != nil {
            throw ConfigurationError.invalid
        }
        let resume: VoiceResume?
        if let resumingFrom {
            do {
                resume = try VoiceResume.validate(
                    parent: resumingFrom, child: directory, command: command,
                    duration: duration, selectionJSON: selectionJSON)
            } catch {
                throw ConfigurationError.invalid
            }
        } else {
            resume = nil
        }
        guard RunStore.validDuration(duration, command: command) else { throw RunContractError.invalidDuration }
        let devices: [Endpoint]?
        let selectedRoutes =
            command == "listen" || VoiceEvidence.supports(command) || OutputMode(command: command) != nil
            || RecoveryScenario(command: command) != nil
        if selectedRoutes {
            do {
                try RunStore.validateConfiguration(command: command, selectionJSON: selectionJSON, inventory: nil)
            } catch {
                throw ConfigurationError.invalid
            }
            let current = try inventory()
            do {
                guard let selectionJSON else { throw ConfigurationError.invalid }
                let selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
                _ = try SilentRoutes.validateSelection(selection.resolve(in: current))
            } catch Selection.Problem.unavailable(let uid) {
                throw Selection.Problem.unavailable(uid)
            } catch {
                throw ConfigurationError.invalid
            }
            devices = current
        } else if BluetoothOperation.supports(command) {
            do {
                try RunStore.validateConfiguration(command: command, selectionJSON: selectionJSON, inventory: nil)
            } catch {
                throw ConfigurationError.invalid
            }
            devices = nil
        } else if [
            "probe", "capture-control-a", "capture-control-b", "capture-control-both",
            "capture-control-transition", "capture-control-aggregate", "capture-control-handoff",
            "capture-control-staged", "capture-control-identity"
        ].contains(command) || StagedOrder(command: command) != nil || SilentEvidence.order(command: command) != nil {
            guard let selectionJSON else { throw RunContractError.invalidIdentity }
            let selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
            if SilentEvidence.order(command: command) != nil {
                devices = nil
            } else {
                let current = try inventory()
                _ = try selection.resolve(in: current)
                devices = current
            }
        } else {
            guard selectionJSON == nil else { throw RunContractError.invalidIdentity }
            devices = nil
        }
        let reservation = try HardwareLease.acquireReservation()
        defer { reservation.release() }
        let bundle = try bundleURL()
        let executable = bundle.appendingPathComponent("Contents/MacOS/intercom-lab")
        let build = try Data(contentsOf: executable)
        let store: RunStore
        do {
            store = try RunStore.create(
                directory: directory, command: command, selectionJSON: selectionJSON,
                inventory: devices, build: build, durationSeconds: duration,
                resumingFrom: resumingFrom, trackTwoStart: trackTwoStart)
        } catch {
            if resumingFrom != nil { throw ConfigurationError.invalid }
            throw error
        }
        if let resume {
            guard store.request.resumedFrom?.runID == resume.runID,
                store.request.resumedFrom?.requestHash == resume.requestHash
            else {
                throw ConfigurationError.invalid
            }
        }
        let cancellation = client.cancellation
        try cancellation?.arm(directory: directory)
        if trackTwoStart != nil { onSession?(TrackTwoSessionChannel(store: store)) }
        let lease = try HardwareLease.acquire()
        defer { lease.release() }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, store.request.deadline.timeIntervalSinceNow)
        cancellation?.launching()
        switch try launchWorker(bundle: bundle, store: store, lease: lease, deadline: deadline, client: client) {
        case .running(let app):
            cancellation?.admitted { app.isTerminated }
            return try Monitor(directory: directory, store: store, reservation: reservation,
                               app: app, deadline: deadline).run()
        case .timedOut(let report):
            return report
        }
    }

    static func completedResult(store: RunStore, workerPID: pid_t) -> RunResult? {
        guard let heartbeat = try? store.readHeartbeat(), heartbeat.workerPID == workerPID else {
            return nil
        }
        return try? store.readResult()
    }

    enum ShutdownEscalation {
        case notSignalled
        case terminated
        case timedOut
    }

    static func escalateShutdown(isAlive: () -> Bool, matchesIdentity: () -> Bool,
                                 terminate: () -> Void, now: () -> TimeInterval,
                                 wait: () -> Void) -> ShutdownEscalation {
        guard isAlive(), matchesIdentity() else { return .notSignalled }
        terminate()
        let deadline = now() + 2
        while isAlive() {
            guard now() < deadline else { return .timedOut }
            wait()
        }
        return .terminated
    }

}

extension Controller {
    private enum LaunchResult {
        case running(NSRunningApplication)
        case timedOut(Report)
    }

    private static func launchWorker(bundle: URL, store: RunStore, lease: HardwareLease,
                                     deadline: TimeInterval, client: Client) throws -> LaunchResult {
        let directory = store.directory
        let launch = Launch()
        let config = client.workerConfiguration(for: store)
        NSWorkspace.shared.openApplication(at: bundle, configuration: config) { app, error in
            launch.application = app
            launch.error = error
            launch.semaphore.signal()
        }
        let launchDeadline = ProcessInfo.processInfo.systemUptime + 15
        var callback: NSRunningApplication?
        var callbackIdentity: LaunchIdentity?
        var stage = "no heartbeat"
        while true {
            if callback == nil, launch.semaphore.wait(timeout: .now() + 0.05) == .success {
                guard let app = launch.application else {
                    try store.appendEvent(name: "launchFailed", detail: "Workspace callback returned no application")
                    throw launch.error ?? RunContractError.invalidIdentity
                }
                let identity = launchIdentity(bundle: bundle, applicationBundle: app.bundleURL,
                                              executable: app.executableURL)
                if case .mismatch = identity {
                    try store.appendEvent(name: "launchRejected", detail: "Identity mismatch at callback")
                    throw RunContractError.invalidIdentity
                }
                callbackIdentity = identity
                callback = app
            } else if callback != nil {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if let app = try validatedLaunch(bundle: bundle, callback: callback, callbackIdentity: callbackIdentity,
                                             store: store, stage: &stage) {
                lease.release()
                return .running(app)
            }
            if let callback, callback.isTerminated {
                return try launchFailure(directory: directory, store: store, lease: lease, cancel: false,
                                         deadlineExpired: false)
            }
            if ProcessInfo.processInfo.systemUptime >= min(deadline, launchDeadline) {
                try store.appendEvent(name: "launchStalled", detail: stage)
                return try launchFailure(directory: directory, store: store, lease: lease, cancel: true,
                                         deadlineExpired: ProcessInfo.processInfo.systemUptime >= deadline)
            }
        }
    }

    private static func validatedLaunch(bundle: URL, callback: NSRunningApplication?,
                                        callbackIdentity: LaunchIdentity?, store: RunStore,
                                        stage: inout String) throws -> NSRunningApplication? {
        guard let heartbeat = try? store.readHeartbeat() else {
            stage = "no heartbeat"
            return nil
        }
        guard callback == nil || callback?.processIdentifier == heartbeat.workerPID else {
            try store.appendEvent(name: "launchRejected", detail: "Heartbeat PID mismatch")
            throw RunContractError.invalidIdentity
        }
        guard let app = NSRunningApplication(processIdentifier: heartbeat.workerPID)
                ?? (callback?.isTerminated == true ? callback : nil) else {
            stage = "heartbeat process unavailable"
            return nil
        }
        let identity = launchIdentity(bundle: bundle, applicationBundle: app.bundleURL, executable: app.executableURL)
        if case .mismatch = identity {
            try store.appendEvent(name: "launchRejected", detail: "Identity mismatch at heartbeat")
            throw RunContractError.invalidIdentity
        }
        let terminated = app.isTerminated
        let completed = terminated && completedResult(store: store, workerPID: heartbeat.workerPID) != nil
        stage = terminated && !completed ? "worker terminated without result" : "identity unavailable"
        let admittedIdentity: LaunchIdentity
        if case .unavailable = identity, case .matching = callbackIdentity {
            admittedIdentity = .matching
        } else {
            admittedIdentity = identity
        }
        guard acceptsWorker(heartbeatPID: heartbeat.workerPID, candidatePID: app.processIdentifier,
                            callbackPID: callback?.processIdentifier, identity: admittedIdentity,
                            state: (terminated: terminated, completed: completed)) else { return nil }
        return app
    }

    private static func launchFailure(directory: URL, store: RunStore, lease: HardwareLease,
                                      cancel: Bool, deadlineExpired: Bool) throws -> LaunchResult {
        if cancel { try Controller.cancel(directory: directory) }
        try store.appendEvent(name: "launchRejected", detail: cancel ? "Launch deadline" : "Worker terminated")
        let result: RunResult
        if store.request.command == "listen" {
            result = missingResult(store: store, outcome: .error)
        } else if deadlineExpired {
            result = RunResult(request: store.request, requestHash: store.manifest.requestHash,
                               complete: true, outcome: .timedOut,
                               limitations: ["Controller deadline expired during launch"])
        } else {
            throw RunContractError.invalidIdentity
        }
        lease.release()
        try store.writeResult(result)
        return .timedOut(Report(runDirectory: directory.path, result: result, doctor: nil, probe: nil))
    }

    private final class Monitor {
        let directory: URL
        let store: RunStore
        let reservation: HardwareLease
        let app: NSRunningApplication
        let deadline: TimeInterval
        var advancing = false
        var cancelledAt: TimeInterval?
        var stopOutcome: RunOutcome?

        init(directory: URL, store: RunStore, reservation: HardwareLease,
             app: NSRunningApplication, deadline: TimeInterval) {
            self.directory = directory
            self.store = store
            self.reservation = reservation
            self.app = app
            self.deadline = deadline
        }

        func run() throws -> Report {
            while true {
                if let heartbeat = try? store.readHeartbeat(), heartbeat.workerPID == app.processIdentifier,
                   heartbeat.sequence > 1 {
                    advancing = true
                    reservation.release()
                }
                if let result = Controller.completedResult(store: store, workerPID: app.processIdentifier) {
                    return try finish(result)
                }
                let now = ProcessInfo.processInfo.systemUptime
                try updateCancellation(now: now)
                if let stopOutcome, let cancelledAt,
                   app.isTerminated || now - cancelledAt >= 3 {
                    return try stop(outcome: stopOutcome)
                }
                if app.isTerminated {
                    if store.request.command == "listen" { return try stop(outcome: .error) }
                    throw RunContractError.invalidIdentity
                }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            }
        }

        private func finish(_ result: RunResult) throws -> Report {
            let snapshot = try? JSONDecoder().decode(
                DoctorSnapshot.self, from: Data(contentsOf: directory.appendingPathComponent("doctor.json")))
            let probe = try? JSONDecoder().decode(
                InputProbeReport.self, from: Data(contentsOf: directory.appendingPathComponent("probe.json")))
            let classified = Controller.classifiedResult(
                result, store: store, stopOutcome: stopOutcome,
                deadlineExpired: ProcessInfo.processInfo.systemUptime >= deadline)
            guard classified.outcome != .passed || advancing else { throw RunContractError.invalidIdentity }
            if classified.outcome != result.outcome { try store.writeResult(classified) }
            return Report(runDirectory: directory.path, result: classified, doctor: snapshot, probe: probe)
        }

        private func updateCancellation(now: TimeInterval) throws {
            if now >= deadline {
                if stopOutcome == nil { try Controller.cancel(directory: directory); cancelledAt = now }
                stopOutcome = .timedOut
            } else if stopOutcome == nil,
                      let data = try? Data(contentsOf: directory.appendingPathComponent("cancel.json")),
                      let cancellation = try? JSONDecoder().decode(Cancellation.self, from: data),
                      cancellation.runID == store.request.runID, cancellation.token == store.request.token {
                stopOutcome = .cancelled
                cancelledAt = now
            }
        }

        private func stop(outcome: RunOutcome) throws -> Report {
            let escalation = Controller.escalateShutdown(
                isAlive: { !self.app.isTerminated },
                matchesIdentity: {
                    guard let current = NSRunningApplication(processIdentifier: self.app.processIdentifier),
                          current == self.app, let heartbeat = try? self.store.readHeartbeat() else {
                        return false
                    }
                    return heartbeat.workerPID == self.app.processIdentifier
                },
                terminate: { _ = self.app.forceTerminate() },
                now: { ProcessInfo.processInfo.systemUptime },
                wait: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05)) })
            if let result = Controller.completedResult(store: store, workerPID: app.processIdentifier) {
                return try finish(result)
            }
            if case .timedOut = escalation, store.request.command != "listen" {
                throw RunContractError.invalidIdentity
            }
            let result = Controller.missingResult(store: store, outcome: outcome)
            try store.writeResult(result)
            return Report(runDirectory: directory.path, result: result, doctor: nil, probe: nil)
        }
    }
}
