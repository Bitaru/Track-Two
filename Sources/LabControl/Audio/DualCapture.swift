import Foundation

public struct DualCaptureEndpointWindow: Codable, Sendable {
    public let uid: String
    public let name: String
    public let sampleBuffers: UInt64
    public let frames: UInt64
    public let zeroSamples: UInt64
    public let nonzeroSamples: UInt64
    public let rms: Double
    public let observedFormat: String?
}

public struct DualCaptureWindow: Codable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let first: DualCaptureEndpointWindow
    public let second: DualCaptureEndpointWindow
}

public struct DualCaptureOrder: Codable, Sendable {
    public let order: String
    public let status: GateStatus
    public let overlapSeconds: Double
    public let reason: String
    public let windows: [DualCaptureWindow]
    public let first: IndependentCaptureReport?
    public let second: IndependentCaptureReport?
    public let signal: GateStatus
}

public struct DualCaptureReport: Codable, Sendable {
    public let outcome: RunOutcome
    public let limitations: [String]
    public let orders: [DualCaptureOrder]
    public let synthetic: Bool
    public let microphoneIndependence: GateStatus
}

public enum DualCapture {
    static func run(endpoints: [String: Endpoint], duration: Double,
                    onEvent: (String, String) throws -> Void,
                    cancelled: () -> Bool) throws -> DualCaptureReport {
        guard let first = endpoints["aInput"], let second = endpoints["bInput"] else {
            throw RunContractError.invalidIdentity
        }
        return try run(firstUID: first.uid, secondUID: second.uid, duration: duration,
                       adapter: IndependentLiveAdapter(), synthetic: false,
                       isolation: RouteIsolation.bluetoothPair(endpoints), onEvent: onEvent, cancelled: cancelled)
    }

    static func run(firstUID: String, secondUID: String, duration: Double, adapter: any IndependentAdapter,
                    synthetic: Bool = true, isolation: RouteIsolation? = nil,
                    onEvent: (String, String) throws -> Void,
                    cancelled: () -> Bool) throws -> DualCaptureReport {
        guard !firstUID.isEmpty, !secondUID.isEmpty, firstUID != secondUID else {
            throw IndependentCapture.Problem.unavailable("Two distinct, exact device UIDs are required")
        }
        guard duration.isFinite, (1...1800).contains(duration) else {
            throw IndependentCapture.Problem.unavailable("Duration must be between 1 and 1800 seconds per order")
        }
        var orders: [DualCaptureOrder] = []
        for reverse in [false, true] {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            do {
                try isolation?.wait(now: adapter.now, sleep: adapter.sleep, cancelled: cancelled, event: onEvent)
                if cancelled() { throw IndependentCapture.Problem.cancelled }
                orders.append(try captureOrder(firstUID: firstUID, secondUID: secondUID, duration: duration,
                                               reverse: reverse, adapter: adapter, onEvent: onEvent,
                                               cancelled: cancelled))
            } catch let blocked as RouteIsolation.Blocked {
                for label in ["A->B", "B->A"].dropFirst(orders.count) {
                    orders.append(DualCaptureOrder(order: label, status: .notTested, overlapSeconds: 0,
                        reason: blocked.rawValue, windows: [], first: nil, second: nil, signal: .inconclusive))
                }
                break
            } catch let error as EventError {
                throw error.underlying
            }
        }
        let outcome: RunOutcome
        if orders.contains(where: { $0.status == .fail }) {
            outcome = .failed
        } else if !synthetic && orders.allSatisfy({ $0.signal == .pass }) {
            outcome = .passed
        } else {
            outcome = .pending
        }
        let orderLimitations = orders.compactMap { order -> String? in
            if order.status != .pass { return "\(order.order): \(order.reason)" }
            if order.signal != .pass { return "\(order.order): No nonzero signal co-occurrence was observed." }
            return nil
        }
        return DualCaptureReport(outcome: outcome,
            limitations: [synthetic ? "Synthetic measurements do not establish hardware capture." :
                            "Transport measurements do not establish microphone independence.",
                          "Microphone identity is NOT_TESTED. Use instructed near-field A-only and B-only windows for operator review; these measurements make no acoustic or provenance claim.",
                          "Signal co-occurrence is diagnostic only; silence or non-coincident signals are inconclusive."] + orderLimitations,
            orders: orders, synthetic: synthetic, microphoneIndependence: .notTested)
    }

