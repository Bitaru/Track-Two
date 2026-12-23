import Foundation
import RealtimeCore

public enum AggregateCapture {
    public static func run(first: Endpoint, second: Endpoint, onEvent: (String, String) throws -> Void,
                           cancelled: () -> Bool) throws -> AggregateReport {
        var trial = AggregateTrial(first: first, second: second, hardware: LiveAggregateHardware(),
                                   io: LiveAggregateIO(), synthetic: false)
        return try trial.run(onEvent: onEvent, cancelled: cancelled)
    }

    static func run(first: Endpoint, second: Endpoint, hardware: any AggregateHardware, io: any AggregateIO,
                    onEvent: (String, String) throws -> Void, cancelled: () -> Bool) throws -> AggregateReport {
        var trial = AggregateTrial(first: first, second: second, hardware: hardware, io: io, synthetic: true)
        return try trial.run(onEvent: onEvent, cancelled: cancelled)
    }
}

private struct AggregateTrial {
    let first: Endpoint
    let second: Endpoint
    let hardware: any AggregateHardware
    let io: any AggregateIO
    let synthetic: Bool
    var observations = AggregateDiagnostics()
    var windows: [DualCaptureWindow] = []
    var limitations = [
        "The aggregate starts both input channels together, not in the direct test's three stages.",
        "Channel activity does not establish physical microphone independence. No playback was tested."
    ]

    private struct EventFailure: Error { let underlying: Error }

    mutating func run(onEvent: (String, String) throws -> Void, cancelled: () -> Bool) throws -> AggregateReport {
        guard first.uid != second.uid, first.deviceID != second.deviceID,
              first.inputChannels == 1, second.inputChannels == 1 else {
            throw IndependentCapture.Problem.unsupportedFormat("Select two distinct mono input devices.")
        }
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        let uid = "local.intercom.lab.input.\(UUID().uuidString)"
        var deviceID: UInt32?
        var input: (any AggregateInput)?
        var interrupted: Error?
        var finding = "capture-failed"
        func event(_ name: String, _ detail: String) throws {
            do { try onEvent(name, detail) } catch { throw EventFailure(underlying: error) }
        }
        do {
            observations.before = try hardware.environment()
            observations.aggregateUID = uid
            try event("preparing", "Create a private aggregate with B as the main clock and drift correction on A.")
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            let created = try hardware.create(uid: uid, first: first, second: second)
            deviceID = created
            let layout = try ready(deviceID: created, cancelled: cancelled)
            observations.prepared = layout
            try validate(layout, deviceID: created)
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            let unit = try io.open(deviceID: created)
            input = unit
            try unit.start(rate: layout.nominalRate)
            let running = try hardware.layout(deviceID: created)
            observations.running = running
            try validate(running, deviceID: created)
            if running.driftCompensation != [false, true] {
                limitations.append("The aggregate did not confirm the requested drift settings. See the saved composition.")
            }
            guard layout.nominalRate == running.nominalRate else { throw AggregateIssue("Clock rate changed on start") }
            try event("aggregate", "Both channels started. Speak near both microphones for ten seconds.")
            try measure(unit, layout: running, event: event, cancelled: cancelled)
            finding = classify()
        } catch IndependentCapture.Problem.cancelled {
            interrupted = IndependentCapture.Problem.cancelled
        } catch let failure as EventFailure {
            interrupted = failure.underlying
        } catch {
            limitations.append("Aggregate capture failed: \(error)")
        }
        // Every exit after creation drains the input before destroying only this run's aggregate.
        let cleaned = cleanup(input: input, deviceID: deviceID)
        if !cleaned { finding = "cleanup-failed" }
        if cleaned, let interrupted { throw interrupted }
        if cleaned && cancelled() { throw IndependentCapture.Problem.cancelled }
        if synthetic { limitations.append("Synthetic measurements do not establish hardware capture.") }
        let outcome: RunOutcome
        switch finding {
        case "capture-failed", "cleanup-failed": outcome = .failed
        case "both-active" where !synthetic: outcome = .passed
        default: outcome = .pending
        }
        return AggregateReport(outcome: outcome, synthetic: synthetic, limitations: limitations,
                               firstUID: first.uid, secondUID: second.uid, finding: finding,
                               microphoneIndependence: .notTested, windows: windows,
                               cleanupVerified: cleaned, diagnostics: observations)
    }

    // HAL publishes the aggregate and its subdevices asynchronously. Never create a second object.
    private func ready(deviceID: UInt32, cancelled: () -> Bool) throws -> AggregateLayout {
        let deadline = io.now() + 2
        while true {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            do { return try hardware.layout(deviceID: deviceID) }
            catch {
                if io.now() >= deadline { throw error }
                io.sleep(0.05)
            }
        }
    }

