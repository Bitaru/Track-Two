import AVFAudio
import CryptoKit
import Darwin
import Foundation
import Synchronization
import UIKit
private struct Ticket {
    let mode: String
    let id: String
    let expiry: Int64
    let input: String
    let output: String

    var fresh: Bool {
        let remaining = Double(expiry) - Date().timeIntervalSince1970
        return remaining > 0 && remaining <= 10
    }
}

private func parseTicket() -> Ticket? {
    let args = CommandLine.arguments.dropFirst().filter { $0.hasPrefix("r32") }
    guard args.count == 1, let arg = args.first, arg.hasPrefix("r32=") else { return nil }
    let fields = arg.dropFirst(4).split(separator: ",", omittingEmptySubsequences: false)
    guard fields.count == 5,
          fields[0] == "authorize" || fields[0] == "permission" || fields[0] == "capture" else { return nil }
    let id = String(fields[1])
    guard let uuid = UUID(uuidString: id), uuid.uuidString == id,
          !fields[2].isEmpty, fields[2].utf8.allSatisfy({ (48...57).contains($0) }),
          let expiry = Int64(fields[2]) else { return nil }
    func validHash(_ value: Substring) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    guard validHash(fields[3]), validHash(fields[4]) else { return nil }
    let ticket = Ticket(mode: String(fields[0]), id: id, expiry: expiry,
                        input: String(fields[3]), output: String(fields[4]))
    return ticket.fresh ? ticket : nil
}

private func emit(_ id: String, _ phase: String, _ fields: [String: Any] = [:]) {
    var object = fields
    object["id"] = id
    object["pid"] = Int(getpid())
    object["t"] = Date().timeIntervalSince1970
    object["phase"] = phase
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let json = String(data: data, encoding: .utf8) else { exit(EXIT_FAILURE) }
    print("R32 " + json)
    fflush(stdout)
}
private func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
}

// Only the audio callback writes these counters. The main thread reads snapshots;
// samples themselves never leave the callback. Counters are bounded per callback.
private final class Meter {
    // High and low halves hold cumulative frames and nonzero samples.
    // The three-second bound keeps each half far below UInt32.max.
    let counts = Atomic<UInt64>(0)
    let invalid = Atomic<Bool>(false)
}

@available(iOS 26.0, *)
private final class Capture {
    let ticket: Ticket
    let session = AVAudioSession.sharedInstance()
    let engine = AVAudioEngine()
    let meter = Meter()
    let expected: AVAudioSession.CategoryOptions = [.bluetoothHighQualityRecording]
    var observers: [NSObjectProtocol] = []
    var timer: DispatchSourceTimer?
    var stopTimer: DispatchSourceTimer?
    var watchdog: DispatchSourceTimer?
    var startedAt: TimeInterval?
    var previousFrames: UInt64 = 0
    var previousNonzero: UInt64 = 0
    var windowIndex = 0
    var nextWindow: TimeInterval = 0.25
    var lastWindowElapsed: TimeInterval = 0
    var first = false
    var steady = false
    var installed = false
    var activated = false
    var finished = false
    var channels = 0
    var pcmRate = 0.0

    init(_ ticket: Ticket) { self.ticket = ticket }

    func observation() -> (fields: [String: Any], valid: Bool) {
        let route = session.currentRoute
        let input = route.inputs.first
        let inputMatch = route.inputs.count == 1 && input.map { digest($0.uid) == ticket.input } == true
        let outputMatch = route.outputs.count == 1 && route.outputs.first.map { digest($0.uid) == ticket.output } == true
        let strict = session.category == .playAndRecord && session.mode == .default && session.categoryOptions == expected
        let extensionInfo = input?.bluetoothMicrophoneExtension?.highQualityRecording
        return (["inputMatch": inputMatch, "outputMatch": outputMatch, "strict": strict,
                 "rate": session.sampleRate,
                 "supported": extensionInfo.map { String($0.isSupported) } ?? "absent",
                 "enabled": extensionInfo.map { String($0.isEnabled) } ?? "absent",
                 "hfpLabel": (route.inputs + route.outputs).contains { $0.portType == .bluetoothHFP }],
                inputMatch && outputMatch && strict)
    }

