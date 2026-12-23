import AppKit
import CryptoKit
import Darwin
import Foundation

// The wire contains measurements, not evidence that a particular transport carried them.
struct RecordingEvent: Decodable {
    let id: String
    let pid: Int32
    let timestamp: Double
    let phase: String
    let granted: Bool?
    let inputMatch: Bool?
    let outputMatch: Bool?
    let strict: Bool?
    let rate: Double?
    let supported: String?
    let enabled: String?
    let hfpLabel: Bool?
    let index: Int?
    let frames: Int?
    let nonzero: Int?
    let channels: Int?
    let deactivated: Bool?
    let complete: Bool?
    let reason: String?
    let seconds: Double?

    enum CodingKeys: String, CodingKey {
        case id, pid, phase, granted, inputMatch, outputMatch, strict, rate, supported, enabled
        case hfpLabel, index, frames, nonzero, channels, deactivated, complete, reason, seconds
        case timestamp = "t"
    }
}

struct RecordingWire {
    let id: String
    let authorize: Bool
    let launched: Double
    var permissionOnly = false
    var pid: Int32?
    var stage = 0
    var windows = 0
    var signal = false
    var ended = false
    var lastTime: Double = 0
    var granted = false

    mutating func accept(_ line: String, now: Double) throws {
        guard line.hasPrefix("R32 "), let data = String(line.dropFirst(4)).data(using: .utf8),
              let event = try? JSONDecoder().decode(RecordingEvent.self, from: data),
              event.id == id, event.pid > 1, event.timestamp.isFinite,
              event.timestamp >= launched - 1, event.timestamp <= now + 1, event.timestamp >= lastTime,
              pid == nil || pid == event.pid, !ended else { throw RunContractError.invalidIdentity }
        pid = event.pid
        lastTime = event.timestamp
        switch event.phase {
        case "permission":
            guard stage == 0, let value = event.granted else { throw RunContractError.invalidIdentity }
            granted = value
            stage = 1
            if authorize || (permissionOnly && !value) { ended = true }
        case "verified":
            guard permissionOnly, !authorize, stage == 1, granted else { throw RunContractError.invalidIdentity }
            stage = 2
            ended = true
        case "active", "first", "steady":
            let expected = ["active", "first", "steady"]
            guard !authorize, !permissionOnly, granted, (1...3).contains(stage), event.phase == expected[stage - 1],
                  event.inputMatch == true, event.outputMatch == true, event.strict == true,
                  let rate = event.rate, rate.isFinite, rate > 0,
                  let supported = event.supported, ["true", "false", "absent"].contains(supported),
                  let enabled = event.enabled, ["true", "false", "absent"].contains(enabled),
                  event.hfpLabel != nil else { throw RunContractError.invalidIdentity }
            stage += 1
        case "window":
            guard !authorize, !permissionOnly, (2...4).contains(stage), event.index == windows,
                  let frames = event.frames, frames >= 0, let channels = event.channels, channels > 0,
                  let nonzero = event.nonzero, nonzero >= 0,
                  frames <= Int.max / channels, nonzero <= frames * channels,
                  let rate = event.rate, rate.isFinite, rate > 0 else { throw RunContractError.invalidIdentity }
            windows += 1
            signal = signal || nonzero > 0
        case "end":
            if !authorize, !permissionOnly, stage == 1, !granted, event.deactivated == true,
               event.complete == false, event.reason == "permission_denied", event.seconds == 0 {
                ended = true
                return
            }
            guard !authorize, !permissionOnly, stage == 4, windows > 0, event.deactivated == true,
                  event.complete == true, event.reason == "complete",
                  let seconds = event.seconds, seconds.isFinite, seconds > 0, seconds <= 3.25 else {
                throw RunContractError.invalidIdentity
            }
            ended = true
        default: throw RunContractError.invalidIdentity
        }
    }
}

public enum RecordingGate {
    private static let roles = ["aInput", "aOutput", "bInput", "bOutput"]
    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func matchesBuild(_ data: Data, expectedHash: String) -> Bool {
        digest(data) == expectedHash
    }

    static func handshakeReady(granted: Bool, identityMatched: Bool, idle: Bool,
                               cancelled: Bool, alreadySent: Bool) -> Bool {
        granted && identityMatched && idle && !cancelled && !alreadySent
    }