    private struct EventError: Error { let underlying: Error }

    private struct SessionPair {
        let first: any IndependentSession
        let second: any IndependentSession
        let firstUID: String
        let secondUID: String
    }

    private struct Measurements {
        var windows: [DualCaptureWindow] = []
        var overlap = 0.0
        var signal = false
    }

    private static func captureOrder(firstUID: String, secondUID: String, duration: Double, reverse: Bool,
                                     adapter: any IndependentAdapter, onEvent: (String, String) throws -> Void,
                                     cancelled: () -> Bool) throws -> DualCaptureOrder {
        let label = reverse ? "B->A" : "A->B"
        var first: (any IndependentSession)?
        var second: (any IndependentSession)?
        var measurements = Measurements()
        var start = adapter.now()
        var failure: String?
        var drained = false
        defer { if !drained { second?.stop(); first?.stop() } }
        func event(_ text: String) throws {
            do { try onEvent(label, text) } catch { throw EventError(underlying: error) }
        }
        func checkCancellation() throws {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
        }
        func checkStartup() throws {
            try checkCancellation()
            guard adapter.now() - start <= 3 else {
                throw IndependentCapture.Problem.unavailable("Session startup exceeded three seconds")
            }
        }
        do {
            try checkCancellation()
            // Construct and start in the requested order; cleanup covers partial construction and starts.
            if reverse {
                second = try adapter.makeSession(uid: secondUID)
                try checkStartup()
                try second?.start()
                try checkStartup()
                try second?.check()
                try checkStartup()
                first = try adapter.makeSession(uid: firstUID)
                try checkStartup()
                try first?.start()
            } else {
                first = try adapter.makeSession(uid: firstUID)
                try checkStartup()
                try first?.start()
                try checkStartup()
                try first?.check()
                try checkStartup()
                second = try adapter.makeSession(uid: secondUID)
                try checkStartup()
                try second?.start()
            }
            try checkStartup()
            guard let first, let second else { throw IndependentCapture.Problem.unavailable("Missing session") }
            try first.check(); try second.check()
            try checkStartup()
            start = adapter.now()
            try event("Both sessions started; for operator review, speak near microphone A only in the first half, then near microphone B only in the second half.")
            let pair = SessionPair(first: first, second: second, firstUID: firstUID, secondUID: secondUID)
            try sampleWindows(pair: pair, duration: duration, adapter: adapter, cancelled: cancelled,
                              event: event, measurements: &measurements)
        } catch let error as EventError {
            throw error
        } catch IndependentCapture.Problem.cancelled {
            throw IndependentCapture.Problem.cancelled
        } catch {
            failure = String(describing: error)
        }
        // Drain before terminal snapshots; check again for errors reported during teardown.
        second?.stop(); first?.stop()
        drained = true
        try checkCancellation()
        do {
            try first?.check(); try second?.check()
        } catch IndependentCapture.Problem.cancelled {
            throw IndependentCapture.Problem.cancelled
        } catch {
            if failure == nil { failure = String(describing: error) }
        }
        try checkCancellation()
        let elapsed = max(0, adapter.now() - start)
        let terminalFirst = first?.report(uid: firstUID, elapsed: elapsed)
        let terminalSecond = second?.report(uid: secondUID, elapsed: elapsed)
        try event(failure == nil ? "Order complete" : "Order failed: \(failure ?? "")")
        return DualCaptureOrder(order: label, status: failure == nil ? .pass : .fail,
                                overlapSeconds: measurements.overlap,
                                reason: failure ?? "Sustained fresh simultaneous transport observed",
                                windows: measurements.windows, first: terminalFirst, second: terminalSecond,
                                signal: measurements.signal ? .pass : .inconclusive)
    }

