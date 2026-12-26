import ConversationCore
import Darwin
import Foundation

struct Cancellation: Codable {
    let runID: String
    let token: String
}

private enum LeaseAcquisition {
    case acquired(() -> Void)
    case cancelled
    case timedOut
}

typealias ProbeCollector = (Data, Double, (String, String) throws -> Void, () -> Bool) throws
    -> InputProbeReport
typealias DualCollector = (String, String, Double, (String, String) throws -> Void, () -> Bool) throws
    -> DualCaptureReport
typealias TransitionCollector = (String, String, Double, (String, String) throws -> Void, () -> Bool) throws
    -> TransitionReport
typealias AggregateCollector = (Endpoint, Endpoint, (String, String) throws -> Void, () -> Bool) throws
    -> AggregateReport

private struct ProbeOperation {
    let store: RunStore
    let permission: PermissionSnapshot?
    let collect: ProbeCollector?
}

private struct CaptureOperation {
    let store: RunStore
    let permission: PermissionSnapshot?
    let collect: ((String, Double, () throws -> Void, () -> Bool) throws -> IndependentCaptureReport)?
}

private struct DualOperation {
    let store: RunStore
    let permission: PermissionSnapshot?
    let collect: DualCollector?
}

private struct TransitionOperation {
    let store: RunStore
    let permission: PermissionSnapshot?
    let collect: TransitionCollector?
}

private struct AggregateOperation {
    let store: RunStore
    let permission: PermissionSnapshot?
    let collect: AggregateCollector?
}

private struct MultiCapture {
    let store: RunStore
    let permission: PermissionSnapshot?
    let probe: ProbeCollector?
    let capture: ((String, Double, () throws -> Void, () -> Bool) throws -> IndependentCaptureReport)?
    let dual: DualCollector?
    let transition: TransitionCollector?
    let aggregate: AggregateCollector?
}

private struct DoctorTiming {
    let duration: TimeInterval
    let start: TimeInterval
    let deadline: TimeInterval
}

public enum Worker {
    private final class PermissionResult: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<PermissionSnapshot, Error>?

        func set(_ result: Result<PermissionSnapshot, Error>) {
            lock.lock()
            defer { lock.unlock() }
            value = result
        }

        func get() -> Result<PermissionSnapshot, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    static func selectPermission(
        command: String, status: () throws -> PermissionSnapshot,
        request: () throws -> PermissionSnapshot?
    ) throws -> PermissionSnapshot? {
        if StagedOrder(command: command) != nil || SilentEvidence.order(command: command) != nil
            || VoiceEvidence.supports(command) || OutputMode(command: command)?.usesMicrophones == true
            || RecoveryScenario(command: command) != nil
        {
            return try status()
        }
        switch command {
        case "doctor", "permission", "listen", "probe", "capture-control-a", "capture-control-b",
            "capture-control-both", "capture-control-transition", "capture-control-aggregate",
            "capture-control-handoff", "capture-control-staged", "capture-control-identity":
            return try status()
        case "authorize": return try request()
        default: throw RunContractError.invalidIdentity
        }
    }

    static func probeOutcome(_ report: InputProbeReport) -> RunOutcome {
        switch report.inputTransport.status {
        case .pass: return .passed
        case .fail: return .failed
        case .inconclusive, .notTested: return .pending
        }
    }

    private static func permission(command: String, deadline: TimeInterval,
                                   cancelled: () -> Bool) throws -> PermissionSnapshot? {
        try selectPermission(command: command, status: { try PermissionSnapshot.status() }, request: {
            try requestPermission(deadline: deadline, cancelled: cancelled)
        })
    }