    private static func appExecutable(_ app: URL) throws -> URL {
        let canonical = app.standardizedFileURL.resolvingSymlinksInPath()
        let inner = app.appendingPathComponent("Wrapper/Probe.app")
        let executable = inner.appendingPathComponent("Probe")
        guard app.path.hasPrefix("/"), app.path == canonical.path, app.pathExtension == "app",
              app.appendingPathComponent("WrappedBundle").resolvingSymlinksInPath().path == inner.path,
              Bundle(url: inner)?.bundleIdentifier == "local.intercom.r25.ipad",
              Bundle(url: inner)?.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == "Probe",
              FileManager.default.isExecutableFile(atPath: executable.path),
              executable.resolvingSymlinksInPath().path == executable.path else {
            throw RunContractError.invalidIdentity
        }
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--strict", inner.path]
        verify.standardOutput = FileHandle.nullDevice
        verify.standardError = FileHandle.nullDevice
        try verify.run()
        verify.waitUntilExit()
        guard verify.terminationStatus == 0 else { throw RunContractError.invalidIdentity }
        return executable
    }

    private static func cancelled(_ store: RunStore) -> Bool {
        guard let data = try? Data(contentsOf: store.directory.appendingPathComponent("cancel.json")),
              let cancel = try? JSONDecoder().decode(Cancellation.self, from: data) else { return false }
        return cancel.runID == store.request.runID && cancel.token == store.request.token
    }

    static func sameRoutes(_ initial: [String: Endpoint], _ current: [String: Endpoint]) -> Bool {
        roles.allSatisfy { role in
            guard let original = initial[role], let current = current[role] else { return false }
            return original.uid == current.uid && original.deviceID == current.deviceID && current.isBluetooth
        }
    }

    private static func sameRoutes(_ selection: Selection, _ initial: [String: Endpoint]) throws -> Bool {
        sameRoutes(initial, try selection.resolve(in: inventory()))
    }

    static func defaultsMatch(_ defaults: AudioDefaults, input: Endpoint, output: Endpoint) -> Bool {
        defaults.input == input.deviceID && defaults.output == output.deviceID
    }

    private static func idle(_ endpoints: [Endpoint]) throws -> Bool {
        for endpoint in endpoints where try !endpoint.isIdle() { return false }
        return true
    }

    public enum Problem: Error {
        case invalidDirectory, invalidSelection, invalidApp, selectedHeadsets, defaultMismatch
    }

    public static func run(authorize: Bool, permissionOnly: Bool = false,
                           selectionJSON: Data, app: URL, directory: URL) throws -> RunOutcome {
        guard !(authorize && permissionOnly) else { throw RunContractError.invalidIdentity }
        guard directory.path.hasPrefix("/"), directory.path == directory.standardizedFileURL.path,
              directory.deletingLastPathComponent().path ==
                directory.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path else {
            throw Problem.invalidDirectory
        }
        let selection: Selection
        do {
            selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
            try AACPDiagnostic.validate(selection)
        } catch { throw Problem.invalidSelection }
        let reservation = try HardwareLease.acquireReservation()
        defer { reservation.release() }
        let lease = try HardwareLease.acquire()
        defer { lease.release() }
        let executable: URL
        do { executable = try appExecutable(app) } catch { throw Problem.invalidApp }
        let build = try Data(contentsOf: executable)
        let devices = try inventory()
        let selected = try selection.resolve(in: devices)
        guard roles.allSatisfy({ selected[$0]?.isBluetooth == true }),
              let aInput = selected["aInput"], let aOutput = selected["aOutput"],
              let bInput = selected["bInput"], let bOutput = selected["bOutput"],
              Set([aInput.deviceID, aOutput.deviceID]).isDisjoint(with: Set([bInput.deviceID, bOutput.deviceID])) else {
            throw Problem.selectedHeadsets
        }
        let defaults = try audioDefaults()
        guard defaultsMatch(defaults, input: aInput, output: aOutput) else { throw Problem.defaultMismatch }
        let store = try RunStore.create(
            directory: directory,
            command: authorize ? "recording-authorize" : (permissionOnly ? "recording-permission" : "recording-once"),
            selectionJSON: selectionJSON, inventory: devices, build: build, durationSeconds: authorize ? 60 : 3,
            environment: ["aInputID": String(aInput.deviceID), "aOutputID": String(aOutput.deviceID)]
        )
        return try Supervisor(authorize: authorize, permissionOnly: permissionOnly,
                              app: app, executable: executable, selection: selection,
                              selected: selected, defaults: defaults, store: store).run()
    }

}

