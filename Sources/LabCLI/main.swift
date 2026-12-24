import Darwin
import Foundation
import LabControl

let args = Array(CommandLine.arguments.dropFirst())
#if TRACK_TWO_BETA
if args.count == 2 && args[0] == "--worker" {
    do {
        exit(try Worker.run(requestPath: args[1]))
    } catch {
        FileHandle.standardError.write(Data("Track Two could not start or complete the session.\n".utf8))
        exit(5)
    }
}
if args.isEmpty && Bundle.main.bundleIdentifier == Controller.expectedBundleIdentifier
    && Bundle.main.bundleURL.pathExtension == "app" {
    exit(ListeningCommand.launch())
}
FileHandle.standardError.write(Data("Invalid launch arguments\n".utf8))
exit(4)
#else
let usage =
    "Usage: intercom-lab devices --json [--config FILE] | "
    + "doctor --json [--run-dir ABS] [--duration SECONDS] | permission --json [--run-dir ABS] | "
    + "authorize [--run-dir ABS] | bluetooth-authorize --run-dir ABS | "
    + "listen --config FILE --run-dir ABS_NEW_DIR | "
    + "aacp-channel --config FILE --run-dir ABS | aacp-connected --config FILE --run-dir ABS | "
    + "connect-b --confirm-connect-b --config FILE --run-dir ABS | "
    + "arbitrate-audio --confirm-arbitration --config FILE --run-dir ABS | "
    + "arbitrate-output --confirm-arbitration-output --config FILE --run-dir ABS | "
    + "arbitrate-hidden --confirm-arbitration-hidden --config FILE --run-dir ABS | "
    + "direct-hidden --confirm-direct-hidden --config FILE --run-dir ABS_NEW_DIR | "
    + "recording-authorize --config FILE --app ABS --run-dir ABS | "
    + "recording-permission --config FILE --app ABS --run-dir ABS | recording-once --config FILE --app ABS --run-dir ABS | "
    + "recording-analysis --r25 ABS_DIRECTORY | recording-analysis --run ABS_DIRECTORY ABS_TRACE | "
    + "packet-analysis --trace ABS_PKLG | voice-counters --stdin [--timeline] [--bindings] | "
    + "route-ownership --config FILE --stdin | "
    + "voice-latency --stdin | voice-quality --stdin | "
    + "cancel --run-dir ABS | "
    + "probe --config FILE --suite transport --run-dir ABS [--duration SECONDS] | "
    + "capture-control --config FILE --participant "
    + "a|b|both|transition|aggregate|handoff|staged|identity|staged-ab|staged-ba "
    + "[--duration SECONDS] --run-dir ABS | preview-identity | "
    + "silent-playback --order ab|ba --config FILE --run-dir ABS | "
    + "solo --order ab|ba --config FILE --run-dir ABS [--resume-from ABS] | "
    + "bridge --config FILE --duration SECONDS --run-dir ABS [--resume-from ABS] | "
    + "output-control --mode b-only|ba-mics|ab-no-mics|b-duplex|b-add-mic-a|b-add-output-a|pitch-pairs "
    + "--config FILE --run-dir ABS | "
    + "recovery --scenario reconnect|sleep-wake --config FILE --run-dir ABS | "
    + "simulate --scenario NAME [--duration SECONDS] (silent-ab|silent-ba and silent faults use no duration) | "
    + "simulate --scenario voice-soak|voice-soak-gap|voice-soak-overflow [--duration SECONDS] | "
    + "simulate --scenario movie-soak|movie-soak-conversation|movie-soak-stall|movie-soak-stop|"
    + "movie-soak-disconnect|movie-soak-format [--duration 30|300|1800] | "
    + "simulate --scenario voice-recovery|voice-latency|voice-quality (no duration) | "
    + "simulate --scenario connect-b|connect-b-default-switch (no duration) | "
    + "simulate --scenario arbitrate-audio|arbitrate-audio-hidden|arbitrate-audio-silent (no duration) | "
    + "simulate --scenario arbitrate-output|arbitrate-output-b|arbitrate-output-virtual|"
    + "arbitrate-output-silent|arbitrate-output-rapid (no duration) | "
    + "simulate --scenario arbitrate-hidden|arbitrate-hidden-b|arbitrate-hidden-direct|"
    + "arbitrate-hidden-stuck (no duration) | "
    + "simulate --scenario direct-hidden|direct-hidden-b|direct-hidden-stuck|direct-hidden-virtual|"
    + "direct-hidden-rejected (no duration) | "
    + "simulate --scenario route-hidden|route-staged (no duration) | "
    + "route-check --config FILE [--guide] | "
    + "simulate --scenario recovery-reconnect|recovery-sleep-wake (no duration) | "
    + "simulate --scenario recovery-sleep-wake-default-switch (no duration) | "
    + "simulate --scenario recovery-sleep-wake-split-alerts (no duration) | "
    + "simulate --scenario recovery-startup-alignment (no duration) | "
    + "simulate --scenario recovery-shutdown-stall (no duration) | "
    + "simulate --scenario acoustic | "
    + "acoustic --direction ab|ba --series pilot|measure --config FILE --run-dir ABS | "
    + "acoustic-analysis --recording ABS --direction ab|ba --series pilot|measure --start SECONDS "
    + "[--channel 0|1] [--distances-cm P,M,O] | "
    + "report --run-dir ABS --format json|markdown"