    private static func requestPermission(deadline: TimeInterval,
                                          cancelled: () -> Bool) throws -> PermissionSnapshot? {
        let result = PermissionResult()
        let task = Task {
            do { result.set(.success(try await PermissionSnapshot.request())) }
            catch { result.set(.failure(error)) }
        }
        defer { task.cancel() }
        while ProcessInfo.processInfo.systemUptime < deadline && !cancelled() {
            if let value = result.get() { return try value.get() }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        return nil
    }

    public static func run(requestPath: String) throws -> Int32 {
        guard requestPath.hasPrefix("/"), URL(fileURLWithPath: requestPath).lastPathComponent == "request.json" else {
            throw RunContractError.invalidIdentity
        }
        let executable = try Controller.validatedExecutable(
            bundle: Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier,
            executable: Bundle.main.executableURL)
        let url = URL(fileURLWithPath: requestPath)
        let directory = url.deletingLastPathComponent()
        #if TRACK_TWO_BETA
        try TrackTwoRunDirectory.validateWorkerInput(directory)
        #endif
        let requestData = try Data(contentsOf: url)
        let request = try JSONDecoder().decode(RunRequest.self, from: requestData)
        let remaining = try admissionRemaining(request, diagnostics: ProcessInfo.processInfo.environment[
            ListeningSelection.diagnosticsKey], now: Date())
        let deadline = ProcessInfo.processInfo.systemUptime + remaining
        alarm(UInt32(max(1, ceil(remaining))))
        let hash = RunStore.digest(try Data(contentsOf: executable))
        try validateCommand(request)
        guard hash == request.buildHash else { throw RunContractError.invalidIdentity }
        // Bind the worker to the same bytes whose command and deadline passed admission.
        let store = try RunStore.open(
            directory: directory, runID: request.runID, token: request.token,
            requestHash: RunStore.digest(requestData), configHash: request.configHash, buildHash: hash)
        return try execute(
            store: store, now: Date.init, deadline: deadline,
                           sleep: { Thread.sleep(forTimeInterval: $0) }, acquire: {
            let lease = try HardwareLease.acquire()
            return { lease.release() }
        }, collect: {
            let currentHash = RunStore.digest(try Data(contentsOf: executable))
            guard currentHash == request.buildHash else { throw RunContractError.invalidIdentity }
            let snapshot = try DoctorSnapshot.collect(bundleURL: Bundle.main.bundleURL)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(snapshot)
        }, collectPermission: permission)
    }

    static func admissionRemaining(_ request: RunRequest, diagnostics: String?, now: Date) throws -> TimeInterval {
        if request.command == "listen" {
            if diagnostics == "0" {
                guard request.trackTwoStart?.isValid == true else { throw RunContractError.invalidIdentity }
                guard request.durationSeconds == ListeningDuration.standalone.rawValue else {
                    throw RunContractError.invalidDuration
                }
            } else {
                guard request.trackTwoStart == nil, diagnostics == "1" else {
                    throw RunContractError.invalidIdentity
                }
            }
        } else if request.trackTwoStart != nil {
            throw RunContractError.invalidIdentity
        }
        #if TRACK_TWO_BETA
        guard diagnostics == "0" else { throw RunContractError.invalidIdentity }
        switch request.command {
        case "listen":
            guard request.durationSeconds == ListeningDuration.standalone.rawValue else {
                throw RunContractError.invalidDuration
            }
        case "bluetooth-authorize":
            guard request.selectionJSON == nil else { throw RunContractError.invalidIdentity }
            guard request.durationSeconds == 1 else { throw RunContractError.invalidDuration }
        default:
            throw RunContractError.invalidIdentity
        }
        #endif
        let remaining = request.deadline.timeIntervalSince(now)
        guard remaining.isFinite, remaining <= Double(UInt32.max) else {
            throw RunContractError.invalidDuration
        }
        #if TRACK_TWO_BETA
        let maximumRemaining = request.command == "listen" ? ListeningDuration.standalone.rawValue + 150 : 61
        guard remaining <= maximumRemaining else {
            throw RunContractError.invalidDuration
        }
        #endif
        return max(0, remaining)
    }

    private static func guardRecoveryLease(_ release: inout (() -> Void)?, fence: RecoveryShutdownFence) {
        if let held = release { release = { fence.releaseWhenFinished(held) } }
    }

    private static func finish(store: RunStore, release: inout (() -> Void)?,
                               outcome: RunOutcome, detail: String) throws -> Int32 {
        try store.appendEvent(name: "finished", detail: detail)
        release?()
        release = nil
        if store.request.trackTwoStart != nil {
            let receiptURL = store.directory.appendingPathComponent(TrackTwoReceipt.filename)
            if !FileManager.default.fileExists(atPath: receiptURL.path) {
                let receipt = TrackTwoReceipt(runID: store.request.runID, started: false, exit: nil)
                try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
            }
        }
        try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                        complete: true, outcome: outcome, limitations: [detail]))
        return outcome.exitCode
    }

    private static func collectDoctor(store: RunStore, collect: () throws -> Data) throws {
        if store.request.command == "doctor" {
            try collect().write(to: store.directory.appendingPathComponent("doctor.json"), options: .atomic)
        }
    }

    private static func acquireLease(acquire: () throws -> (() -> Void), sleep: (TimeInterval) -> Void,
                                     cancelled: () -> Bool, timedOut: () -> Bool) throws -> LeaseAcquisition {
        while true {
            if cancelled() { return .cancelled }
            if timedOut() { return .timedOut }
            do { return .acquired(try acquire()) }
            catch HardwareLease.Problem.busy { sleep(0.05) }
        }
    }

    private static func isCancelled(store: RunStore) -> Bool {
        guard let data = try? Data(contentsOf: store.directory.appendingPathComponent("cancel.json")),
              let value = try? JSONDecoder().decode(Cancellation.self, from: data) else { return false }
        return value.runID == store.request.runID && value.token == store.request.token
    }

    private static func collectPermissions(
        store: RunStore, deadline: TimeInterval, cancelled: () -> Bool,
        collect: ((String, TimeInterval, () -> Bool) throws -> PermissionSnapshot?)?
    ) throws -> PermissionSnapshot? {
        guard let collect, let snapshot = try collect(store.request.command, deadline, cancelled) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(snapshot).write(
            to: store.directory.appendingPathComponent("permission.json"), options: .atomic)
        return snapshot
    }

    private static func permissionOutcome(_ snapshot: PermissionSnapshot?,
                                          finish: (RunOutcome, String) throws -> Int32) throws -> Int32 {
        guard let snapshot else { throw RunContractError.invalidIdentity }
        return try finish(snapshot.status == .authorized ? .passed : .pending, snapshot.nextAction)
    }

    private static func runProbe(
        operation: ProbeOperation,
        timedOut: () -> Bool, cancelled: () -> Bool, event: (String, String) throws -> Void,
        finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        let store = operation.store
        guard let permission = operation.permission else { throw RunContractError.invalidIdentity }
        guard permission.status == .authorized else {
            return try finish(.pending, permission.nextAction)
        }
        guard let selection = store.request.selectionJSON else { throw RunContractError.invalidIdentity }
        let report: InputProbeReport
        do {
            report = try (operation.collect ?? InputProbe.run)(selection, store.request.durationSeconds,
                                                                event, { cancelled() || timedOut() })
        } catch InputProbe.Problem.cancelled {
            return try finish(timedOut() ? .timedOut : .cancelled,
                              timedOut() ? "Worker deadline expired" : "Cancelled")
        } catch Selection.Problem.unavailable(let uid) {
            return try finish(.pending, "Connect the selected endpoint: \(uid)")
        } catch is Selection.Problem {
            return try finish(.invalid, "Invalid selected endpoints")
        }
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(to: store.directory.appendingPathComponent("probe.json"), options: .atomic)
        try encoder.encode(report.stages.flatMap(\.snapshots)).write(
            to: store.directory.appendingPathComponent("snapshots.json"), options: .atomic)
        return try finish(probeOutcome(report), report.inputTransport.reason)
    }

    private static func runStagedCapture(
        store: RunStore, endpoints: [String: Endpoint], timedOut: () -> Bool, cancelled: () -> Bool,
        event: (String, String) throws -> Void, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        let identity = store.request.command == "capture-control-identity"
        let order = StagedOrder(command: store.request.command)
        var panel: IdentityPanel?
        defer { panel?.close() }
        let measurement: StagedCapture.Measurement
        do {
            measurement = try StagedCapture.live(
                endpoints: endpoints, identity: identity, order: order,
                event: { name, detail in
                    if (identity || order != nil) && name == "anchor" {
                        guard !cancelled() && !timedOut() else { throw IndependentCapture.Problem.cancelled }
                        panel = try IdentityPanel(order: order)
                    }
                    if let panel {
                        if panel.cancelled() { throw IndependentCapture.Problem.cancelled }
                        try panel.show(name: name, detail: detail)
                    }
                    try event(name, detail)
                }, cancelled: { cancelled() || timedOut() || (panel?.cancelled() ?? false) })
        } catch RunContractError.invalidIdentity {
            return try finish(.invalid, "Select two Bluetooth headsets with mono inputs and separate outputs.")
        } catch let reason as StagedCapture.Blocked {
            return try finish(.pending, reason.rawValue)
        } catch StagedPair.Problem.invalidWindow {
            return try finish(.failed, "Capture timing or sample counts were inconsistent.")
        } catch is IdentityPanel.Problem {
            if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
            if cancelled() || (panel?.cancelled() ?? false) { return try finish(.cancelled, "Cancelled") }
            return try finish(.error, "The identity cue panel could not be displayed.")
        }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        if cancelled() || (panel?.cancelled() ?? false) { return try finish(.cancelled, "Cancelled") }
        guard !measurement.synthetic else { throw RunContractError.invalidIdentity }
        let evidence = StagedEvidence(
            runID: store.request.runID, requestHash: store.manifest.requestHash,
            measurement: measurement)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(evidence).write(to: store.directory.appendingPathComponent("staged.json"), options: .atomic)
        let summary = "Staged \(order?.rawValue ?? "A then B"): \(measurement.finding.rawValue)."
        if identity {
            let pattern = measurement.identity?.finding.rawValue ?? "incomplete"
            return try finish(
                measurement.outcome,
                "\(summary) Level pattern: \(pattern). " + "Idle restored: \(measurement.recovered). "
                    + "The level pattern does not prove physical microphone independence; playback was not tested.")
        }
        return try finish(
            measurement.outcome,
            "\(summary) Idle restored: \(measurement.recovered). "
                + "Microphone independence and playback were not tested.")
    }

    private static func runHandoffCapture(
        store: RunStore, endpoints: [String: Endpoint], timedOut: () -> Bool, cancelled: () -> Bool,
        event: (String, String) throws -> Void, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        guard endpoints.values.allSatisfy(\.isBluetooth),
              let first = endpoints["aInput"], let second = endpoints["bInput"],
              let isolation = RouteIsolation.bluetoothPair(endpoints) else {
            return try finish(.invalid, "Select two Bluetooth headsets with both inputs and outputs.")
        }
        let measurement = try HandoffCapture.run(first: first.uid, second: second.uid,
            duration: store.request.durationSeconds, adapter: IndependentLiveAdapter(),
            isolation: isolation, event: event, cancelled: { cancelled() || timedOut() })
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        guard !measurement.synthetic else { throw RunContractError.invalidIdentity }
        let evidence = HandoffEvidence(store: store, report: measurement)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(evidence).write(to: store.directory.appendingPathComponent("handoff.json"), options: .atomic)
        return try finish(evidence.outcome, "Sequential inputs: \(evidence.finding.rawValue). " +
            "The lab did not test simultaneous capture, microphone identity, or playback.")
    }

    private static func runCaptureControl(
        operation: CaptureOperation, inventory: () throws -> [Endpoint],
        timedOut: () -> Bool, cancelled: () -> Bool, event: (String, String) throws -> Void,
        finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        let store = operation.store
        guard let permission = operation.permission else { throw RunContractError.invalidIdentity }
        guard permission.status == .authorized else { return try finish(.pending, permission.nextAction) }
        guard let selectionJSON = store.request.selectionJSON else { throw RunContractError.invalidIdentity }
        let report: IndependentCaptureReport
        do {
            let selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
            let endpoints = try selection.resolve(in: inventory())
            if ["capture-control-staged", "capture-control-identity"].contains(store.request.command)
                || StagedOrder(command: store.request.command) != nil
            {
                return try runStagedCapture(
                    store: store, endpoints: endpoints, timedOut: timedOut,
                    cancelled: cancelled, event: event, finish: finish)
            }
            if store.request.command == "capture-control-handoff" {
                return try runHandoffCapture(
                    store: store, endpoints: endpoints, timedOut: timedOut,
                    cancelled: cancelled, event: event, finish: finish)
            }
            let key = store.request.command == "capture-control-a" ? "aInput" : "bInput"
            guard let endpoint = endpoints[key] else { throw RunContractError.invalidIdentity }
            report = try (operation.collect ?? IndependentCapture.run)(
                endpoint.uid, store.request.durationSeconds,
                { try event("progress", "independent capture") }, { cancelled() || timedOut() })
        } catch let blocked as RouteIsolation.Blocked {
            return try finish(.pending, blocked.rawValue)
        } catch IndependentCapture.Problem.cancelled {
            return try finish(
                timedOut() ? .timedOut : .cancelled,
                timedOut() ? "Worker deadline expired" : "Cancelled")
        } catch IndependentCapture.Problem.unavailable(let uid) {
            if ["capture-control-handoff", "capture-control-staged", "capture-control-identity"].contains(
                store.request.command) || StagedOrder(command: store.request.command) != nil
            {
                return try finish(.pending, "The selected input stopped or was unavailable. The lab ended the trial.")
            }
            return try finish(.pending, "Connect the selected endpoint: \(uid)")
        } catch IndependentCapture.Problem.unsupportedFormat(let detail) {
            return try finish(.failed, "Unsupported capture format: \(detail)")
        } catch Selection.Problem.unavailable(let uid) {
            return try finish(.pending, "Connect the selected endpoint: \(uid)")
        } catch is Selection.Problem {
            return try finish(.invalid, "Invalid selected endpoints")
        } catch is DecodingError {
            return try finish(.invalid, "Invalid selected endpoints")
        }
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(
            to: store.directory.appendingPathComponent("independent-capture.json"), options: .atomic)
        if report.frames == 0 {
            return try finish(.failed, "No capture frames were measured")
        }
        if report.nonzeroSamples == 0 {
            return try finish(
                .pending, "Capture contained only zero samples; headset hardware failure is not established")
        }
        return try finish(
            .passed, "Nonzero samples measured by independent capture; other hardware gates were not tested")
    }

}