    private func validate(_ layout: AggregateLayout, deviceID: UInt32) throws {
        guard layout.deviceID == deviceID, layout.activeUIDs == [second.uid, first.uid],
              layout.inputChannels == [1, 1], layout.mainUID == second.uid else {
            throw AggregateIssue("Aggregate channel order, channel count or main device does not match the request")
        }
        guard layout.nominalRate.isFinite, layout.nominalRate > 0, layout.inputRates.count == 2,
              layout.inputRates.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw AggregateIssue("Invalid aggregate clock rate")
        }
    }

    private mutating func cleanup(input: (any AggregateInput)?, deviceID: UInt32?) -> Bool {
        var clean = true
        do { try input?.close() } catch {
            clean = false
            limitations.append("Aggregate stop: \(error)")
        }
        if let deviceID {
            do {
                try hardware.destroy(deviceID: deviceID)
                observations.destroyed = true
            } catch {
                clean = false
                limitations.append("Aggregate removal: \(error)")
            }
        }
        guard let before = observations.before else { return false }
        do {
            let deadline = io.now() + 2
            repeat {
                let after = try hardware.environment()
                observations.after = after
                if after == before { return clean }
                if let uid = observations.aggregateUID, after.deviceUIDs.contains(uid), observations.destroyed {
                    io.sleep(0.05)
                } else { break }
            } while io.now() < deadline
            limitations.append("Inventory or default devices differ from the preflight snapshot.")
        } catch { limitations.append("Could not verify inventory and defaults: \(error)") }
        return false
    }

    private func classify() -> String {
        let hasA = windows.contains { $0.first.nonzeroSamples > 0 }
        let hasB = windows.contains { $0.second.nonzeroSamples > 0 }
        if !hasA && !hasB { return "silent-both" }
        if !hasA { return "silent-a" }
        if !hasB { return "silent-b" }
        return windows.allSatisfy { $0.first.nonzeroSamples > 0 && $0.second.nonzeroSamples > 0 }
            ? "both-active" : "intermittent"
    }
}

private extension AggregateTrial {
    func wait(until target: Double, cancelled: () -> Bool) throws {
        while io.now() < target {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            io.sleep(min(0.05, target - io.now()))
        }
        if cancelled() { throw IndependentCapture.Problem.cancelled }
    }

    mutating func measure(_ unit: any AggregateInput, layout: AggregateLayout,
                          event: (String, String) throws -> Void, cancelled: () -> Bool) throws {
        let warmup = io.now()
        var previous = try unit.snapshot()
        while previous.frames == 0 {
            guard io.now() - warmup < 1 else { throw AggregateIssue("No rendered frames after startup") }
            try wait(until: io.now() + 0.05, cancelled: cancelled)
            previous = try unit.snapshot()
        }
        let start = io.now()
        let format = "\(layout.nominalRate) Hz, Float32, aggregate"
        var last = start
        // Fixed boundaries prevent a short extra tail window due to scheduler jitter.
        for index in 1...40 {
            try wait(until: start + Double(index) * 0.25, cancelled: cancelled)
            let now = io.now()
            guard now > last, now - last <= 0.5 else { throw AggregateIssue("Aggregate sampling stalled") }
            let current = try unit.snapshot()
            let pair = try endpoints(previous, current, format: format)
            windows.append(DualCaptureWindow(startSeconds: last - start, endSeconds: now - start,
                                             first: pair.0, second: pair.1))
            previous = current
            last = now
            if index.isMultiple(of: 4) {
                let observed = try hardware.layout(deviceID: layout.deviceID)
                observations.last = observed
                guard observed == layout else { throw AggregateIssue("Active aggregate layout changed during capture") }
                try event("aggregate", "Measured \(index / 4) seconds on both aggregate channels.")
            }
        }
    }

    func endpoints(_ old: LabCapturePairSnapshot, _ new: LabCapturePairSnapshot, format: String) throws
        -> (DualCaptureEndpointWindow, DualCaptureEndpointWindow) {
        guard new.frames > old.frames, new.buffers > old.buffers,
              new.first_nonzero >= old.first_nonzero, new.second_nonzero >= old.second_nonzero else {
            throw AggregateIssue("Aggregate counters stopped or regressed")
        }
        let frames = new.frames - old.frames
        func channel(_ endpoint: Endpoint, _ nonzero: UInt64, _ energy: Double) throws -> DualCaptureEndpointWindow {
            guard nonzero <= frames, energy.isFinite, energy >= 0 else { throw AggregateIssue("Invalid channel data") }
            return DualCaptureEndpointWindow(uid: endpoint.uid, name: endpoint.name, sampleBuffers: new.buffers - old.buffers,
                frames: frames, zeroSamples: frames - nonzero, nonzeroSamples: nonzero,
                rms: nonzero == 0 ? 0 : sqrt(energy / Double(frames)), observedFormat: format)
        }
        // The ordered subdevice list is verified as B, A before and during capture.
        return try (channel(first, new.second_nonzero - old.second_nonzero, new.second_sum_squares - old.second_sum_squares),
                    channel(second, new.first_nonzero - old.first_nonzero, new.first_sum_squares - old.first_sum_squares))
    }
}