if args == ["--help"] {
    print(usage)
    exit(0)
}

struct CommandReport: Encodable {
    let runDirectory: String
    let result: RunResult
    let doctor: DoctorSnapshot?
    let permission: PermissionSnapshot?
    let probe: InputProbeReport?
}

struct CaptureCommandReport: Encodable {
    let runDirectory: String
    let result: RunResult
    let capture: IndependentCaptureReport?
}

struct DualCommandReport: Encodable {
    let runDirectory: String
    let result: RunResult
    let capture: DualCaptureReport?
}

struct TransitionCommandReport: Encodable {
    let runDirectory: String
    let result: RunResult
    let capture: TransitionReport?
}

struct AggregateCommandReport: Encodable {
    let runDirectory: String
    let result: RunResult
    let capture: AggregateReport?
}

struct InventoryReport: Encodable {
    let schemaVersion = 1
    let devices: [Endpoint]
    let selected: [String: Endpoint]?
}

func emit(_ value: some Encodable) {
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(value)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    } catch {
        FileHandle.standardError.write(Data("Cannot write JSON: \(error)\n".utf8))
        exit(5)
    }
}

func fail(_ message: String, _ code: Int32) -> Never {
    emit(["error": message])
    exit(code)
}

if args.isEmpty && Bundle.main.bundleIdentifier == Controller.expectedBundleIdentifier
    && Bundle.main.bundleURL.pathExtension == "app" {
    exit(ListeningCommand.launch())
}

if args.first == "listen" {
    ListeningCommand.run(arguments: Array(args.dropFirst()), usage: usage)
}

if args.first == "route-check" {
    var config: String?
    var guide = false
    var index = 1
    while index < args.count {
        switch args[index] {
        case "--config":
            guard config == nil, index + 1 < args.count, !args[index + 1].isEmpty,
                !args[index + 1].hasPrefix("--")
            else { fail(usage, 4) }
            config = args[index + 1]
            index += 2
        case "--guide":
            guard !guide else { fail(usage, 4) }
            guide = true
            index += 1
        default:
            fail(usage, 4)
        }
    }
    guard let config else { fail(usage, 4) }
    let selection: Selection
    do {
        selection = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: URL(fileURLWithPath: config)))
    } catch { fail("Invalid configuration.", 4) }
    do {
        let report = try RoutePreparation.run(selection: selection, guide: guide) { instruction in
            FileHandle.standardError.write(Data((instruction + "\n").utf8))
        }
        emit(report)
        if report.reason == "cancelled" { exit(130) }
        exit(report.ready ? 0 : 3)
    } catch is Selection.Problem {
        fail("Invalid configuration.", 4)
    } catch RunContractError.invalidIdentity {
        fail("Invalid configuration.", 4)
    } catch HardwareLease.Problem.busy {
        fail("HARDWARE_BUSY", 6)
    } catch {
        fail("Route check failed.", 5)
    }
}

if args.first == "voice-latency" || args.first == "voice-quality" {
    guard args.count == 2, args[1] == "--stdin" else { fail(usage, 4) }
    var data = Data()
    do {
        while let chunk = try FileHandle.standardInput.read(upToCount: 8192), !chunk.isEmpty {
            guard chunk.count <= 262_144 - data.count else { fail("Input is too large.", 4) }
            data.append(chunk)
        }
    } catch {
        fail("Cannot read diagnostic input.", 5)
    }
    do {
        if args[0] == "voice-latency" {
            let report = try VoiceLatencyDiagnostic.analyze(data)
            emit(report)
            exit(report.complete ? 0 : 3)
        } else {
            let report = try VoiceQualityDiagnostic.analyze(data)
            emit(report)
            exit(report.complete ? 0 : 3)
        }
    } catch {
        fail("Invalid diagnostic input.", 4)
    }
}