extension Worker {
    private static func runSilent(
        store: RunStore, permission: PermissionSnapshot?, inventory: () throws -> [Endpoint],
        timedOut: () -> Bool, cancelled: () -> Bool, event: (String, String) throws -> Void,
        finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        guard let order = SilentEvidence.order(command: store.request.command),
            let permission, let data = store.request.selectionJSON
        else {
            throw RunContractError.invalidIdentity
        }
        guard permission.status == .authorized else { return try finish(.pending, permission.nextAction) }
        let endpoints: [String: Endpoint]
        do {
            endpoints = try JSONDecoder().decode(Selection.self, from: data).resolve(in: inventory())
        } catch Selection.Problem.unavailable {
            return try finish(.pending, "Connect the selected endpoints.")
        } catch {
            return try finish(.invalid, "Invalid selected endpoints.")
        }
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        return try runSilentMeasured(
            store: store, endpoints: endpoints, order: order, timedOut: timedOut,
            cancelled: cancelled, event: event, finish: finish)
    }

    private static func runSilentMeasured(
        store: RunStore, endpoints: [String: Endpoint], order: StagedOrder,
        timedOut: () -> Bool, cancelled: () -> Bool, event: (String, String) throws -> Void,
        finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        let measurement: SilentMeasurement
        do {
            measurement = try silentWithPanel(
                endpoints: endpoints, order: order, timedOut: timedOut,
                cancelled: cancelled, event: event)
        } catch RunContractError.invalidIdentity {
            return try finish(.invalid, "Select two Bluetooth headsets with mono inputs and separate outputs.")
        } catch SilentRoutes.Blocked.selection {
            return try finish(.invalid, "Select two Bluetooth headsets with mono inputs and separate outputs.")
        } catch IndependentCapture.Problem.cancelled {
            return try finish(
                timedOut() ? .timedOut : .cancelled,
                timedOut() ? "Worker deadline expired" : "Cancelled")
        } catch {
            if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
            if cancelled() { return try finish(.cancelled, "Cancelled") }
            return try finish(.error, "Silent playback diagnostic could not start.")
        }
        guard !measurement.synthetic, measurement.order == order else { throw RunContractError.invalidIdentity }
        try SilentEvidence(
            runID: store.request.runID, requestHash: store.manifest.requestHash,
            measurement: measurement
        ).save(store: store)
        return try finish(
            measurement.outcome,
            "Silent playback transport only; physical destinations and other hardware gates were not tested.")
    }

