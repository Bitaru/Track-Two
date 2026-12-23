import CoreAudio
import Foundation
import RealtimeCore

protocol ProbeSession: AnyObject {
    func start() -> Int32
    func stop() -> Int32
    func counters() -> InputCounters
    func hardware() -> InputHardwareSnapshot
}

protocol ProbeAdapter {
    var isLive: Bool { get }
    func devices() throws -> [Endpoint]
    func makeSession(device: Endpoint) throws -> any ProbeSession
    func now() -> Double
    func sleep(_ seconds: Double)
}

private struct CaptureError: Error, CustomStringConvertible {
    let operation: String
    let status: Int32
    var description: String { "\(operation): OSStatus \(status)" }
}

private final class CaptureSession: ProbeSession {
    private let capture: OpaquePointer

    init(device: Endpoint) throws {
        var status: Int32 = 0
        guard let handle = lab_capture_create(device.deviceID, &status) else {
            throw CaptureError(operation: String(cString: lab_capture_last_create_operation()), status: status)
        }
        capture = handle
    }
    deinit { lab_capture_destroy(capture) }
    func start() -> Int32 { lab_capture_start(capture) }
    func stop() -> Int32 { lab_capture_stop(capture) }
    func counters() -> InputCounters {
        let value = lab_capture_snapshot(capture)
        var result = InputCounters(generation: value.generation, renders: value.render_successes,
                                   frames: value.frames, timestamp: value.last_host_time,
                                   renderFailures: value.render_errors, maxCallbackGap: value.max_callback_gap,
                                   zeroFrames: value.zero_frames, peak: value.peak, rms: value.rms)
        result.callbacks = value.callbacks
        result.oversizedBuffers = value.oversized_buffers
        result.malformedBuffers = value.malformed_buffers
        result.sampleTime = value.last_sample_time
        result.hasHostTime = value.has_host_time != 0
        result.hasSampleTime = value.has_sample_time != 0
        result.propertyChanged = value.property_changed != 0
        result.lastRenderStatus = value.last_render_status
        return result
    }
    func hardware() -> InputHardwareSnapshot {
        let value = lab_capture_hardware_snapshot(capture)
        func format(_ item: AudioStreamBasicDescription) -> InputHardwareFormat {
            InputHardwareFormat(sampleRate: item.mSampleRate, formatID: item.mFormatID,
                                formatFlags: item.mFormatFlags, bytesPerPacket: item.mBytesPerPacket,
                                framesPerPacket: item.mFramesPerPacket, bytesPerFrame: item.mBytesPerFrame,
                                channelsPerFrame: item.mChannelsPerFrame, bitsPerChannel: item.mBitsPerChannel)
        }
        return InputHardwareSnapshot(hardwareFormat: format(value.hardware_format),
            clientFormat: format(value.client_format), hardwareFormatStatus: value.hardware_format_status,
            clientFormatStatus: value.client_format_status, nominalRate: value.nominal_rate,
            nominalRateStatus: value.nominal_rate_status, channels: value.channels,
            channelsStatus: value.channels_status, bufferFrames: value.buffer_frames,
            bufferFramesStatus: value.buffer_frames_status, deviceLatency: value.device_latency,
            deviceLatencyStatus: value.device_latency_status, streamLatency: value.stream_latency,
            streamLatencyStatus: value.stream_latency_status, safetyOffset: value.safety_offset,
            safetyOffsetStatus: value.safety_offset_status)
    }
}

private struct LiveProbeAdapter: ProbeAdapter {
    let isLive = true
    func devices() throws -> [Endpoint] { try inventory() }
    func makeSession(device: Endpoint) throws -> any ProbeSession { try CaptureSession(device: device) }
    func now() -> Double { ProcessInfo.processInfo.systemUptime }
    func sleep(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
}

public enum InputProbe {
    public enum Problem: Error { case invalidDuration, cancelled }

    public static func run(selectionJSON: Data, duration: Double,
                           onEvent: (String, String) throws -> Void,
                           cancelled: () -> Bool) throws -> InputProbeReport {
        try run(selectionJSON: selectionJSON, duration: duration, adapter: LiveProbeAdapter(),
                onEvent: onEvent, cancelled: cancelled)
    }