    func begin() {
        guard !finished else { return }
        guard ticket.fresh else { finish("ticket_stale"); return }
        alarm(7)
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: expected)
            guard ticket.fresh else { finish("ticket_stale"); return }
            activated = true
            try session.setActive(true)
        } catch {
            finish("activation_failed")
            return
        }
        let active = observation()
        emit(ticket.id, "active", active.fields)
        guard active.valid else { finish("route_or_category_mismatch"); return }

        // Allow notifications queued by session activation to drain before monitoring.
        DispatchQueue.main.async { [weak self] in self?.openInput() }
    }

    func monitorChanges() {
        let center = NotificationCenter.default
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                     NSNotification.Name.AVAudioEngineConfigurationChange, UIApplication.didEnterBackgroundNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.finish("environment_changed")
            })
        }
    }

    func openInput() {
        guard !finished else { return }
        guard ticket.fresh else { finish("ticket_stale"); return }
        guard UIApplication.shared.applicationState == .active else { finish("background"); return }
        guard observation().valid else { finish("route_or_category_mismatch"); return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard validHardwareFormat(input.inputFormat(forBus: 0), matching: format),
              format.commonFormat == .pcmFormatFloat32, format.channelCount > 0,
              format.channelCount <= 32, format.sampleRate.isFinite, format.sampleRate > 0 else {
            finish("unsupported_format"); return
        }
        channels = Int(format.channelCount)
        pcmRate = format.sampleRate
        installTap(input, format: format)
        DispatchQueue.main.async { [weak self] in self?.prepareStart(input, format: format) }
    }

    func prepareStart(_ input: AVAudioInputNode, format: AVAudioFormat) {
        guard !finished else { return }
        monitorChanges()
        guard ticket.fresh, UIApplication.shared.applicationState == .active, observation().valid,
              validHardwareFormat(input.inputFormat(forBus: 0), matching: format) else {
            finish("pre_start_rejected"); return
        }
        startInput()
    }

    func validHardwareFormat(_ hardware: AVAudioFormat, matching format: AVAudioFormat) -> Bool {
        hardware.sampleRate.isFinite && hardware.sampleRate > 0 && hardware.channelCount > 0 &&
            hardware.sampleRate == format.sampleRate && hardware.channelCount == format.channelCount
    }

    func installTap(_ input: AVAudioInputNode, format: AVAudioFormat) {
        let expectedChannels = channels
        let expectedRate = pcmRate
        let interleaved = format.isInterleaved
        let meter = self.meter
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            let count = Int(buffer.frameLength)
            guard count <= 65536, buffer.format.commonFormat == .pcmFormatFloat32,
                  Int(buffer.format.channelCount) == expectedChannels,
                  buffer.format.sampleRate == expectedRate,
                  buffer.format.isInterleaved == interleaved,
                  let data = buffer.floatChannelData else {
                meter.invalid.store(true, ordering: .relaxed)
                return
            }
            var nonzero: UInt64 = 0
            if interleaved {
                let samples = data[0]
                for index in 0..<(count * expectedChannels) where samples[index] != 0 { nonzero += 1 }
            } else {
                for channel in 0..<expectedChannels {
                    let samples = data[channel]
                    for index in 0..<count where samples[index] != 0 { nonzero += 1 }
                }
            }
            meter.counts.wrappingAdd((UInt64(count) << 32) | nonzero, ordering: .releasing)
        }
        installed = true
    }

    func startInput() {
        startedAt = ProcessInfo.processInfo.systemUptime
        // Only main owns engine cleanup. Kill the process if that owner stalls.
        let watchdog = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        watchdog.schedule(deadline: .now() + .milliseconds(3100))
        watchdog.setEventHandler { kill(getpid(), SIGKILL) }
        watchdog.resume()
        self.watchdog = watchdog
        let stopTimer = DispatchSource.makeTimerSource(queue: .main)
        stopTimer.schedule(deadline: .now() + .milliseconds(2980))
        stopTimer.setEventHandler { [weak self] in
            guard let self, !self.finished else { return }
            self.tick()
            if !self.finished { self.finish("complete") }
        }
        stopTimer.resume()
        self.stopTimer = stopTimer
        do {
            try engine.start()
        } catch {
            finish("input_start_failed")
            return
        }
        guard !finished else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(25), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    func tick() {
        guard !finished, let startedAt else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        if meter.invalid.load(ordering: .relaxed) { finish("format_changed"); return }
        let observed = observation()
        guard observed.valid else { finish("route_or_category_mismatch"); return }
        if !first && meter.counts.load(ordering: .acquiring) >> 32 > 0 {
            first = true
            emit(ticket.id, "first", observed.fields)
        }
        if !steady && first && elapsed >= 1.5 {
            steady = true
            emit(ticket.id, "steady", observed.fields)
        }
        if elapsed >= nextWindow {
            window()
            nextWindow += 0.25
        }
    }

    func window() {
        let snapshot = meter.counts.load(ordering: .acquiring)
        let frames = snapshot >> 32
        let nonzero = snapshot & 0xffff_ffff
        emit(ticket.id, "window", ["index": windowIndex, "frames": frames - previousFrames,
                                   "nonzero": nonzero - previousNonzero,
                                   "channels": channels, "rate": pcmRate])
        previousFrames = frames
        previousNonzero = nonzero
        windowIndex += 1
        if let startedAt { lastWindowElapsed = ProcessInfo.processInfo.systemUptime - startedAt }
    }

    func finish(_ reason: String) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        stopTimer?.cancel()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        engine.stop()
        watchdog?.cancel()
        let seconds = startedAt.map { max(0, ProcessInfo.processInfo.systemUptime - $0) } ?? 0
        if installed { engine.inputNode.removeTap(onBus: 0); installed = false }
        let finalValid = !meter.invalid.load(ordering: .relaxed) &&
            (reason != "complete" || observation().valid)
        if startedAt != nil {
            let snapshot = meter.counts.load(ordering: .acquiring)
            if snapshot >> 32 != previousFrames || seconds - lastWindowElapsed >= 0.01 { window() }
        }
        var deactivated = true
        if activated {
            do { try session.setActive(false) } catch { deactivated = false }
        }
        let complete = reason == "complete" && first && steady && deactivated && finalValid
        let finalReason = reason == "complete" && !complete ? "incomplete" : reason
        emit(ticket.id, "end", ["deactivated": deactivated, "complete": complete,
                                 "reason": finalReason, "seconds": seconds])
        alarm(0)
        exit(complete ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}

@main
final class ProbeAppDelegate: UIResponder, UIApplicationDelegate {
    private var pendingTicket: Ticket?
    private var confirmed = false
    private var capture: AnyObject?
    private var cancelSource: DispatchSourceSignal?
    private var confirmSource: DispatchSourceSignal?
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        guard let ticket = parseTicket() else {
            emit("none", "end", ["deactivated": true, "complete": false, "reason": "invalid_or_stale_ticket", "seconds": 0.0])
            exit(EXIT_FAILURE)
        }
        guard ProcessInfo.processInfo.isiOSAppOnMac, Bundle.main.bundleIdentifier == "local.intercom.r25.ipad" else {
            emit(ticket.id, "end", ["deactivated": true, "complete": false, "reason": "invalid_platform_or_bundle", "seconds": 0.0])
            exit(EXIT_FAILURE)
        }
        guard #available(iOS 26.0, *) else {
            emit(ticket.id, "end", ["deactivated": true, "complete": false, "reason": "ios_26_required", "seconds": 0.0])
            exit(EXIT_FAILURE)
        }
        if ticket.mode == "authorize" {
            AVAudioApplication.requestRecordPermission { granted in
                emit(ticket.id, "permission", ["granted": granted])
                exit(granted ? EXIT_SUCCESS : EXIT_FAILURE)
            }
        } else {
            let granted = AVAudioApplication.shared.recordPermission == .granted
            if !granted {
                emit(ticket.id, "permission", ["granted": false])
                if ticket.mode == "capture" {
                    emit(ticket.id, "end", ["deactivated": true, "complete": false,
                                             "reason": "permission_denied", "seconds": 0.0])
                }
                exit(EXIT_FAILURE)
            }
            pendingTicket = ticket
            installHandshake()
            emit(ticket.id, "permission", ["granted": true])
        }
        return true
    }

    private func installHandshake() {
        signal(SIGUSR1, SIG_IGN)
        let cancel = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        cancel.setEventHandler { [weak self] in self?.cancel() }
        cancel.resume()
        cancelSource = cancel
        signal(SIGUSR2, SIG_IGN)
        let confirm = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        confirm.setEventHandler { [weak self] in self?.confirm() }
        confirm.resume()
        confirmSource = confirm
        alarm(7)
    }

    private func cancel() {
        if #available(iOS 26.0, *), let operation = capture as? Capture {
            operation.finish("cancelled")
            return
        }
        if let ticket = pendingTicket, ticket.mode == "capture" {
            emit(ticket.id, "end", ["deactivated": true, "complete": false,
                                     "reason": "cancelled", "seconds": 0.0])
        }
        exit(EXIT_FAILURE)
    }

    private func confirm() {
        guard !confirmed, let ticket = pendingTicket else { return }
        guard ticket.fresh else {
            if ticket.mode == "capture" {
                emit(ticket.id, "end", ["deactivated": true, "complete": false,
                                         "reason": "ticket_stale", "seconds": 0.0])
            }
            exit(EXIT_FAILURE)
        }
        confirmed = true
        beginIfReady()
    }

    private func beginIfReady() {
        guard confirmed, let ticket = pendingTicket,
              UIApplication.shared.applicationState == .active else { return }
        pendingTicket = nil
        guard ticket.fresh else {
            if ticket.mode == "capture" {
                emit(ticket.id, "end", ["deactivated": true, "complete": false,
                                         "reason": "ticket_stale", "seconds": 0.0])
            }
            exit(EXIT_FAILURE)
        }
        if ticket.mode == "permission" {
            emit(ticket.id, "verified")
            alarm(0)
            exit(EXIT_SUCCESS)
        }
        if #available(iOS 26.0, *) {
            let operation = Capture(ticket)
            capture = operation
            operation.begin()
        }
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        beginIfReady()
    }
}