if args.first == "route-ownership" {
    guard args.count == 4, args[1] == "--config", !args[2].isEmpty,
          !args[2].hasPrefix("--"), args[3] == "--stdin" else { fail(usage, 4) }
    let selection: Selection
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        selection = try JSONDecoder().decode(Selection.self, from: data)
    } catch { fail("Invalid configuration.", 4) }
    do {
        let report = try RouteOwnership.analyze(selection: selection, input: .standardInput)
        emit(report)
        exit(report.status == "OBSERVED" ? 0 : 3)
    } catch RouteOwnership.Problem.invalidConfiguration {
        fail("Invalid configuration.", 4)
    } catch RouteOwnership.Problem.invalidStream {
        fail("Invalid ownership stream.", 4)
    } catch {
        fail("Cannot read the ownership stream.", 5)
    }
}

if args.first == "voice-counters" {
    let bindingArgs = ["voice-counters", "--stdin", "--bindings"]
    let combinedArgs = ["voice-counters", "--stdin", "--timeline", "--bindings"]
    guard args == ["voice-counters", "--stdin"] || args == ["voice-counters", "--stdin", "--timeline"]
        || args == bindingArgs || args == combinedArgs else {
        fail(usage, 4)
    }
    do {
        if args == bindingArgs || args == combinedArgs {
            emit(try VoiceCounters.analyzeBindings(input: .standardInput, timeline: args == combinedArgs))
        } else if args.count == 3 {
            emit(try VoiceCounters.analyzeTimeline(input: .standardInput))
        } else {
            emit(try VoiceCounters.analyze(input: .standardInput))
        }
        exit(0)
    } catch {
        fail("Cannot read the voice counter stream.", 5)
    }
}

if args.first == "packet-analysis" {
    guard args.count == 3, args[1] == "--trace", args[2].hasPrefix("/") else { fail(usage, 4) }
    do {
        emit(try PacketEvidence.analyze(trace: URL(fileURLWithPath: args[2])))
        exit(0)
    } catch {
        fail("Cannot read the trace. Supply a local PacketLogger file.", 5)
    }
}

if args.first == "recording-analysis" {
    do {
        if args.count == 3, args[1] == "--r25", args[2].hasPrefix("/") {
            emit(try RecordingEvidence.r25(directory: URL(fileURLWithPath: args[2])))
        } else if args.count == 4, args[1] == "--run", args[2].hasPrefix("/"), args[3].hasPrefix("/") {
            emit(try RecordingEvidence.run(directory: URL(fileURLWithPath: args[2]),
                                           trace: URL(fileURLWithPath: args[3])))
        } else {
            fail(usage, 4)
        }
        exit(0)
    } catch {
        fail("Cannot read recording evidence", 5)
    }
}

if ["recording-authorize", "recording-permission", "recording-once"].contains(args.first ?? "") {
    var values: [String: String] = [:]
    var index = 1
    while index < args.count {
        guard index + 1 < args.count, ["--config", "--app", "--run-dir"].contains(args[index]),
              values[args[index]] == nil else { fail(usage, 4) }
        values[args[index]] = args[index + 1]
        index += 2
    }
    guard let config = values["--config"], !config.isEmpty,
          let app = values["--app"], app.hasPrefix("/"),
          let path = values["--run-dir"], path.hasPrefix("/") else { fail(usage, 4) }
    let selection: Data
    do { selection = try Data(contentsOf: URL(fileURLWithPath: config)) }
    catch { fail("Cannot read the selection configuration", 4) }
    do {
        let directory = URL(fileURLWithPath: path)
        let outcome = try RecordingGate.run(authorize: args[0] == "recording-authorize",
                                            permissionOnly: args[0] == "recording-permission",
                                            selectionJSON: selection, app: URL(fileURLWithPath: app),
                                            directory: directory)
        if let data = try? Data(contentsOf: directory.appendingPathComponent("result.json")),
           let result = try? JSONDecoder().decode(RunResult.self, from: data),
           let detail = result.limitations.first {
            FileHandle.standardError.write(Data((detail + "\n").utf8))
        }
        emit(["outcome": outcome.rawValue, "runDirectory": path])
        exit(outcome.exitCode)
    } catch HardwareLease.Problem.busy {
        fail("HARDWARE_BUSY", 6)
    } catch Selection.Problem.unavailable(_) {
        fail("Connect both selected headsets and their input and output endpoints", 3)
    } catch is Selection.Problem {
        fail("Invalid or ambiguous selected headset endpoints", 4)
    } catch RecordingGate.Problem.invalidSelection {
        fail("Select two distinct Bluetooth headsets with matching input and output addresses", 4)
    } catch RecordingGate.Problem.selectedHeadsets {
        fail("Connect two distinct selected Bluetooth headsets", 3)
    } catch RecordingGate.Problem.defaultMismatch {
        fail("Participant A must already be the input and output default; no defaults were changed", 3)
    } catch RecordingGate.Problem.invalidApp {
        fail("Use the signed wrapped recording probe at an absolute canonical path", 4)
    } catch RecordingGate.Problem.invalidDirectory {
        fail("Use a new absolute run directory with a canonical parent", 4)
    } catch {
        fail("Cannot prepare the recording run; check the run directory and audio device access", 5)
    }
}
if ["bluetooth-authorize", "aacp-channel", "aacp-connected"].contains(args.first ?? "")
    || BluetoothConsent.confirmations[args.first ?? ""] != nil {
    let command = args[0]
    var values: [String: String] = [:]
    var confirmed = false
    var index = 1
    while index < args.count {
        if BluetoothConsent.confirmations.values.contains(args[index]) {
            guard !confirmed, BluetoothConsent.confirmations[command] == args[index] else { fail(usage, 4) }
            confirmed = true
            index += 1
            continue
        }
        guard index + 1 < args.count,
            ["--config", "--run-dir"].contains(args[index]),
            values[args[index]] == nil, !args[index + 1].hasPrefix("--")
        else { fail(usage, 4) }
        values[args[index]] = args[index + 1]
        index += 2
    }
    guard let path = values["--run-dir"], path.hasPrefix("/"),
        BluetoothConsent.confirmations[command] == nil || confirmed
    else { fail(usage, 4) }
    if command == "bluetooth-authorize" {
        guard values["--config"] == nil else { fail(usage, 4) }
    } else {
        guard let config = values["--config"], !config.isEmpty else { fail(usage, 4) }
    }
    let selection: Data?
    if let config = values["--config"] {
        do {
            selection = try Data(contentsOf: URL(fileURLWithPath: config))
        } catch {
            fail("Invalid configuration", 4)
        }
    } else {
        selection = nil
    }
    BluetoothConsent.warn(for: command)
    do {
        let directory = URL(fileURLWithPath: path)
        let report = try Controller.run(command: command, directory: directory,
                                        duration: command == "bluetooth-authorize" ? 1 : 10,
                                        selectionJSON: selection)
        try FileHandle.standardOutput.write(contentsOf: ReportRenderer.json(directory: directory))
        exit(report.result.outcome.exitCode)
    } catch Controller.ConfigurationError.invalid {
        fail("Invalid configuration", 4)
    } catch HardwareLease.Problem.busy {
        fail("HARDWARE_BUSY", 6)
    } catch {
        fail("Diagnostic failed", 5)
    }
}