    static func run(selectionJSON: Data, duration: Double, adapter: any ProbeAdapter,
                    isolation: RouteIsolation? = nil, onEvent: (String, String) throws -> Void,
                    cancelled: () -> Bool) throws -> InputProbeReport {
        guard duration.isFinite, duration >= 60 else { throw Problem.invalidDuration }
        let selection = try JSONDecoder().decode(Selection.self, from: selectionJSON)
        let resolved: [String: Endpoint]
        let currentDevices = try adapter.devices()
        do { resolved = try selection.resolve(in: currentDevices) }
        catch let problem as Selection.Problem {
            if case .unavailable = problem {
                let selected = [selection.participantA.inputUID, selection.participantA.outputUID,
                                selection.participantB.inputUID, selection.participantB.outputUID]
                let missing = Array(Set(selected.filter { uid in
                    !currentDevices.contains { $0.uid == uid }
                })).sorted()
                return report(stages: [], missing: missing, isLive: adapter.isLive)
            }
            throw problem
        }
        guard let first = resolved["aInput"], let second = resolved["bInput"] else {
            throw Selection.Problem.unavailable("input")
        }
        let isolation = isolation ?? (adapter.isLive ? RouteIsolation.bluetoothPair(resolved) : nil)
        var stages: [InputProbeStage] = []
        for (name, order) in [("A alone", [0]), ("B alone", [1]),
                              ("A->B", [0, 1]), ("B->A", [1, 0])] {
            if cancelled() { throw Problem.cancelled }
            do {
                try isolation?.wait(now: adapter.now, sleep: adapter.sleep, cancelled: cancelled, event: onEvent)
            } catch IndependentCapture.Problem.cancelled {
                throw Problem.cancelled
            } catch let blocked as RouteIsolation.Blocked {
                stages.append(InputProbeStage(name: name, status: .notTested, reason: blocked.rawValue,
                                              overlapSeconds: 0, snapshots: []))
                break
            }
            if cancelled() { throw Problem.cancelled }
            let stage = try runStage(name: name, order: order, devices: [first, second],
                                     duration: duration, adapter: adapter,
                                     onEvent: onEvent, cancelled: cancelled)
            stages.append(stage)
            if stage.status != .pass { break }
        }
        return report(stages: stages, missing: [], isLive: adapter.isLive)
    }

    private static func report(stages: [InputProbeStage], missing: [String], isLive: Bool) -> InputProbeReport {
        let failure = stages.first { $0.status == .fail }
        let passed = stages.count == 4 && stages.allSatisfy { $0.status == .pass } && missing.isEmpty
        let names = ["A alone", "B alone", "A->B", "B->A"]
        let completeStages = stages + names.dropFirst(stages.count).map {
            InputProbeStage(name: $0, status: .notTested, reason: "A prerequisite was not met.",
                            overlapSeconds: 0, snapshots: [])
        }
        let reason = passed ? "Both start orders sustained fresh simultaneous input." :
            (failure?.reason ?? stages.first { $0.status == .notTested }?.reason ?? "Selected hardware is unavailable.")
        return InputProbeReport(stages: completeStages,
            inputTransport: GateEvidence(status: passed ? (isLive ? .pass : .inconclusive) :
                                            (failure == nil ? .notTested : .fail),
                                         reason: reason, kind: passed || failure != nil ?
                                            (isLive ? .automaticMeasurement : .syntheticTest) : .none),
            microphoneIndependence: GateEvidence(status: .notTested,
                reason: "INDEPENDENCE_UNVERIFIED: physical microphone identity requires separate stimuli.", kind: .none),
            outputs: GateEvidence(status: .notTested, reason: "Output transport was not tested.", kind: .none),
            missingHardware: missing, firstFailingTransition: failure?.snapshots.last?.transition)
    }