private extension RecordingGate {
    final class Supervisor {
        let authorize: Bool
        let permissionOnly: Bool
        let app: URL
        let executable: URL
        let selection: Selection
        let selected: [String: Endpoint]
        let defaults: AudioDefaults
        let store: RunStore
        var sequence: UInt64 = 0
        var process: Process?
        var verifiedPID: Int32?
        var verifiedLaunch: Date?
        var verifiedImage: URL?
        var observedPID: Int32?
        var sawBundle = false
        var sawLaunch = false
        var imageHashMatch: Bool?
        var handshakeSent = false
        var launchedAt: Double?
        var completedWithoutLivePID = false

        init(authorize: Bool, permissionOnly: Bool, app: URL, executable: URL, selection: Selection,
             selected: [String: Endpoint], defaults: AudioDefaults, store: RunStore) {
            self.authorize = authorize
            self.permissionOnly = permissionOnly
            self.app = app
            self.executable = executable
            self.selection = selection
            self.selected = selected
            self.defaults = defaults
            self.store = store
        }

        func pulse(_ progress: String) throws {
            sequence += 1
            try store.writeHeartbeat(RunHeartbeat(request: store.request, requestHash: store.manifest.requestHash,
                                                  workerPID: getpid(), sequence: sequence, progress: progress))
        }

        func pause(_ seconds: TimeInterval = 0.1) {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
        }

        func validRoutes(allIdle: Bool, requireIdle: Bool = true) throws -> Bool {
            guard try audioDefaults() == defaults, try RecordingGate.sameRoutes(selection, selected) else { return false }
            guard requireIdle else { return true }
            let keys = allIdle ? RecordingGate.roles : ["bInput", "bOutput"]
            return try RecordingGate.idle(keys.compactMap { selected[$0] })
        }

        func stableIdle(checkCancel: Bool) -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + 8
            var since: TimeInterval?
            while ProcessInfo.processInfo.systemUptime < deadline {
                if checkCancel && RecordingGate.cancelled(store) { return false }
                // One inventory per sample; a busy route resets the continuous idle interval.
                do {
                    guard try validRoutes(allIdle: true, requireIdle: false) else { return false }
                    if try RecordingGate.idle(RecordingGate.roles.compactMap({ selected[$0] })) {
                        let now = ProcessInfo.processInfo.systemUptime
                        if since == nil { since = now }
                        if now - since! >= 3 { return true }
                    } else { since = nil }
                } catch { return false }
                try? pulse("idle-check")
                pause()
            }
            return false
        }

