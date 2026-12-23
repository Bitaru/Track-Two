import Foundation

public struct TransitionWindow: Codable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let first: DualCaptureEndpointWindow?
    public let second: DualCaptureEndpointWindow
}

public struct TransitionStage: Codable, Sendable {
    public let name: String
    public let windows: [TransitionWindow]
}

public struct TransitionReport: Codable, Sendable {
    public let outcome: RunOutcome
    public let synthetic: Bool
    public let limitations: [String]
    public let stages: [TransitionStage]
    public let finding: String
    public let microphoneIndependence: GateStatus
    public let firstUID: String
    public let secondUID: String
    public let firstStartSeconds: Double?
    public let firstStopSeconds: Double?
    public let firstStartDurationSeconds: Double?
    public let firstStopDurationSeconds: Double?
}

public enum TransitionCapture {
    public static func run(firstUID: String, secondUID: String, duration: Double,
                           onEvent: (String, String) throws -> Void,
                           cancelled: () -> Bool) throws -> TransitionReport {
        try runImpl(firstUID: firstUID, secondUID: secondUID, duration: duration,
                    adapter: IndependentLiveAdapter(), synthetic: false, onEvent: onEvent, cancelled: cancelled)
    }

    static func run(firstUID: String, secondUID: String, duration: Double, adapter: any IndependentAdapter,
                    onEvent: (String, String) throws -> Void,
                    cancelled: () -> Bool) throws -> TransitionReport {
        try runImpl(firstUID: firstUID, secondUID: secondUID, duration: duration,
                    adapter: adapter, synthetic: true, onEvent: onEvent, cancelled: cancelled)
    }

    private struct EventError: Error { let underlying: Error }

    private static func runImpl(firstUID: String, secondUID: String, duration: Double,
                                adapter: any IndependentAdapter, synthetic: Bool,
                                onEvent: (String, String) throws -> Void,
                                cancelled: () -> Bool) throws -> TransitionReport {
        guard !firstUID.isEmpty, !secondUID.isEmpty, firstUID != secondUID else {
            throw IndependentCapture.Problem.unavailable("Two distinct, exact device UIDs are required")
        }
        guard duration.isFinite, (1...1800).contains(duration) else {
            throw IndependentCapture.Problem.unavailable("Duration must be between 1 and 1800 seconds per stage")
        }
        return try withoutActuallyEscaping(onEvent) { event in
            try withoutActuallyEscaping(cancelled) { isCancelled in
                let capture = Capture(firstUID: firstUID, secondUID: secondUID, duration: duration,
                                      adapter: adapter, cancelled: isCancelled, onEvent: event)
                return try capture.run(synthetic: synthetic)
            }
        }
    }

    private final class Capture {
        let firstUID: String
        let secondUID: String
        let duration: Double
        let adapter: any IndependentAdapter
        let cancelled: () -> Bool
        let onEvent: (String, String) throws -> Void
        var first: (any IndependentSession)?
        var second: (any IndependentSession)?
        var stages: [TransitionStage] = []
        var origin = 0.0
        var firstStart: Double?
        var firstStop: Double?
        var firstStartDuration: Double?
        var firstStopDuration: Double?
        var operation = "B startup"
        var firstStopped = false
        var secondStopped = false
        var failure: String?

        init(firstUID: String, secondUID: String, duration: Double, adapter: any IndependentAdapter,
             cancelled: @escaping () -> Bool, onEvent: @escaping (String, String) throws -> Void) {
            self.firstUID = firstUID; self.secondUID = secondUID; self.duration = duration
            self.adapter = adapter; self.cancelled = cancelled; self.onEvent = onEvent
        }