    private static func runStage(name: String, order: [Int], devices: [Endpoint], duration: Double,
                                 adapter: any ProbeAdapter, onEvent: (String, String) throws -> Void,
                                 cancelled: () -> Bool) throws -> InputProbeStage {
        var sessions: [(any ProbeSession)?] = [nil, nil]
        var started = [false, false]
        var snapshots: [InputProbeSnapshot] = []
        var reason = ""
        var overlap = 0.0
        var deferredError: Error?

        func snapshot(_ transition: String, detail: String? = nil) {
            let current = (try? adapter.devices()) ?? []
            snapshots.append(InputProbeSnapshot(time: adapter.now(), transition: transition,
                aDevice: current.first { $0.uid == devices[0].uid },
                bDevice: current.first { $0.uid == devices[1].uid },
                participantA: sessions[0]?.counters(), participantB: sessions[1]?.counters(),
                aHardware: sessions[0]?.hardware(), bHardware: sessions[1]?.hardware(), detail: detail))
        }
        func validateDevices() throws {
            let current = try adapter.devices()
            for index in order {
                let matches = current.filter { $0.uid == devices[index].uid }
                guard matches.count == 1, matches[0].deviceID == devices[index].deviceID,
                      matches[0].inputChannels > 0 else {
                    throw CaptureError(operation: "endpoint lost or changed: \(devices[index].uid)", status: -1)
                }
            }
        }
        do {
            try onEvent("stage", name)
            for index in order {
                if cancelled() { throw Problem.cancelled }
                try validateDevices()
                sessions[index] = try adapter.makeSession(device: devices[index])
                let label = index == 0 ? "A" : "B"
                snapshot("before start \(label)")
                let status = sessions[index]!.start()
                if status == 0 { started[index] = true }
                snapshot("after start \(label)", detail: "OSStatus \(status)")
                guard status == 0 else { throw CaptureError(operation: "start \(label)", status: status) }
                try validateDevices()
            }
            let begin = adapter.now()
            var lastEvent = begin
            let initial = sessions[order[0]]!.counters()
            var evaluator = TransportEvaluator(required: order.count == 2 ? duration : 2,
                                               hostTicksPerSecond: AudioGetHostClockFrequency())
            // Single stages use the same evaluator with one sampled stream in both positions.
            let initialOther = order.count == 2 ? sessions[order[1]]!.counters() : initial
            evaluator.observe(participantA: initial, participantB: initialOther, at: begin)
            while !evaluator.passed && evaluator.failure == nil {
                if cancelled() { throw Problem.cancelled }
                adapter.sleep(0.25)
                if cancelled() { throw Problem.cancelled }
                try validateDevices()
                let left = sessions[order[0]]!.counters()
                let right = order.count == 2 ? sessions[order[1]]!.counters() : left
                let now = adapter.now()
                evaluator.observe(participantA: left, participantB: right, at: now)
                if now - lastEvent >= 1 {
                    try onEvent("progress", "\(name): first frames \(left.frames), second frames \(right.frames), overlap \(evaluator.overlapSeconds)s")
                    lastEvent = now
                }
                if now - begin > duration + 10 { break }
            }
            overlap = evaluator.overlapSeconds
            snapshot(evaluator.passed ? "window complete" : "window failed",
                     detail: evaluator.failure?.rawValue)
            reason = evaluator.passed ? "Fresh input sustained." : (evaluator.failure?.rawValue ?? "insufficient overlap")
        } catch {
            snapshot("failure", detail: String(describing: error))
            if error is Problem { deferredError = error }
            else if error is CaptureError { reason = String(describing: error) }
            else { deferredError = error }
        }
        let failingTransition = snapshots.last?.transition
        for index in order.reversed() where started[index] {
            let label = index == 0 ? "A" : "B"
            snapshot("before stop \(label)")
            let status = sessions[index]!.stop()
            started[index] = false
            snapshot("after stop \(label)", detail: "OSStatus \(status)")
            if status != 0 && reason == "Fresh input sustained." { reason = "stop \(label): OSStatus \(status)" }
        }
        if let deferredError { throw deferredError }
        if reason != "Fresh input sustained.", let failingTransition {
            snapshot("first failure: \(failingTransition)", detail: reason)
        }
        return InputProbeStage(name: name, status: reason == "Fresh input sustained." ? .pass : .fail,
                               reason: reason, overlapSeconds: overlap, snapshots: snapshots)
    }
}