if args.first == "--worker" {
    guard args.count == 2 else { fail(usage, 4) }
    do { exit(try Worker.run(requestPath: args[1])) }
    catch { fail("Worker failed: \(error)", 5) }
}

if args.first == "--install-bundle" {
    guard args.count == 3, args[1].hasPrefix("/"), args[2].hasPrefix("/") else { fail(usage, 4) }
    do {
        let source = URL(fileURLWithPath: args[1]).standardizedFileURL
        let destination = URL(fileURLWithPath: args[2]).standardizedFileURL
        let fm = FileManager.default
        guard source != destination, source.pathExtension == "app", destination.pathExtension == "app" else {
            throw RunContractError.invalidPath
        }
        let reservation = try HardwareLease.acquireReservation()
        defer { reservation.release() }
        let lease = try HardwareLease.acquire()
        defer { lease.release() }
        for path in [source.path, destination.deletingLastPathComponent().path] {
            let attributes = try fm.attributesOfItem(atPath: path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                throw RunContractError.invalidIdentity
            }
        }
        if fm.fileExists(atPath: destination.path) {
            let attributes = try fm.attributesOfItem(atPath: destination.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                throw RunContractError.invalidIdentity
            }
        }
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--strict", source.path]
        try verify.run()
        verify.waitUntilExit()
        guard verify.terminationStatus == 0 else { throw RunContractError.invalidIdentity }
        let backup = destination.deletingLastPathComponent().appendingPathComponent(".previous-\(UUID().uuidString).app")
        let existed = fm.fileExists(atPath: destination.path)
        if existed { try fm.moveItem(at: destination, to: backup) }
        do { try fm.moveItem(at: source, to: destination) }
        catch {
            if existed { try fm.moveItem(at: backup, to: destination) }
            throw error
        }
        if existed { try fm.removeItem(at: backup) }
        exit(0)
    } catch HardwareLease.Problem.busy { fail("HARDWARE_BUSY", 6) }
    catch { fail("Install failed: \(error)", 5) }
}

if args.first == "report" {
    guard args.count == 5, args[1] == "--run-dir", args[2].hasPrefix("/"),
        args[3] == "--format", ["json", "markdown"].contains(args[4])
    else { fail(usage, 4) }
    do {
        let directory = URL(fileURLWithPath: args[2])
        let report = try ReportRenderer.render(directory: directory, format: args[4])
        try FileHandle.standardOutput.write(contentsOf: report.data)
        exit(report.exitCode)
    } catch { fail("Report failed: \(error)", 5) }
}