        func run(synthetic: Bool) throws -> TransitionReport {
            defer { stopFirst(); stopSecond() }
            var finding = "transport-failure"
            do {
                try checkCancellation()
                second = try adapter.makeSession(uid: secondUID)
                try second?.start()
                guard let second else { throw IndependentCapture.Problem.unavailable("Missing session") }
                origin = adapter.now()
                try warmupSecond()
                try event("before", "Speak near microphone B throughout the experiment.")
                operation = "before stage"
                try stage("before", withFirst: false)
                if stages[0].windows.allSatisfy({ $0.second.nonzeroSamples == 0 }) {
                    finding = "silent-baseline"
                } else {
                    try checkCancellation()
                    operation = "A startup"
                    let beforeStart = try snapshot(second, uid: secondUID)
                    let startTime = adapter.now()
                    first = try adapter.makeSession(uid: firstUID)
                    try first?.start()
                    firstStart = adapter.now() - origin
                    firstStartDuration = adapter.now() - startTime
                    try checkTransition(beforeStart, since: startTime)
                    try event("together", "Microphone A started; keep speaking near B.")
                    operation = "together stage"
                    try stage("together", withFirst: true)
                    operation = "A teardown"
                    let beforeStop = try snapshot(second, uid: secondUID)
                    let stopTime = adapter.now()
                    stopFirst()
                    firstStop = adapter.now() - origin
                    firstStopDuration = adapter.now() - stopTime
                    try checkTransition(beforeStop, since: stopTime)
                    try first?.check()
                    try checkCancellation()
                    try event("after", "Microphone A stopped; keep speaking near B.")
                    operation = "after stage"
                    try stage("after", withFirst: false)
                    finding = classify()
                }
            } catch let error as EventError {
                throw error.underlying
            } catch IndependentCapture.Problem.cancelled {
                throw IndependentCapture.Problem.cancelled
            } catch {
                failure = "Capture failed during \(operation): \(safeError(error))"
                finding = "transport-failure"
            }
            stopFirst(); stopSecond()
            try checkCancellation()
            do { try first?.check(); try second?.check() }
            catch IndependentCapture.Problem.cancelled { throw IndependentCapture.Problem.cancelled }
            catch {
                let detail = "Capture failed during teardown: \(safeError(error))"
                failure = failure.map { "\($0) \(detail)" } ?? detail
                finding = "transport-failure"
            }
            let outcome: RunOutcome = finding == "transport-failure" ? .failed :
                (!synthetic && finding == "persistent" ? .passed : .pending)
            var limitations = [
                synthetic ? "Synthetic measurements do not establish hardware capture." :
                    "Signal observations do not establish microphone independence.",
                "Microphone independence is NOT_TESTED; signal can include other acoustic sources.",
                "A loss requires at least two silent windows at the end of the paired stage. " +
                "Recovery requires signal in the final two windows after A stops. Mixed results are intermittent."
            ]
            if let failure { limitations.append(failure) }
            return TransitionReport(outcome: outcome, synthetic: synthetic, limitations: limitations,
                                    stages: stages, finding: finding, microphoneIndependence: .notTested,
                                    firstUID: firstUID, secondUID: secondUID,
                                    firstStartSeconds: firstStart, firstStopSeconds: firstStop,
                                    firstStartDurationSeconds: firstStartDuration,
                                    firstStopDurationSeconds: firstStopDuration)
        }

