import Foundation

extension DirectHiddenSession {
    func activate() throws {
        guard let pins else { throw Halt(outcome: .failed, reason: "Direct output was not eligible.") }
        try emit("binding", "Attempting direct binding for \(pins.role) output.")
        guard try observe(active: false) == pins.initial else {
            throw Halt(outcome: .failed, reason: "Selected routes changed before binding.")
        }
        do { sink = try environment.makeSink(pins.targetID) } catch { try nativeFailure(error, stage: "binding") }
        try emit("readback", "Direct binding readback succeeded for \(pins.role) output.")
        try emit("initialization", "Direct output initialization succeeded.")
        try progress()
        guard try observe(active: false) == pins.initial else {
            throw Halt(outcome: .failed, reason: "Selected routes changed before start.")
        }
        try check()
        guard let sink else { throw Halt(outcome: .failed, reason: "Direct output was not initialized.") }
        activeEnd = min(deadline, environment.now() + 5)
        startAttempted = true
        do { try sink.start() } catch { try nativeFailure(error, stage: "start") }
        try emit("outputStart", "Direct output started for \(pins.role).")
        _ = try observe(active: true)
        try progress()
    }

    func monitor() throws {
        guard let pins else { return }
        lastHeartbeat = environment.now()
        while environment.now() < activeEnd {
            let sample = try observe(active: true)
            let totals = try snapshot()
            if pins.recovered(sample) { return }
            let now = environment.now()
            if now - lastHeartbeat >= 1 {
                try emitProgress(totals)
                lastHeartbeat = now
            }
            environment.pump(min(0.1, max(0, activeEnd - now)))
            try check()
        }
    }

    func progress() throws {
        try emitProgress(snapshot())
    }

    private func snapshot() throws -> SilentTotals {
        guard let sink, let pins else {
            throw Halt(outcome: .failed, reason: "Direct output was not initialized.")
        }
        let totals: SilentTotals
        do { totals = try sink.snapshot() } catch { try nativeFailure(error, stage: "progress") }
        try validateTotals(totals, pins: pins)
        return totals
    }

    private func emitProgress(_ totals: SilentTotals) throws {
        try emit("outputProgress", "Output callbacks: \(totals.callbacks); frames: \(totals.frames).")
    }

    private func validateTotals(_ totals: SilentTotals, pins: DirectHiddenRoutes) throws {
        guard totals.rate == pins.format.rate, totals.channels == pins.format.channels,
              lastTotals.map({ totals.callbacks >= $0.callbacks && totals.frames >= $0.frames }) ?? true,
              totals.callbacks > 0 || totals.frames == 0,
              startAttempted || (totals.callbacks == 0 && totals.frames == 0) else {
            throw Halt(outcome: .failed, reason: "Direct output counters or format were invalid.")
        }
        lastTotals = totals
    }

    func nativeFailure(_ error: Error, stage: String) throws -> Never {
        if let native = error as? SilentSinkError {
            let operations = ["binding", "readback", "format", "callback setup", "initialization", "validation",
                          "start", "snapshot", "stop", "disposal", "setup"]
            let operation = operations.contains(native.operation) ? native.operation : stage
            var message = "\(operation): OSStatus \(native.status)"
            if let stop = native.stopStatus { message += "; stop OSStatus \(stop)" }
            try emit("failure", message + ".")
        } else {
            try emit("failure", "Direct output \(stage) failed.")
        }
        throw Halt(outcome: .failed, reason: "Direct output \(stage) failed.")
    }

    func cleanup() -> String? {
        guard let sink else { return nil }
        var failure: String?
        var events: [(String, String)] = []
        if startAttempted, let pins {
            do {
                let totals = try sink.snapshot()
                try validateTotals(totals, pins: pins)
                events.append(("outputProgress", "Output callbacks: \(totals.callbacks); frames: \(totals.frames)."))
            } catch let halt as Halt {
                failure = halt.reason
            } catch {
                failure = "Direct output progress failed."
                events.append(("failure", cleanupFailureMessage(error, stage: "progress")))
            }
            do {
                try sink.stop()
                events.append(("outputStop", "Direct output stopped."))
            } catch {
                failure = "Direct output stop failed."
                events.append(("failure", cleanupFailureMessage(error, stage: "stop")))
            }
        }
        do {
            try sink.dispose()
            events.append(("dispose", "Direct output disposed."))
        } catch {
            failure = "Direct output disposal failed."
            events.append(("failure", cleanupFailureMessage(error, stage: "dispose")))
        }
        self.sink = nil
        for (kind, message) in events {
            do { try event(kind, message) } catch { cleanupEventError = error }
        }
        return failure
    }

    private func cleanupFailureMessage(_ error: Error, stage: String) -> String {
        var message = "Direct output \(stage) failed."
        if let native = error as? SilentSinkError {
            message = "\(stage): OSStatus \(native.status)"
            if let stop = native.stopStatus { message += "; stop OSStatus \(stop)" }
            message += "."
        }
        return message
    }
}
