import ConversationCore
import Foundation

extension ArbitrationSession {
    func probeOutput(end: TimeInterval) throws -> (RunOutcome, String)? {
        if !bothInitiallyVirtual {
            let target: ArbiterOutput.Target = initial.aProfile == .virtual ? .pairA : .pairB
            return try runOutput(target: target, end: end)
        }

        let sampled = try outputSample(target: nil)
        if let failure = sampled.1 { return failure }
        guard let routes = sampled.0 else { return (.failed, "Selected output was unavailable.") }
        let first: ArbiterOutput.Target = previousDefaults.output == routes.bOutput.id ? .pairB : .pairA
        let second: ArbiterOutput.Target = first == .pairA ? .pairB : .pairA
        var current = routes
        for index in 0..<2 {
            let target = index == 0 ? first : second
            if target.physical(current) { continue }
            if environment.now() >= end {
                return stop() ?? (.pending, "Arbitration window ended before output started.")
            }
            if let failure = try runOutput(target: target, end: end) { return failure }
            let checked = try outputSample(target: nil)
            if let failure = checked.1 { return failure }
            guard let checkedRoutes = checked.0, target.physical(checkedRoutes) else {
                return (.pending, "Selected output remained virtual after arbitration.")
            }
            current = checkedRoutes
        }
        return nil
    }

    private func runOutput(target: ArbiterOutput.Target, end: TimeInterval) throws -> (RunOutcome, String)? {
        try ArbiterOutput(
            target: target, end: end, now: environment.now, pump: environment.pump,
            makeSink: environment.makeSink, event: event,
            sample: { try self.outputSample(target: $0) }
        ).run()
    }
}

enum ArbiterMode: String {
    case observe = "arbitrate-audio"
    case silentOutput = "arbitrate-output"
    case hiddenRecovery = "arbitrate-hidden"
    case directHidden = "direct-hidden"
}

struct ArbiterEnvironment {
    let mode: ArbiterMode
    var now: () -> TimeInterval
    var pump: (TimeInterval) -> Void
    var authorized: () -> Bool
    var connected: (Selection) -> Bool
    var sample: (Selection) -> RouteSnapshot
    var defaults: () throws -> AudioDefaults
    var begin: (@escaping @Sendable (Bool, Bool) -> Void) -> Void
    var leave: () -> Void
    var capture: (Selection, RouteSnapshot, () -> Bool, (String, String) throws -> Void) throws
        -> StagedCapture.Measurement
    var makeSink: (UInt32) throws -> any SilentSink
}

struct CompletionValue {
    var count: Int
    var changed: Bool
    var failed: Bool
}

final class ArbiterCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var state = CompletionValue(count: 0, changed: false, failed: false)

    func complete(_ changed: Bool, _ failed: Bool) {
        lock.withLock {
            state.count += 1
            state.changed = state.changed || changed
            state.failed = state.failed || failed
        }
    }

    var value: CompletionValue { lock.withLock { state } }
}

struct DefaultChange {
    let id: UInt32
    let input: Bool
}

struct StableObservation {
    let routes: RouteSnapshot
    let defaults: AudioDefaults
    let since: TimeInterval
    let last: TimeInterval
}

struct ArbiterOutput {
    enum Target {
        case pairA, pairB

        var role: String { self == .pairA ? "A" : "B" }
        func endpoint(_ routes: RouteSnapshot) -> RouteEndpoint {
            self == .pairA ? routes.aOutput : routes.bOutput
        }
        func physical(_ routes: RouteSnapshot) -> Bool {
            ArbiterRoutes.physical(self == .pairA ? routes.aProfile : routes.bProfile)
        }
    }

    typealias Outcome = (RunOutcome, String)
    private struct Execution {
        let started: Bool
        let stopFailed: Bool
        let result: Result<Outcome?, Error>
    }

    let target: Target
    let end: TimeInterval
    let now: () -> TimeInterval
    let pump: (TimeInterval) -> Void
    let makeSink: (UInt32) throws -> any SilentSink
    let event: (String, String) throws -> Void
    let sample: (UInt32?) throws -> (RouteSnapshot?, Outcome?)

    func run() throws -> Outcome? {
        let outputEnd = min(end, now() + 5)
        let first = try sample(nil)
        if let failure = first.1 { return failure }
        guard let routes = first.0, let id = target.endpoint(routes).id else {
            return (.failed, "Selected output was unavailable.")
        }
        if target.physical(routes) { return nil }
        let result = try withSink(id: id, outputEnd: outputEnd)
        let outcome = try result.result.get()
        if !result.started { return outcome }
        let drainFailure: Outcome?
        do {
            drainFailure = try drain(id: id)
        } catch {
            if result.stopFailed { return outcome }
            throw error
        }
        if result.stopFailed { return outcome }
        if outcome?.0 == .failed, drainFailure?.0 == .cancelled || drainFailure?.0 == .timedOut {
            return outcome
        }
        return drainFailure ?? outcome
    }