if args.first == "acoustic" || args.first == "acoustic-analysis" {
    AcousticCommand.run(args)
}
if args.first == "simulate" {
    var values: [String: String] = [:]
    var index = 1
    while index < args.count {
        guard index + 1 < args.count, ["--scenario", "--duration"].contains(args[index]),
            values[args[index]] == nil
        else { fail(usage, 4) }
        values[args[index]] = args[index + 1]
        index += 2
    }
    guard let scenario = values["--scenario"], !scenario.isEmpty else { fail(usage, 4) }
    if scenario.hasPrefix("arbitrate-") || scenario.hasPrefix("direct-hidden") {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try scenario.hasPrefix("direct-hidden")
                ? DirectHiddenRehearsal.run(scenario: scenario) : ArbiterRehearsal.run(scenario: scenario)
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario == "route-hidden" || scenario == "route-staged" {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try RouteRehearsal.run(hidden: scenario == "route-hidden")
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Route simulation failed.", 5) }
    }
    if scenario == "acoustic" {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try AcousticRehearsal.run()
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario == "connect-b" || scenario == "connect-b-default-switch" {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try ConnectBRehearsal.run(defaultSwitch: scenario == "connect-b-default-switch")
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario == "recovery-shutdown-stall" {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try RecoveryRehearsal.runShutdownStall()
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario == "recovery-startup-alignment" {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try RecoveryRehearsal.runStartupAlignment()
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario == "recovery-sleep-wake-split-alerts" {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try RecoveryRehearsal.runSleepWakeSplitAlerts()
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario == "recovery-sleep-wake-default-switch" {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try RecoveryRehearsal.runSleepWakeDefaultSwitch()
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario == "recovery-reconnect" || scenario == "recovery-sleep-wake" {
        guard values["--duration"] == nil, let recovery = RecoveryScenario(command: scenario) else {
            fail(usage, 4)
        }
        do {
            let report = try RecoveryRehearsal.run(scenario: recovery)
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario == "voice-latency" || scenario == "voice-quality" {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            if scenario == "voice-latency" {
                let report = try VoiceLatencyDiagnostic.rehearse()
                emit(report)
                exit(report.matchedExpectation ? 0 : 2)
            } else {
                let report = try VoiceQualityDiagnostic.rehearse()
                emit(report)
                exit(report.matchedExpectation ? 0 : 2)
            }
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario == "voice-recovery" {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try VoiceRecoverySimulation.run()
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if ["movie-soak", "movie-soak-conversation", "movie-soak-stall", "movie-soak-stop",
        "movie-soak-disconnect", "movie-soak-format"].contains(scenario) {
        let duration: Double
        if let raw = values["--duration"] {
            guard let value = Double(raw), [30.0, 300.0, 1800.0].contains(value) else { fail(usage, 4) }
            duration = value
        } else {
            duration = 30
        }
        do {
            let report = try MovieSoakSimulation.run(scenario: scenario, duration: duration)
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if ["voice-soak", "voice-soak-gap", "voice-soak-overflow"].contains(scenario) {
        let duration: Double
        if let raw = values["--duration"] {
            guard let value = Double(raw), value.isFinite, (1...1800).contains(value),
                value.rounded(.towardZero) == value
            else { fail(usage, 4) }
            duration = value
        } else {
            duration = 10
        }
        do {
            let report = try VoiceSoakSimulation.run(scenario: scenario, duration: duration)
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario.hasPrefix("voice-") {
        let duration: Double
        if let raw = values["--duration"] {
            guard let value = Double(raw), value.isFinite, (1...300).contains(value),
                value.rounded(.towardZero) == value
            else { fail(usage, 4) }
            duration = value
        } else {
            duration = 10
        }
        do {
            let report = try VoiceSimulation.run(scenario: scenario, duration: duration)
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario.hasPrefix("silent-") {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try SilentSimulation.run(scenario: scenario)
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation", 4) }
    }
    if scenario.hasPrefix("staged-") {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try StagedSimulation.run(scenario: scenario)
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation: \(error)", 4) }
    }
    if scenario.hasPrefix("handoff-") {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try HandoffSimulation.run(scenario: scenario)
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation: \(error)", 4) }
    }
    if scenario.hasPrefix("transition-") {
        guard values["--duration"] == nil else { fail(usage, 4) }
        do {
            let report = try TransitionSimulation.run(scenario: scenario)
            emit(report)
            exit(report.matchedExpectation ? 0 : 2)
        } catch { fail("Invalid simulation: \(error)", 4) }
    }
    let duration: Double
    if let raw = values["--duration"] {
        guard let value = Double(raw), value.isFinite, (1...1800).contains(value) else { fail(usage, 4) }
        duration = value
    } else {
        duration = 60
    }
    do {
        let report = try AudioSimulation.run(scenario: scenario, duration: duration)
        emit(report)
        exit(report.matchedExpectation ? 0 : 2)
    } catch { fail("Invalid simulation: \(error)", 4) }
}

if args.first == "solo" || args.first == "bridge" || args.first == "output-control" || args.first == "recovery" {
    let solo = args[0] == "solo"
    let output = args[0] == "output-control"
    let recovery = args[0] == "recovery"
    let allowed =
        recovery
        ? ["--scenario", "--config", "--run-dir"]
        : (output
            ? ["--mode", "--config", "--run-dir"]
            : (solo
                ? ["--order", "--config", "--run-dir", "--resume-from"]
                : ["--config", "--duration", "--run-dir", "--resume-from"]))
    var values: [String: String] = [:]
    var index = 1
    while index < args.count {
        guard index + 1 < args.count, allowed.contains(args[index]), values[args[index]] == nil,
            !args[index + 1].hasPrefix("--")
        else { fail(usage, 4) }
        values[args[index]] = args[index + 1]
        index += 2
    }
    guard let config = values["--config"], !config.isEmpty,
        let path = values["--run-dir"], path.hasPrefix("/")
    else { fail(usage, 4) }
    let parent: URL?
    if let resume = values["--resume-from"] {
        guard resume.hasPrefix("/") else { fail(usage, 4) }
        parent = URL(fileURLWithPath: resume)
    } else {
        parent = nil
    }
    let command: String
    let duration: Double
    if recovery {
        guard let raw = values["--scenario"], let scenario = RecoveryScenario(rawValue: raw) else {
            fail(usage, 4)
        }
        command = scenario.command
        duration = RecoveryScenario.duration
    } else if output {
        guard let raw = values["--mode"], let mode = OutputMode(rawValue: raw) else { fail(usage, 4) }
        command = mode.command
        duration = mode.duration
    } else if solo {
        guard let order = values["--order"], ["ab", "ba"].contains(order) else { fail(usage, 4) }
        command = "solo-\(order)"
        duration = 60
    } else {
        guard let raw = values["--duration"], let value = Double(raw), value.isFinite,
            (1...300).contains(value), value.rounded(.towardZero) == value
        else { fail(usage, 4) }
        command = "bridge"
        duration = value
    }
    let selection: Data
    do {
        selection = try Data(contentsOf: URL(fileURLWithPath: config))
        _ = try JSONDecoder().decode(Selection.self, from: selection)
    } catch { fail("Invalid configuration", 4) }
    do {
        let directory = URL(fileURLWithPath: path)
        let report =
            try recovery
            ? Controller.run(command: command, directory: directory, duration: duration, selectionJSON: selection)
            : Controller.run(
                command: command, directory: directory, duration: duration,
                selectionJSON: selection, resumingFrom: parent)
        try FileHandle.standardOutput.write(contentsOf: ReportRenderer.json(directory: directory))
        exit(report.result.outcome.exitCode)
    } catch Controller.ConfigurationError.invalid {
        if parent != nil {
            fail("Invalid continuation. Use a completed non-passed voice run with matching settings.", 4)
        }
        fail("Invalid configuration", 4)
    } catch Selection.Problem.unavailable {
        fail("Connect the selected endpoints.", 3)
    } catch HardwareLease.Problem.busy {
        fail("HARDWARE_BUSY", 6)
    } catch {
        fail(recovery ? "Recovery failed" : "Voice diagnostic failed", 5)
    }
}

if args.first == "silent-playback" {
    var values: [String: String] = [:]
    var index = 1
    while index < args.count {
        guard index + 1 < args.count,
            ["--order", "--config", "--run-dir"].contains(args[index]),
            values[args[index]] == nil, !args[index + 1].hasPrefix("--")
        else { fail(usage, 4) }
        values[args[index]] = args[index + 1]
        index += 2
    }
    guard let order = values["--order"], ["ab", "ba"].contains(order),
        let config = values["--config"], !config.isEmpty,
        let path = values["--run-dir"], path.hasPrefix("/")
    else { fail(usage, 4) }
    let selection: Data
    do {
        selection = try Data(contentsOf: URL(fileURLWithPath: config))
        _ = try JSONDecoder().decode(Selection.self, from: selection)
    } catch { fail("Invalid configuration", 4) }
    do {
        let directory = URL(fileURLWithPath: path)
        let report = try Controller.run(
            command: "silent-playback-\(order)", directory: directory,
            duration: Controller.silentDuration, selectionJSON: selection)
        try FileHandle.standardOutput.write(contentsOf: ReportRenderer.json(directory: directory))
        exit(report.result.outcome.exitCode)
    } catch HardwareLease.Problem.busy {
        fail("HARDWARE_BUSY", 6)
    } catch is Selection.Problem {
        fail("Selected endpoints are unavailable or invalid", 4)
    } catch {
        fail("Silent playback diagnostic failed", 5)
    }
}

if args.first == "preview-identity" {
    guard args.count == 1 else { fail(usage, 4) }
    do {
        emit(try IdentityPreview.run())
        exit(0)
    } catch {
        fail("Identity preview failed: \(error)", 5)
    }
}

if args.first == "capture-control" {
    var values: [String: String] = [:]
    var index = 1
    while index < args.count {
        guard index + 1 < args.count,
              ["--config", "--participant", "--duration", "--run-dir"].contains(args[index]),
              values[args[index]] == nil else { fail(usage, 4) }
        values[args[index]] = args[index + 1]
        index += 2
    }
    guard let config = values["--config"], !config.isEmpty,
        let participant = values["--participant"],
        [
            "a", "b", "both", "transition", "aggregate", "handoff", "staged", "identity",
            "staged-ab", "staged-ba"
        ].contains(participant),
        let path = values["--run-dir"], path.hasPrefix("/")
    else { fail(usage, 4) }
    let duration: Double
    if ["transition", "aggregate", "handoff", "staged", "identity", "staged-ab", "staged-ba"].contains(participant) {
        guard values["--duration"] == nil else { fail(usage, 4) }
        duration =
            participant == "identity"
            ? Controller.identityDuration
            : (participant == "staged-ab" || participant == "staged-ba" ? Controller.stagedDuration : 10)
    } else if let raw = values["--duration"] {
        guard let value = Double(raw), value.isFinite,
            (participant == "both" ? 1.0...60.0 : 1.0...30.0).contains(value)
        else { fail(usage, 4) }
        duration = value
    } else {
        guard participant == "both" else { fail(usage, 4) }
        duration = 60
    }
    let selection: Data
    do {
        selection = try Data(contentsOf: URL(fileURLWithPath: config))
        _ = try JSONDecoder().decode(Selection.self, from: selection)
    } catch { fail("Invalid configuration: \(error)", 4) }
    do {
        let directory = URL(fileURLWithPath: path)
        let report = try Controller.run(
            command: "capture-control-\(participant)", directory: directory,
            duration: duration, selectionJSON: selection)
        if ["handoff", "staged", "identity", "staged-ab", "staged-ba"].contains(participant) {
            try FileHandle.standardOutput.write(contentsOf: ReportRenderer.json(directory: directory))
            exit(report.result.outcome.exitCode)
        }
        if participant == "aggregate" {
            let url = directory.appendingPathComponent("aggregate.json")
            let capture: AggregateReport?
            if FileManager.default.fileExists(atPath: url.path) {
                capture = try JSONDecoder().decode(AggregateReport.self, from: Data(contentsOf: url))
            } else {
                capture = nil
            }
            emit(AggregateCommandReport(runDirectory: report.runDirectory, result: report.result, capture: capture))
            exit(report.result.outcome.exitCode)
        }
        if participant == "transition" {
            let url = directory.appendingPathComponent("transition.json")
            let capture: TransitionReport?
            if FileManager.default.fileExists(atPath: url.path) {
                capture = try JSONDecoder().decode(TransitionReport.self, from: Data(contentsOf: url))
            } else {
                capture = nil
            }
            emit(TransitionCommandReport(runDirectory: report.runDirectory, result: report.result, capture: capture))
            exit(report.result.outcome.exitCode)
        }
        if participant == "both" {
            let url = directory.appendingPathComponent("dual-capture.json")
            let capture: DualCaptureReport?
            if FileManager.default.fileExists(atPath: url.path) {
                capture = try JSONDecoder().decode(DualCaptureReport.self, from: Data(contentsOf: url))
            } else {
                capture = nil
            }
            emit(DualCommandReport(runDirectory: report.runDirectory, result: report.result, capture: capture))
            exit(report.result.outcome.exitCode)
        }
        let captureURL = directory.appendingPathComponent("independent-capture.json")
        let capture: IndependentCaptureReport?
        if FileManager.default.fileExists(atPath: captureURL.path) {
            capture = try JSONDecoder().decode(IndependentCaptureReport.self, from: Data(contentsOf: captureURL))
        } else {
            capture = nil
        }
        emit(CaptureCommandReport(runDirectory: report.runDirectory, result: report.result, capture: capture))
        exit(report.result.outcome.exitCode)
    } catch Selection.Problem.unavailable(let uid) {
        fail("Connect the selected endpoint: \(uid)", 3)
    } catch let error as Selection.Problem {
        fail("Invalid selection: \(error)", 4)
    } catch HardwareLease.Problem.busy { fail("HARDWARE_BUSY", 6) }
    catch { fail("Capture control failed: \(error)", 5) }
}

if args.first == "probe" {
    var values: [String: String] = [:]
    var index = 1
    while index < args.count {
        guard index + 1 < args.count,
              ["--config", "--suite", "--run-dir", "--duration"].contains(args[index]),
              values[args[index]] == nil else { fail(usage, 4) }
        values[args[index]] = args[index + 1]
        index += 2
    }
    guard let config = values["--config"], !config.isEmpty,
          values["--suite"] == "transport",
          let path = values["--run-dir"], path.hasPrefix("/") else { fail(usage, 4) }
    let duration: Double
    if let raw = values["--duration"] {
        guard let value = Double(raw), value.isFinite, (60...3600).contains(value) else { fail(usage, 4) }
        duration = value
    } else {
        duration = 60
    }
    let selection: Data
    do {
        selection = try Data(contentsOf: URL(fileURLWithPath: config))
        _ = try JSONDecoder().decode(Selection.self, from: selection)
    } catch { fail("Invalid configuration: \(error)", 4) }
    do {
        let report = try Controller.run(command: "probe", directory: URL(fileURLWithPath: path),
                                        duration: duration, selectionJSON: selection)
        emit(CommandReport(runDirectory: report.runDirectory, result: report.result,
                           doctor: report.doctor, permission: nil, probe: report.probe))
        exit(report.result.outcome.exitCode)
    } catch Selection.Problem.unavailable(let uid) {
        fail("Connect the selected endpoint: \(uid)", 3)
    } catch let error as Selection.Problem {
        fail("Invalid selection: \(error)", 4)
    } catch HardwareLease.Problem.busy { fail("HARDWARE_BUSY", 6) }
    catch { fail("Probe failed: \(error)", 5) }
}

if args.first == "cancel" {
    guard args.count == 3, args[1] == "--run-dir", args[2].hasPrefix("/") else { fail(usage, 4) }
    do {
        try Controller.cancel(directory: URL(fileURLWithPath: args[2]))
        emit(["status": "cancellation requested"])
        exit(0)
    } catch { fail("Cancellation failed: \(error)", 5) }
}

if args.starts(with: ["doctor", "--json"]) || args.starts(with: ["permission", "--json"])
    || args.first == "authorize" {
    let command = args[0]
    var directory: URL?
    var duration = 1.0
    var index = command == "authorize" ? 1 : 2
    var seen = Set<String>()
    while index < args.count {
        guard index + 1 < args.count, seen.insert(args[index]).inserted else { fail(usage, 4) }
        switch args[index] {
        case "--run-dir":
            guard args[index + 1].hasPrefix("/") else { fail(usage, 4) }
            directory = URL(fileURLWithPath: args[index + 1])
        case "--duration":
            guard command == "doctor", let value = Double(args[index + 1]),
                  value.isFinite, value > 0, value <= 3600 else {
                fail(usage, 4)
            }
            duration = value
        default: fail(usage, 4)
        }
        index += 2
    }
    let runDirectory = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("intercom-\(UUID().uuidString)")
    do {
        let report = try Controller.run(command: command, directory: runDirectory, duration: duration)
        let permissionURL = runDirectory.appendingPathComponent("permission.json")
        let permission: PermissionSnapshot?
        if FileManager.default.fileExists(atPath: permissionURL.path) {
            permission = try JSONDecoder().decode(PermissionSnapshot.self, from: Data(contentsOf: permissionURL))
        } else {
            permission = nil
        }
        emit(CommandReport(runDirectory: report.runDirectory, result: report.result,
                           doctor: report.doctor, permission: permission, probe: report.probe))
        exit(report.result.outcome.exitCode)
    } catch HardwareLease.Problem.busy { fail("HARDWARE_BUSY", 6) }
    catch { fail("\(command) failed: \(error)", 5) }
}

guard args.starts(with: ["devices", "--json"]),
      args.count == 2 || (args.count == 4 && args[2] == "--config" && !args[3].isEmpty)
else { fail(usage, 4) }

let selection: Selection?
if args.count == 4 {
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: args[3]))
        selection = try JSONDecoder().decode(Selection.self, from: data)
    } catch { fail("Invalid configuration: \(error)", 4) }
} else {
    selection = nil
}

do {
    let devices = try inventory()
    let report = try InventoryReport(devices: devices, selected: selection?.resolve(in: devices))
    emit(report)
} catch Selection.Problem.unavailable(let uid) {
    fail("Connect the selected endpoint: \(uid)", 3)
} catch let error as Selection.Problem {
    fail("Invalid selection: \(error)", 4)
} catch {
    fail("Inventory failed: \(error)", 5)
}
#endif