        func run() throws -> RunOutcome {
            var result: (RunOutcome, String)
            do {
                try pulse("preflight")
                try store.appendEvent(name: "preflight", detail: "Checking selected routes and defaults")
                if !stableIdle(checkCancel: true) {
                    result = RecordingGate.cancelled(store) ? (.cancelled, "Cancelled during preflight") :
                        (.failed, "Selected routes did not remain idle with unchanged defaults")
                } else if RecordingGate.digest(try Data(contentsOf: executable)) != store.request.buildHash {
                    result = (.failed, "Probe executable changed before launch")
                } else {
                    result = try launch()
                }
            } catch {
                result = RecordingGate.cancelled(store) ? (.cancelled, "Cancelled") : (.error, "Recording supervisor failed")
            }
            if process != nil { result = cleanup(result) }
            if process != nil {
                let hashStatus = imageHashMatch.map { $0 ? "true" : "false" } ?? "absent"
                try store.appendEvent(name: "identity",
                                      detail: "bundleMatch=\(sawBundle) launchTimeMatch=\(sawLaunch) "
                                        + "imageHashMatch=\(hashStatus) wirePIDMatch=\(verifiedPID != nil && verifiedPID == observedPID)")
            }
            try store.appendEvent(name: "finished", detail: result.1)
            try pulse("finished")
            try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                            complete: true, outcome: result.0, limitations: [result.1]))
            return result.0
        }

        func launch() throws -> (RunOutcome, String) {
            let stdout = store.directory.appendingPathComponent("probe.log")
            let stderr = store.directory.appendingPathComponent("probe.err")
            guard FileManager.default.createFile(atPath: stdout.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  FileManager.default.createFile(atPath: stderr.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                  let input = selected["aInput"], let output = selected["aOutput"] else {
                throw RunContractError.invalidPath
            }
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: "local.intercom.r25.ipad")
                .contains(where: { !$0.isTerminated }) else {
                return (.failed, "A recording probe is already running")
            }
            guard !RecordingGate.cancelled(store) else { return (.cancelled, "Cancelled before launch") }
            guard try validRoutes(allIdle: true) else { return (.failed, "Routes or defaults changed before launch") }
            let expiry = Int(Date().timeIntervalSince1970) + 8
            let mode = authorize ? "authorize" : (permissionOnly ? "permission" : "capture")
            let ticket = "r32=\(mode),\(store.request.runID),\(expiry),"
                + "\(RecordingGate.digest(Data(input.uid.utf8))),\(RecordingGate.digest(Data(output.uid.utf8)))"
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            child.arguments = ["-n", "-W", "--stdout", stdout.path, "--stderr", stderr.path, app.path, "--args", ticket]
            let launchTime = Date().timeIntervalSince1970
            try child.run()
            launchedAt = launchTime
            process = child
            return try monitor(child: child, stdout: stdout, launchTime: launchTime)
        }

        func sampleIdentity(wirePID: Int32?, launchTime: Double) throws {
            var candidates = NSRunningApplication.runningApplications(withBundleIdentifier: "local.intercom.r25.ipad")
            if let pid = wirePID ?? verifiedPID, let direct = NSRunningApplication(processIdentifier: pid),
               !candidates.contains(where: { $0.processIdentifier == pid }) {
                candidates.append(direct)
            }
            let bundleMatches = candidates.filter {
                !$0.isTerminated && $0.processIdentifier > 1 && $0.processIdentifier != getpid()
                    && $0.bundleIdentifier == "local.intercom.r25.ipad"
            }
            if !bundleMatches.isEmpty { sawBundle = true }
            let matches = bundleMatches.filter { $0.launchDate.map { $0.timeIntervalSince1970 >= launchTime } == true }
            if !matches.isEmpty { sawLaunch = true }
            guard matches.count <= 1 else { throw RunContractError.invalidIdentity }
            guard let candidate = matches.first, let started = candidate.launchDate,
                  let image = candidate.executableURL?.resolvingSymlinksInPath().standardizedFileURL else { return }
            if let verifiedPID {
                guard verifiedPID == candidate.processIdentifier, verifiedLaunch == started,
                      verifiedImage == image else { throw RunContractError.invalidIdentity }
            } else {
                guard let bytes = try? Data(contentsOf: image) else {
                    imageHashMatch = false
                    throw RunContractError.invalidIdentity
                }
                let match = RecordingGate.matchesBuild(bytes, expectedHash: store.request.buildHash)
                imageHashMatch = match
                guard match else { throw RunContractError.invalidIdentity }
                verifiedPID = candidate.processIdentifier
                verifiedLaunch = started
                verifiedImage = image
            }
            if let wirePID, wirePID != verifiedPID { throw RunContractError.invalidIdentity }
        }

        func readWire(_ url: URL, wire: inout RecordingWire, linesRead: inout Int, final: Bool) throws {
            let data = try Data(contentsOf: url)
            guard data.count <= 1_048_576, let text = String(data: data, encoding: .utf8),
                  !final || text.hasSuffix("\n") else { throw RunContractError.invalidIdentity }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            for line in lines.dropLast().dropFirst(linesRead) {
                try wire.accept(String(line), now: Date().timeIntervalSince1970)
                linesRead += 1
            }
        }

        func monitor(child: Process, stdout: URL, launchTime: Double) throws -> (RunOutcome, String) {
            var wire = RecordingWire(id: store.request.runID, authorize: authorize, launched: launchTime)
            wire.permissionOnly = permissionOnly
            var linesRead = 0
            var pidObservedAt: TimeInterval?
            var lastPulse: TimeInterval = 0
            let deadline = ProcessInfo.processInfo.systemUptime + (authorize ? 60 : 12)
            while child.isRunning {
                let now = ProcessInfo.processInfo.systemUptime
                if RecordingGate.cancelled(store) { return (.cancelled, "Cancellation requested") }
                if now >= deadline { return (.timedOut, "Recording probe deadline expired") }
                do {
                    try readWire(stdout, wire: &wire, linesRead: &linesRead, final: false)
                    observedPID = wire.pid
                    try sampleIdentity(wirePID: wire.pid, launchTime: launchTime)
                    if wire.pid != nil && verifiedPID == nil && pidObservedAt == nil { pidObservedAt = now }
                    if !authorize, wire.granted, let observed = pidObservedAt, verifiedPID == nil, now - observed >= 2 {
                        return (.failed, "Recording process identity could not be verified")
                    }
                    if !authorize && !handshakeSent && wire.granted && wire.stage >= 2 {
                        return (.failed, "Probe acted before supervisor verification")
                    }
                    let allIdle = !authorize && (!handshakeSent || permissionOnly)
                    guard try validRoutes(allIdle: allIdle, requireIdle: !authorize) else {
                        return (.failed, "Selected route, default, or participant B idle state changed")
                    }
                    let identityMatched = wire.pid != nil && wire.pid == verifiedPID && instanceAlive()
                    if !authorize && RecordingGate.handshakeReady(
                        granted: wire.granted, identityMatched: identityMatched, idle: true,
                        cancelled: RecordingGate.cancelled(store), alreadySent: handshakeSent
                    ), let pid = wire.pid {
                        guard kill(pid, SIGUSR2) == 0 else {
                            return (.failed, "Probe verification signal failed")
                        }
                        handshakeSent = true
                    }
                    if now - lastPulse >= 1 { try pulse("running"); lastPulse = now }
                } catch {
                    return (.failed, "Recording event or process identity was invalid")
                }
                pause()
            }
            do { try readWire(stdout, wire: &wire, linesRead: &linesRead, final: true) }
            catch { return (.failed, "Probe output was incomplete or invalid") }
            observedPID = wire.pid
            if let pid = wire.pid, let verifiedPID, pid != verifiedPID {
                return (.failed, "Recording process identity did not match")
            }
            if wire.ended && !wire.granted {
                completedWithoutLivePID = verifiedPID == nil
                return (.pending, "Microphone permission denied; authorize it before capture")
            }
            guard child.terminationStatus == 0, wire.ended, wire.granted else {
                return (.failed, "Probe exited without a complete successful recording")
            }
            guard authorize || (handshakeSent && verifiedPID != nil && verifiedPID == wire.pid) else {
                return (.failed, "Recording process identity or verification handshake was not confirmed")
            }
            completedWithoutLivePID = authorize && verifiedPID == nil
            if authorize { return (.passed, "Microphone permission granted") }
            if permissionOnly { return (.passed, "Microphone permission and probe identity verified; no capture") }
            return (.pending, wire.signal ? "Capture complete; transport and physical gates not established" :
                        "Capture complete but silent; transport inconclusive")
        }

        func instanceAlive() -> Bool {
            guard let pid = verifiedPID, let started = verifiedLaunch, let image = verifiedImage,
                  let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated,
                  running.bundleIdentifier == "local.intercom.r25.ipad", running.launchDate == started,
                  let current = running.executableURL?.resolvingSymlinksInPath().standardizedFileURL else {
                return false
            }
            return current == image
        }

        func cleanup(_ result: (RunOutcome, String)) -> (RunOutcome, String) {
            let awaitingPermission = authorize && (result.0 == .cancelled || result.0 == .timedOut)
            let stop = ProcessInfo.processInfo.systemUptime + 4
            var signalled = false
            while ProcessInfo.processInfo.systemUptime < stop {
                var identityUnambiguous = true
                if awaitingPermission, !signalled, let launchTime = launchedAt {
                    // A unique newly launched instance must match the executable, bundle and launch time.
                    do { try sampleIdentity(wirePID: observedPID, launchTime: launchTime) }
                    catch { identityUnambiguous = false }
                }
                if !signalled, identityUnambiguous, let pid = verifiedPID, instanceAlive() {
                    if observedPID == pid {
                        _ = kill(pid, SIGUSR1)
                        signalled = true
                    }
                }
                if process?.isRunning != true && !instanceAlive() && (!awaitingPermission || signalled) { break }
                pause()
            }
            if let child = process, child.isRunning { child.terminate() }
            try? store.appendEvent(name: "cleanup", detail: "Checking idle routes and defaults")
            let recovered = stableIdle(checkCancel: false)
            let stopped = verifiedPID != nil ? !instanceAlive() : completedWithoutLivePID && process?.isRunning == false
            guard recovered && stopped else {
                return (.failed, "\(result.1); probe exit, idle cleanup, or defaults not confirmed")
            }
            return result
        }
    }
}