    private func withSink(id: UInt32, outputEnd: TimeInterval) throws -> Execution {
        let execution = try executeSink(id: id, outputEnd: outputEnd)
        if execution.started {
            do {
                try event("outputStop", execution.stopFailed
                    ? "Silent output stop failed." : "Silent output stopped and released.")
            } catch {
                if !execution.stopFailed { throw error }
            }
        }
        if execution.stopFailed {
            return Execution(started: execution.started, stopFailed: true,
                             result: .success((.failed, "Silent output could not be stopped safely.")))
        }
        return Execution(started: execution.started, stopFailed: false, result: .success(try execution.result.get()))
    }

    private func executeSink(id: UInt32, outputEnd: TimeInterval) throws -> Execution {
        let sink: any SilentSink
        do { sink = try makeSink(id) } catch {
            return Execution(started: false, stopFailed: false,
                             result: .success((.failed, "Silent output creation failed.")))
        }
        let checked = try sample(nil)
        if let failure = checked.1 { return Execution(started: false, stopFailed: false, result: .success(failure)) }
        guard let routes = checked.0, target.endpoint(routes).id == id else {
            return Execution(started: false, stopFailed: false,
                             result: .success((.failed, "Selected output changed before starting.")))
        }
        if target.physical(routes) {
            return Execution(started: false, stopFailed: false, result: .success(nil))
        }
        if now() >= outputEnd {
            return Execution(started: false, stopFailed: false,
                             result: .success((.pending, "Arbitration window ended before output started.")))
        }

        var started = false
        let result: Result<Outcome?, Error>
        do {
            do {
                try sink.start()
                started = true
            } catch {
                // A failed start still requires a checked stop.
            }
            if started {
                try event("outputStart", "Silent output started on \(target.role).")
                result = .success(try monitor(sink, id: id, outputEnd: outputEnd))
            } else {
                result = .success((.failed, "Silent output could not be started safely."))
            }
        } catch { result = .failure(error) }
        let stopFailed: Bool
        do { try sink.stop(); stopFailed = false } catch { stopFailed = true }
        return Execution(started: started, stopFailed: stopFailed, result: result)
    }

    private func drain(id: UInt32) throws -> Outcome? {
        let drainEnd = min(end, now() + 0.5)
        while true {
            let observation = try sample(id)
            if let failure = observation.1 { return failure }
            if let routes = observation.0, target.endpoint(routes).idle == true { return nil }
            if now() >= drainEnd { return (.failed, "Selected output did not become idle after stopping.") }
            pump(min(0.1, max(0, drainEnd - now())))
        }
    }

    private func monitor(_ sink: any SilentSink, id: UInt32, outputEnd: TimeInterval) throws -> Outcome? {
        var previous: SilentTotals?
        var heartbeat = now()
        while true {
            let observation = try sample(id)
            if let failure = observation.1 { return failure }
            let totals: SilentTotals
            do { totals = try sink.snapshot() } catch { return try invalidProgress() }
            guard valid(totals, previous: previous) else { return try invalidProgress() }
            previous = totals
            var physical = observation.0.map { target.physical($0) } ?? false
            if now() - heartbeat >= 1 || now() >= outputEnd || physical {
                try event("outputProgress", "Output callbacks: \(totals.callbacks); frames: \(totals.frames).")
                heartbeat = now()
                let checked = try sample(id)
                if let failure = checked.1 { return failure }
                physical = checked.0.map { target.physical($0) } ?? false
            }
            if physical && (totals.frames > 0 || now() < outputEnd) {
                return nil
            }
            if now() >= outputEnd {
                return totals.frames > 0 ? nil : (.pending, "Silent output made no progress.")
            }
            pump(min(0.1, max(0, outputEnd - now())))
        }
    }

    private func valid(_ totals: SilentTotals, previous: SilentTotals?) -> Bool {
        totals.rate.isFinite && totals.rate > 0 && totals.channels > 0
            && (totals.callbacks == 0) == (totals.frames == 0)
            && (previous.map { totals.rate == $0.rate && totals.channels == $0.channels
                && totals.callbacks >= $0.callbacks && totals.frames >= $0.frames } ?? true)
    }

    private func invalidProgress() throws -> Outcome {
        try event("outputProgress", "Output counters or stream format were invalidated.")
        return (.failed, "Silent output counters or stream format were invalidated.")
    }
}