    private static func sampleWindows(pair: SessionPair, duration: Double, adapter: any IndependentAdapter,
                                      cancelled: () -> Bool, event: (String) throws -> Void,
                                      measurements: inout Measurements) throws {
        let warmupStart = adapter.now()
        var previousTime = warmupStart
        var oldFirst = pair.first.report(uid: pair.firstUID, elapsed: 0)
        var oldSecond = pair.second.report(uid: pair.secondUID, elapsed: 0)
        try validate(oldFirst, uid: pair.firstUID); try validate(oldSecond, uid: pair.secondUID)
        var baseline: Double?
        var promptedSecond = false
        while true {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            let end = baseline.map { $0 + duration }
            let next = previousTime + 0.25
            let target = end.map { $0 - next < 0.1 ? $0 : next } ?? min(warmupStart + 0.5, next)
            while adapter.now() < target {
                if cancelled() { throw IndependentCapture.Problem.cancelled }
                adapter.sleep(min(0.05, target - adapter.now()))
            }
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            try pair.first.check(); try pair.second.check()
            let now = adapter.now()
            guard now >= previousTime else { throw IndependentCapture.Problem.unavailable("Capture clock regressed") }
            guard now - previousTime <= 0.5 else {
                throw IndependentCapture.Problem.unavailable("Capture sampling stalled")
            }
            let currentFirst = pair.first.report(uid: pair.firstUID, elapsed: now - warmupStart)
            let currentSecond = pair.second.report(uid: pair.secondUID, elapsed: now - warmupStart)
            try validate(currentFirst, uid: pair.firstUID); try validate(currentSecond, uid: pair.secondUID)
            let firstWindow = try delta(oldFirst, currentFirst)
            let secondWindow = try delta(oldSecond, currentSecond)
            let fresh = firstWindow.frames > 0 && firstWindow.sampleBuffers > 0 &&
                secondWindow.frames > 0 && secondWindow.sampleBuffers > 0
            if let baseline {
                measurements.windows.append(DualCaptureWindow(startSeconds: previousTime - baseline,
                                                               endSeconds: now - baseline,
                                                               first: firstWindow, second: secondWindow))
                guard fresh else {
                    throw IndependentCapture.Problem.unavailable("Both endpoints did not sustain fresh simultaneous progress")
                }
                measurements.overlap = now >= baseline + duration ? duration : now - baseline
                if firstWindow.nonzeroSamples > 0 && secondWindow.nonzeroSamples > 0 { measurements.signal = true }
                if !promptedSecond && measurements.overlap >= duration / 2 {
                    try event("For operator review, speak near microphone B only.")
                    promptedSecond = true
                }
                try event("Captured window through \(measurements.overlap) seconds")
                if now >= baseline + duration { return }
            } else if fresh {
                baseline = now
            } else if now >= warmupStart + 0.5 {
                throw IndependentCapture.Problem.unavailable("Both endpoints did not produce fresh simultaneous progress during warm-up")
            }
            oldFirst = currentFirst; oldSecond = currentSecond; previousTime = now
        }
    }

    static func validate(_ report: IndependentCaptureReport, uid: String) throws {
        guard report.requestedUID == uid, report.resolvedUniqueID == uid else {
            throw IndependentCapture.Problem.unavailable("Resolved device does not match exact requested UID")
        }
    }

    static func delta(_ old: IndependentCaptureReport, _ new: IndependentCaptureReport) throws -> DualCaptureEndpointWindow {
        guard new.frames >= old.frames, new.sampleBuffers >= old.sampleBuffers,
              new.zeroSamples >= old.zeroSamples, new.nonzeroSamples >= old.nonzeroSamples,
              old.observedFormat == nil || old.observedFormat == new.observedFormat else {
            throw IndependentCapture.Problem.unavailable("Capture counters regressed or format changed")
        }
        let zeros = new.zeroSamples - old.zeroSamples
        let nonzeros = new.nonzeroSamples - old.nonzeroSamples
        // Subtracting rounded cumulative energies can invent a faint signal in a digital-zero window.
        var rms = 0.0
        if nonzeros > 0 {
            let oldCount = Double(old.zeroSamples) + Double(old.nonzeroSamples)
            let newCount = Double(new.zeroSamples) + Double(new.nonzeroSamples)
            let energy = max(0, new.rms * new.rms * newCount - old.rms * old.rms * oldCount)
            rms = sqrt(energy / (Double(zeros) + Double(nonzeros)))
        }
        return DualCaptureEndpointWindow(uid: new.resolvedUniqueID, name: new.resolvedName,
            sampleBuffers: new.sampleBuffers - old.sampleBuffers, frames: new.frames - old.frames,
            zeroSamples: zeros, nonzeroSamples: nonzeros, rms: rms,
            observedFormat: new.observedFormat)
    }
}