    private static func silentWithPanel(
        endpoints: [String: Endpoint], order: StagedOrder,
        timedOut: () -> Bool, cancelled: () -> Bool, event: (String, String) throws -> Void
    ) throws -> SilentMeasurement {
        var panel: IdentityPanel?
        defer { panel?.close() }
        do {
            return try SilentTrial.live(
                endpoints: endpoints, order: order,
                event: { name, detail in
                    if name == "silentStage", detail == "anchor" {
                        guard !cancelled() && !timedOut() else { throw IndependentCapture.Problem.cancelled }
                        panel = try IdentityPanel(silentOrder: order)
                    }
                    try event(name, detail)
                    if panel?.cancelled() == true {
                        if name == "stopped" { try? panel?.show(name: name, detail: detail) }
                        if ["stopped", "settling", "idle", "incident"].contains(name) { return }
                        throw IndependentCapture.Problem.cancelled
                    }
                    try panel?.show(name: name, detail: detail)
                },
                cancelled: { cancelled() || timedOut() || (panel?.cancelled() ?? false) })
        } catch {
            if panel?.cancelled() == true { throw IndependentCapture.Problem.cancelled }
            throw error
        }
    }
}

extension Worker {
    private static func runAggregate(
        operation: AggregateOperation, inventory: () throws -> [Endpoint],
        timedOut: () -> Bool, cancelled: () -> Bool, event: (String, String) throws -> Void,
        finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        guard let permission = operation.permission else { throw RunContractError.invalidIdentity }
        guard permission.status == .authorized else { return try finish(.pending, permission.nextAction) }
        guard let selectionJSON = operation.store.request.selectionJSON else { throw RunContractError.invalidIdentity }
        let report: AggregateReport
        let first: Endpoint
        let second: Endpoint
        do {
            let selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
            let endpoints = try selection.resolve(in: inventory())
            guard let selectedFirst = endpoints["aInput"], let selectedSecond = endpoints["bInput"],
                  selectedFirst.uid != selectedSecond.uid else {
                return try finish(.invalid, "Invalid selected inputs")
            }
            first = selectedFirst
            second = selectedSecond
            let collect = operation.collect ?? { first, second, event, cancelled in
                try AggregateCapture.run(first: first, second: second, onEvent: event, cancelled: cancelled)
            }
            report = try collect(first, second, event, { cancelled() || timedOut() })
        } catch IndependentCapture.Problem.cancelled {
            return try finish(timedOut() ? .timedOut : .cancelled,
                              timedOut() ? "Worker deadline expired" : "Cancelled")
        } catch IndependentCapture.Problem.unsupportedFormat(let detail) {
            return try finish(.failed, "Unsupported capture format: \(detail)")
        } catch Selection.Problem.unavailable(let uid) {
            return try finish(.pending, "Connect the selected endpoint: \(uid)")
        } catch is Selection.Problem {
            return try finish(.invalid, "Invalid selected endpoints")
        } catch is DecodingError {
            return try finish(.invalid, "Invalid selected endpoints")
        } catch {
            return try finish(.error, "Aggregate capture failed: \(error)")
        }
        guard !report.synthetic, report.firstUID == first.uid, report.secondUID == second.uid,
              report.microphoneIndependence == .notTested,
              report.windows.allSatisfy({ $0.first.uid == first.uid && $0.second.uid == second.uid }) else {
            throw RunContractError.invalidIdentity
        }
        if report.cleanupVerified {
            if cancelled() { return try finish(.cancelled, "Cancelled") }
            if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(
            to: operation.store.directory.appendingPathComponent("aggregate.json"), options: .atomic)
        return try finish(report.outcome, report.limitations.joined(separator: "; "))
    }

    private static func runTransition(
        operation: TransitionOperation, inventory: () throws -> [Endpoint],
        timedOut: () -> Bool, cancelled: () -> Bool, event: (String, String) throws -> Void,
        finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        guard let permission = operation.permission else { throw RunContractError.invalidIdentity }
        guard permission.status == .authorized else { return try finish(.pending, permission.nextAction) }
        guard let selectionJSON = operation.store.request.selectionJSON else { throw RunContractError.invalidIdentity }
        let report: TransitionReport
        do {
            let selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
            let endpoints = try selection.resolve(in: inventory())
            guard let first = endpoints["aInput"], let second = endpoints["bInput"],
                  first.uid != second.uid else { return try finish(.invalid, "Invalid selected inputs") }
            let collect = operation.collect ?? { first, second, duration, event, cancelled in
                try TransitionCapture.run(firstUID: first, secondUID: second, duration: duration,
                                          onEvent: event, cancelled: cancelled)
            }
            report = try collect(first.uid, second.uid, operation.store.request.durationSeconds,
                                 event, { cancelled() || timedOut() })
        } catch IndependentCapture.Problem.cancelled {
            return try finish(timedOut() ? .timedOut : .cancelled,
                              timedOut() ? "Worker deadline expired" : "Cancelled")
        } catch IndependentCapture.Problem.unavailable(let uid) {
            return try finish(.pending, "Connect the selected endpoint: \(uid)")
        } catch IndependentCapture.Problem.unsupportedFormat(let detail) {
            return try finish(.failed, "Unsupported capture format: \(detail)")
        } catch Selection.Problem.unavailable(let uid) {
            return try finish(.pending, "Connect the selected endpoint: \(uid)")
        } catch is Selection.Problem {
            return try finish(.invalid, "Invalid selected endpoints")
        } catch is DecodingError {
            return try finish(.invalid, "Invalid selected endpoints")
        } catch {
            return try finish(.error, "Transition capture failed: \(error)")
        }
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        guard !report.synthetic else { throw RunContractError.invalidIdentity }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(
            to: operation.store.directory.appendingPathComponent("transition.json"), options: .atomic)
        return try finish(report.outcome, report.limitations.joined(separator: "; "))
    }

    private static func runDualCapture(
        operation: DualOperation, inventory: () throws -> [Endpoint],
        timedOut: () -> Bool, cancelled: () -> Bool, event: (String, String) throws -> Void,
        finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32 {
        guard let permission = operation.permission else { throw RunContractError.invalidIdentity }
        guard permission.status == .authorized else { return try finish(.pending, permission.nextAction) }
        guard let selectionJSON = operation.store.request.selectionJSON else { throw RunContractError.invalidIdentity }
        let report: DualCaptureReport
        do {
            let selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
            let endpoints = try selection.resolve(in: inventory())
            guard let first = endpoints["aInput"], let second = endpoints["bInput"],
                  first.uid != second.uid else { return try finish(.invalid, "Invalid selected inputs") }
            if let collect = operation.collect {
                report = try collect(first.uid, second.uid, operation.store.request.durationSeconds,
                                     event, { cancelled() || timedOut() })
            } else {
                report = try DualCapture.run(endpoints: endpoints, duration: operation.store.request.durationSeconds,
                                             onEvent: event, cancelled: { cancelled() || timedOut() })
            }
        } catch IndependentCapture.Problem.cancelled {
            return try finish(timedOut() ? .timedOut : .cancelled,
                              timedOut() ? "Worker deadline expired" : "Cancelled")
        } catch IndependentCapture.Problem.unavailable(let uid) {
            return try finish(.pending, "Connect the selected endpoint: \(uid)")
        } catch IndependentCapture.Problem.unsupportedFormat(let detail) {
            return try finish(.failed, "Unsupported capture format: \(detail)")
        } catch Selection.Problem.unavailable(let uid) {
            return try finish(.pending, "Connect the selected endpoint: \(uid)")
        } catch is Selection.Problem {
            return try finish(.invalid, "Invalid selected endpoints")
        } catch is DecodingError {
            return try finish(.invalid, "Invalid selected endpoints")
        } catch {
            return try finish(.error, "Dual capture failed: \(error)")
        }
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(
            to: operation.store.directory.appendingPathComponent("dual-capture.json"), options: .atomic)
        return try finish(report.outcome, report.limitations.joined(separator: "; "))
    }

    private static func advanceDoctor(running: Bool, sequence: inout UInt64,
                                      sleep: (TimeInterval) -> Void,
                                      heartbeat: (UInt64, String) throws -> Void) throws {
        if running {
            sequence += 1
            try heartbeat(sequence, "running")
        } else {
            sleep(0.1)
        }
    }

    private static func runDoctor(timing: DoctorTiming,
                                  monotonic: () -> TimeInterval, cancelled: () -> Bool,
                                  advance: (Bool) throws -> Void,
                                  finish: (RunOutcome, String) throws -> Int32) throws -> Int32 {
        let observedStart = monotonic()
        while true {
            if cancelled() { return try finish(.cancelled, "Cancelled") }
            if monotonic() >= timing.deadline { return try finish(.timedOut, "Worker deadline expired") }
            try advance(true)
            if monotonic() - timing.start >= timing.duration, monotonic() - observedStart >= 0.25 {
                return try finish(.passed, "Doctor completed; hardware gates not tested")
            }
            try advance(false)
        }
    }

    private static func validateCommand(_ request: RunRequest) throws {
        guard RunStore.validDuration(request.durationSeconds, command: request.command) else {
            throw RunContractError.invalidDuration
        }
        let command = request.command
        guard
            [
                "doctor", "permission", "authorize", "listen", "probe", "capture-control-a", "capture-control-b",
                "capture-control-both", "capture-control-transition", "capture-control-aggregate",
                "capture-control-handoff", "capture-control-staged", "capture-control-identity"
            ].contains(command) || StagedOrder(command: command) != nil || SilentEvidence.order(command: command) != nil
                || VoiceEvidence.supports(command) || OutputMode(command: command) != nil
                || RecoveryScenario(command: command) != nil || BluetoothOperation.supports(command)
        else {
            throw RunContractError.invalidIdentity
        }
    }

    private static func captureCommand(_ command: String) -> Bool {
        [
            "capture-control-a", "capture-control-b", "capture-control-handoff",
            "capture-control-staged", "capture-control-identity"
        ].contains(command)
            || StagedOrder(command: command) != nil
    }

    private static func captureEvent(store: RunStore, name: String, detail: String) throws {
        if ["capture-control-handoff", "capture-control-staged", "capture-control-identity"].contains(
            store.request.command) || StagedOrder(command: store.request.command) != nil
        {
            try store.appendEvent(name: name, detail: detail)
        }
    }

    private static func runMultiCapture(
        operation: MultiCapture, inventory: () throws -> [Endpoint],
        timedOut: () -> Bool, cancelled: () -> Bool, event: (String, String) throws -> Void,
        captureProgress: (String, String) throws -> Void, finish: (RunOutcome, String) throws -> Int32
    ) throws -> Int32? {
        let store = operation.store
        let permission = operation.permission
        switch store.request.command {
        case "probe":
            return try runProbe(
                operation: ProbeOperation(store: store, permission: permission, collect: operation.probe),
                timedOut: timedOut, cancelled: cancelled, event: event, finish: finish)
        case "capture-control-aggregate":
            return try runAggregate(
                operation: AggregateOperation(store: store, permission: permission, collect: operation.aggregate),
                inventory: inventory, timedOut: timedOut, cancelled: cancelled, event: event, finish: finish)
        case "capture-control-transition":
            return try runTransition(
                operation: TransitionOperation(store: store, permission: permission, collect: operation.transition),
                inventory: inventory, timedOut: timedOut, cancelled: cancelled, event: event, finish: finish)
        case "capture-control-both":
            return try runDualCapture(
                operation: DualOperation(store: store, permission: permission, collect: operation.dual),
                inventory: inventory, timedOut: timedOut, cancelled: cancelled, event: event, finish: finish)
        default:
            guard captureCommand(store.request.command) else { return nil }
            return try runCaptureControl(
                operation: CaptureOperation(store: store, permission: permission, collect: operation.capture),
                inventory: inventory, timedOut: timedOut, cancelled: cancelled, event: captureProgress, finish: finish)
        }
    }

    private static func writeHeartbeat(store: RunStore, sequence: UInt64, progress: String) throws {
        try store.writeHeartbeat(
            RunHeartbeat(
                request: store.request, requestHash: store.manifest.requestHash,
                workerPID: getpid(), sequence: sequence, progress: progress))
    }

    private static func startCollection(
        store: RunStore, monotonic: () -> TimeInterval, heartbeat: (UInt64, String) throws -> Void
    ) throws -> TimeInterval {
        try store.appendEvent(name: "started", detail: "Worker acquired hardware lease")
        let start = monotonic()
        try heartbeat(2, "collecting")
        return start
    }

    private static func needsWallTime(command: String, recovery: Bool) -> Bool {
        recovery || ArbiterMode(rawValue: command) != nil || ["connect-b", "listen"].contains(command)
    }

    static func execute(
        store: RunStore, now: @escaping () -> Date,
        monotonic: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        deadline: TimeInterval? = nil, sleep: (TimeInterval) -> Void,
        acquire: () throws -> (() -> Void), collect: () throws -> Data,
        collectPermission: ((String, TimeInterval, () -> Bool) throws -> PermissionSnapshot?)? = nil,
        collectProbe: ProbeCollector? = nil,
        captureInventory: @escaping () throws -> [Endpoint] = inventory,
        collectCapture: ((String, Double, () throws -> Void, () -> Bool) throws -> IndependentCaptureReport)? = nil,
        collectDual: DualCollector? = nil,
        collectTransition: TransitionCollector? = nil,
        collectAggregate: AggregateCollector? = nil,
        collectVoice: VoiceCollector? = nil,
        collectOutput: OutputCollector? = nil,
        collectRecovery: RecoveryCollector? = nil,
        bluetoothAuthorize: BluetoothAuthorization? = nil,
        aacpChannel: AACPChannelOperation? = nil,
        connectB: ConnectBOperation? = nil,
        arbiter: ArbiterOperation? = nil
    ) throws -> Int32 {
        let request = store.request
        try validateCommand(request)
        let recovery = RecoveryScenario(command: request.command)
        let checkWallTime = needsWallTime(command: request.command, recovery: recovery != nil)
        if VoiceEvidence.supports(request.command) || checkWallTime { try VoiceRunState.claim(store: store) }
        let deadline = deadline ?? (monotonic() + max(0, request.deadline.timeIntervalSince(now())))
        func timedOut() -> Bool { monotonic() >= deadline || (checkWallTime && now() >= request.deadline) }
        var release: (() -> Void)?
        func heartbeat(_ sequence: UInt64, _ progress: String) throws {
            try writeHeartbeat(store: store, sequence: sequence, progress: progress)
        }
        func finish(_ outcome: RunOutcome, _ detail: String) throws -> Int32 {
            try Worker.finish(store: store, release: &release, outcome: outcome, detail: detail)
        }
        func cancelled() -> Bool { isCancelled(store: store) }
        try heartbeat(1, "starting")
        switch try acquireLease(
            acquire: acquire, sleep: sleep, cancelled: cancelled,
            timedOut: timedOut)
        {
        case .acquired(let leaseRelease): release = leaseRelease
        case .cancelled: return try finish(.cancelled, "Cancelled")
        case .timedOut: return try finish(.timedOut, "Worker deadline expired")
        }
        defer { release?() }
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        let start = try startCollection(store: store, monotonic: monotonic, heartbeat: heartbeat)
        var sequence: UInt64 = 2
        func event(_ name: String, _ detail: String) throws {
            try store.appendEvent(name: name, detail: detail)
            sequence += 1
            try heartbeat(sequence, detail)
        }
        if BluetoothOperation.supports(request.command) {
            return try BluetoothOperation(
                store: store, start: start, deadline: deadline,
                authorize: bluetoothAuthorize, channel: aacpChannel, connectB: connectB, arbiter: arbiter
            ).run(monotonic: monotonic, cancelled: cancelled, timedOut: timedOut, heartbeat: heartbeat, finish: finish)
        }
        try collectDoctor(store: store, collect: collect)
        let outputMode = OutputMode(command: request.command)
        let permissionSnapshot =
            try outputMode?.usesMicrophones == false
            ? nil
            : collectPermissions(
                store: store, deadline: deadline, cancelled: cancelled,
                collect: collectPermission)
        if cancelled() { return try finish(.cancelled, "Cancelled") }
        if timedOut() { return try finish(.timedOut, "Worker deadline expired") }
        if request.command == "listen" {
            return try ListeningOperation(store: store, permission: permissionSnapshot).run(
                inventory: captureInventory, timedOut: timedOut, cancelled: cancelled, event: event, finish: finish)
        }
        if let recovery {
            let fence = RecoveryShutdownFence()
            guardRecoveryLease(&release, fence: fence)
            return try RecoveryOperation(
                store: store, scenario: recovery, permission: permissionSnapshot, collect: collectRecovery,
                fence: fence
            ).run(inventory: captureInventory, timedOut: timedOut, cancelled: cancelled, event: event, finish: finish)
        }
        if outputMode != nil || VoiceEvidence.supports(request.command) {
            return try VoiceOperation(
                store: store, permission: permissionSnapshot, collect: collectVoice,
                outputMode: outputMode, collectOutput: collectOutput
            ).run(
                inventory: captureInventory, timedOut: { monotonic() >= deadline },
                cancelled: cancelled, event: event, finish: finish)
        }
        if SilentEvidence.order(command: request.command) != nil {
            return try runSilent(
                store: store, permission: permissionSnapshot, inventory: captureInventory,
                timedOut: { monotonic() >= deadline }, cancelled: cancelled,
                event: event, finish: finish)
        }
        let multi = MultiCapture(
            store: store, permission: permissionSnapshot, probe: collectProbe,
            capture: collectCapture, dual: collectDual,
            transition: collectTransition, aggregate: collectAggregate)
        if let result = try runMultiCapture(
            operation: multi, inventory: captureInventory, timedOut: { monotonic() >= deadline },
            cancelled: cancelled, event: event,
            captureProgress: { name, detail in
                try captureEvent(store: store, name: name, detail: detail)
                sequence += 1
                try heartbeat(sequence, detail)
            }, finish: finish)
        {
            return result
        }
        if request.command != "doctor" {
            return try permissionOutcome(permissionSnapshot, finish: finish)
        }
        return try runDoctor(
            timing: DoctorTiming(duration: request.durationSeconds, start: start, deadline: deadline),
            monotonic: monotonic, cancelled: cancelled,
            advance: { running in
                try advanceDoctor(running: running, sequence: &sequence, sleep: sleep, heartbeat: heartbeat)
            }, finish: finish)
    }
}
