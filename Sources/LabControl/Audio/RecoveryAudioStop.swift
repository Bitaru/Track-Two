import Foundation

private final class RecoveryAudioEvents {
    var values: [(String, String)] = []
}

private struct RecoveryAudioResult: Sendable {
    let preflight: OutputPreflight
    let events: [(String, String)]
}

// This owner is transferred to the shutdown worker and never accessed by the caller again.
private final class RecoveryAudioStop: @unchecked Sendable {
    let monitor: OutputMonitor
    let events: RecoveryAudioEvents
    let retireDisconnectedRoutes: Bool

    init(monitor: OutputMonitor, events: RecoveryAudioEvents, retireDisconnectedRoutes: Bool) {
        self.monitor = monitor
        self.events = events
        self.retireDisconnectedRoutes = retireDisconnectedRoutes
    }

    func run(checkpoint: @escaping @Sendable (RecoveryStopPhase) -> Void) -> RecoveryAudioResult {
        monitor.cleanup(retireDisconnectedRoutes: retireDisconnectedRoutes, checkpoint: checkpoint)
        let preflight = monitor.recoveryPreflight()
        checkpoint(.release)
        monitor.streams.removeAll()
        monitor.inputs = nil
        monitor.event = nil
        return RecoveryAudioResult(preflight: preflight, events: events.values)
    }
}

extension OutputMonitor {
    func recoveryPreflight() -> OutputPreflight {
        OutputPreflight(
            synthetic: transport.synthetic, starts: starts, issue: issue, recovered: recovered,
            inputStages: inputs?.stages, localStopSucceeded: localStopSucceeded, inputFailure: inputs?.failure)
    }

    private func transferRecoveryStop(retireDisconnectedRoutes: Bool)
        -> (@escaping @Sendable (RecoveryStopPhase) -> Void) -> RecoveryAudioResult {
        var detachedTransport = transport
        detachedTransport.recoveryShutdown = nil
        let events = RecoveryAudioEvents()
        let owner = OutputMonitor(
            transport: detachedTransport, event: { events.values.append(($0, $1)) },
            cancelled: { false }, recovery: true)
        owner.streams = streams
        streams = []
        owner.inputs = inputs
        inputs = nil
        owner.starts = starts
        owner.issue = issue
        owner.recovered = recovered
        owner.localStopSucceeded = localStopSucceeded
        let stop = RecoveryAudioStop(monitor: owner, events: events, retireDisconnectedRoutes: retireDisconnectedRoutes)
        return { checkpoint in stop.run(checkpoint: checkpoint) }
    }

    func shutdownRecovery(_ shutdown: RecoveryShutdown, retireDisconnectedRoutes: Bool) throws -> OutputPreflight {
        var preflight = recoveryPreflight()
        let work = transferRecoveryStop(retireDisconnectedRoutes: retireDisconnectedRoutes)
        defer {
            event = nil
            cancelled = nil
        }
        let result: RecoveryAudioResult
        do {
            result = try shutdown.run(cancelled: { self.cancelled?() == true }, work: work)
        } catch let evidence as RecoveryShutdownEvidence {
            preflight = OutputPreflight(
                synthetic: preflight.synthetic, starts: preflight.starts, issue: preflight.issue ?? .cleanup,
                recovered: false, inputStages: preflight.inputStages, localStopSucceeded: nil,
                inputFailure: preflight.inputFailure)
            throw RecoveryShutdownExpired(preflight: preflight, shutdown: evidence)
        } catch {
            if let escaped { throw escaped }
            throw error
        }
        for (kind, detail) in result.events { report(kind, detail) }
        if escaped == nil && cancelled?() == true { escaped = IndependentCapture.Problem.cancelled }
        if let escaped { throw escaped }
        return result.preflight
    }
}