        func safeError(_ error: Error) -> String {
            switch error {
            case IndependentCapture.Problem.unsupportedFormat:
                return "Unsupported or changed audio format."
            case IndependentCapture.Problem.unavailable(let message):
                let safeMessages = [
                    "Resolved device does not match exact requested UID",
                    "Capture counters regressed or format changed",
                    "Capture clock or sampling failed",
                    "Capture clock regressed",
                    "No fresh frames during startup",
                    "B stopped producing frames",
                    "A stopped producing frames",
                    "B stopped producing frames during transition"
                ]
                return safeMessages.contains(message) ? message : "Session transport or startup failed."
            default:
                return "Session transport or startup failed."
            }
        }
        func stopFirst() {
            if !firstStopped, let first { first.stop(); firstStopped = true }
        }
        func stopSecond() {
            if !secondStopped, let second { second.stop(); secondStopped = true }
        }
        func checkCancellation() throws {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
        }
        func event(_ stage: String, _ message: String) throws {
            do { try onEvent(stage, message) } catch { throw EventError(underlying: error) }
        }
        func snapshot(_ session: any IndependentSession, uid: String) throws -> IndependentCaptureReport {
            try session.check()
            let report = session.report(uid: uid, elapsed: max(0, adapter.now() - origin))
            try DualCapture.validate(report, uid: uid)
            return report
        }
        func checkTransition(_ previous: IndependentCaptureReport, since start: Double) throws {
            guard let second else { throw IndependentCapture.Problem.unavailable("Missing session") }
            let now = adapter.now()
            guard now >= start else { throw IndependentCapture.Problem.unavailable("Capture clock regressed") }
            let current = try snapshot(second, uid: secondUID)
            let window = try DualCapture.delta(previous, current)
            if now - start >= 0.25 && (window.frames == 0 || window.sampleBuffers == 0) {
                throw IndependentCapture.Problem.unavailable("B stopped producing frames during transition")
            }
        }
        func sleep(until target: Double) throws {
            while adapter.now() < target {
                try checkCancellation()
                adapter.sleep(min(0.05, target - adapter.now()))
            }
            try checkCancellation()
        }
        func warmupSecond() throws {
            guard let second else { throw IndependentCapture.Problem.unavailable("Missing session") }
            let start = adapter.now()
            var previous = try snapshot(second, uid: secondUID)
            var previousTime = start
            while adapter.now() - start < 0.5 {
                try sleep(until: min(start + 0.5, previousTime + 0.25))
                let now = adapter.now()
                guard now >= previousTime, now - previousTime <= 0.5 else {
                    throw IndependentCapture.Problem.unavailable("Capture clock or sampling failed")
                }
                let current = try snapshot(second, uid: secondUID)
                let delta = try DualCapture.delta(previous, current)
                if delta.frames > 0 && delta.sampleBuffers > 0 { return }
                previous = current; previousTime = now
            }
            throw IndependentCapture.Problem.unavailable("No fresh frames during startup")
        }
        func stage(_ name: String, withFirst: Bool) throws {
            guard let second else { throw IndependentCapture.Problem.unavailable("Missing session") }
            stages.append(TransitionStage(name: name, windows: []))
            let index = stages.count - 1
            var windows: [TransitionWindow] = []
            defer { stages[index] = TransitionStage(name: name, windows: windows) }
            let start = adapter.now()
            var previousTime = start
            var oldSecond = try snapshot(second, uid: secondUID)
            var oldFirst = try withFirst ? first.map { try snapshot($0, uid: firstUID) } : nil
            var firstFresh = false
            let end = start + duration
            while previousTime < end {
                // Fold a short final interval into this window instead of testing a partial callback period.
                let next = previousTime + 0.25
                try sleep(until: end - next < 0.1 ? end : next)
                let now = adapter.now()
                guard now >= previousTime, now - previousTime <= 0.5 else {
                    throw IndependentCapture.Problem.unavailable("Capture clock or sampling failed")
                }
                let currentSecond = try snapshot(second, uid: secondUID)
                let secondWindow = try DualCapture.delta(oldSecond, currentSecond)
                var firstWindow: DualCaptureEndpointWindow?
                if let first, let old = oldFirst {
                    let current = try snapshot(first, uid: firstUID)
                    firstWindow = try DualCapture.delta(old, current)
                    oldFirst = current
                    if let window = firstWindow, window.frames > 0 && window.sampleBuffers > 0 {
                        firstFresh = true
                    }
                }
                windows.append(TransitionWindow(startSeconds: previousTime - origin, endSeconds: now - origin,
                                                first: firstWindow, second: secondWindow))
                guard secondWindow.frames > 0, secondWindow.sampleBuffers > 0,
                      secondWindow.zeroSamples > 0 || secondWindow.nonzeroSamples > 0 else {
                    throw IndependentCapture.Problem.unavailable("B stopped producing frames")
                }
                if withFirst, let window = firstWindow,
                   (firstFresh || now - start >= 0.5), (window.frames == 0 || window.sampleBuffers == 0) {
                    throw IndependentCapture.Problem.unavailable("A stopped producing frames")
                }
                if windows.count.isMultiple(of: 4) {
                    try event(name, "Measured through \(now - start) seconds")
                }
                oldSecond = currentSecond; previousTime = now
            }
        }
        func classify() -> String {
            let together = stages[1].windows
            let after = stages[2].windows
            guard together.contains(where: { ($0.first?.nonzeroSamples ?? 0) > 0 }) else { return "silent-peer" }
            let pairedTail = together.suffix(2)
            let afterTail = after.suffix(2)
            if pairedTail.allSatisfy({ $0.second.nonzeroSamples == 0 }) {
                if afterTail.allSatisfy({ $0.second.nonzeroSamples > 0 }) { return "recovered" }
                if afterTail.allSatisfy({ $0.second.nonzeroSamples == 0 }) { return "not-recovered" }
                return "intermittent"
            }
            if together.contains(where: { $0.second.nonzeroSamples == 0 || $0.first?.nonzeroSamples == 0 }) ||
                after.contains(where: { $0.second.nonzeroSamples == 0 }) { return "intermittent" }
            return "persistent"
        }
    }
}
