import ConversationCore
import Foundation

extension RecoverySession {
    func action(_ transport: any VoiceTransport) throws {
        guard deps.power() == .awake else { throw RecoveryFailure.changed }
        try transport.poll()
        guard deps.power() == .awake else { throw RecoveryFailure.changed }
        if scenario == .sleepWake {
            measurement.defaultsBeforeSleep = deps.defaultRoles?()
        }
        measurement.armed = true
        let armedAt = try time()
        self.armedAt = armedAt
        try event("recoveryStage", "armed")
        var displayedSeconds: Int?
        let pollLimit = Int(ceil(scenario.actionLimit / 0.02)) + 100
        for _ in 0..<pollLimit {
            try checkCancellation()
            var now = try time()
            if try observeSleep(elapsed: now - armedAt, now: now) { return }
            now = try time()
            let remaining = scenario.actionLimit - (now - armedAt)
            guard remaining > 0 else { return }
            let seconds = Int(ceil(remaining))
            if displayedSeconds != seconds {
                displayedSeconds = seconds
                try prompt { try panel?.action(remainingSeconds: seconds) }
            }
            try checkCancellation()
            now = try time()
            if try observeSleep(elapsed: now - armedAt, now: now) { return }
            guard try time() - armedAt < scenario.actionLimit else { return }
            if try observeAction(transport, armedAt: armedAt) { return }
            transport.sleep(0.02)
        }
        throw RecoveryFailure.timing
    }

    private func observeAction(_ transport: any VoiceTransport, armedAt: Double) throws -> Bool {
        guard deps.power() == .awake else { throw RecoveryFailure.changed }
        do {
            try transport.poll()
        } catch is VoiceTransportFailure {
            let interrupted = try time()
            if try observeSleep(elapsed: interrupted - armedAt, now: interrupted) { return true }
            guard interrupted - armedAt <= scenario.actionLimit else { throw RecoveryFailure.timing }
            guard scenario == .reconnect, deps.power() == .awake else { throw RecoveryFailure.changed }
            interruptionTime = interrupted
            throw RecoveryDisconnect()
        }
        let polled = try time()
        if try observeSleep(elapsed: polled - armedAt, now: polled) { return true }
        return false
    }

    func shutdownExpired(_ expired: RecoveryShutdownExpired) throws -> RecoveryMeasurement {
        try checkCancellation()
        if measurement.verifiedReady {
            measurement.second = expired.preflight
        } else {
            measurement.first = expired.preflight
        }
        do {
            try recordWakeReceipt()
        } catch RecoveryFailure.changed {
            // Preserve the observations made before the invalid receipt.
        } catch RecoveryFailure.timing {
            // The shutdown failure takes precedence over an invalid clock.
        }
        measurement.shutdown = expired.shutdown
        try event("recoveryShutdown", expired.shutdown.phase.rawValue)
        try event("recoveryStop", "unconfirmed")
        try event("recoveryIdle", "unavailable")
        return try fail(.shutdownTimedOut)
    }

    func powerReceipt() throws -> RecoveryPowerSnapshot? {
        guard let snapshot = deps.powerSnapshot?() else { return nil }
        let now = try time()
        try validatePowerReceipt(snapshot, now: now)
        if let previous = lastPowerSnapshot {
            if let sleep = previous.sleepAt, snapshot.sleepAt != sleep { throw RecoveryFailure.changed }
            if let wake = previous.wakeAt, snapshot.wakeAt != wake { throw RecoveryFailure.changed }
        }
        lastPowerSnapshot = snapshot
        return snapshot
    }

    private func validatePowerReceipt(_ snapshot: RecoveryPowerSnapshot, now: Double) throws {
        switch snapshot.state {
        case .awake:
            guard snapshot.sleepAt == nil, snapshot.wakeAt == nil else { throw RecoveryFailure.changed }
        case .sleeping:
            guard let sleep = snapshot.sleepAt, sleep.isFinite, sleep >= 0, sleep <= now,
                snapshot.wakeAt == nil else { throw RecoveryFailure.changed }
        case .woke:
            guard let sleep = snapshot.sleepAt, let wake = snapshot.wakeAt,
                sleep.isFinite, wake.isFinite, sleep >= 0, sleep <= wake, wake <= now
            else { throw RecoveryFailure.changed }
        case .invalid:
            throw RecoveryFailure.changed
        }
    }

    func observeSleep(elapsed: Double, now: Double) throws -> Bool {
        guard scenario == .sleepWake else { return false }
        let snapshot = try powerReceipt()
        let state = snapshot?.state ?? deps.power()
        if state == .invalid { throw RecoveryFailure.changed }
        guard state == .sleeping || state == .woke else { return false }
        try markSleep(snapshot: snapshot, state: state, elapsed: elapsed, now: now)
        return true
    }

    private func markSleep(
        snapshot: RecoveryPowerSnapshot?, state: RecoveryPowerState, elapsed: Double, now: Double
    ) throws {
        let sleep = snapshot?.sleepAt ?? now
        guard let armedAt, sleep >= armedAt, sleep - armedAt <= scenario.actionLimit else {
            throw RecoveryFailure.timing
        }
        measurement.willSleep = true
        measurement.actionSeconds = snapshot == nil ? elapsed : sleep - armedAt
        interruptionTime = sleep
        panel?.close()
        panel = nil
        try event("recoveryStage", "willSleep")
        if let snapshot {
            try applyWake(snapshot)
        } else if state == .woke {
            measurement.didWake = true
            try event("recoveryStage", "didWake")
        }
    }

    func recordWakeReceipt() throws {
        guard scenario == .sleepWake, let snapshot = try powerReceipt() else { return }
        if !measurement.willSleep, measurement.armed, snapshot.sleepAt != nil {
            try markSleep(snapshot: snapshot, state: snapshot.state, elapsed: 0, now: try time())
        } else if measurement.willSleep {
            try applyWake(snapshot)
        }
    }

    private func applyWake(_ snapshot: RecoveryPowerSnapshot) throws {
        guard let wake = snapshot.wakeAt, let sleep = interruptionTime else { return }
        let elapsed = wake - sleep
        guard elapsed.isFinite, elapsed >= 0 else { throw RecoveryFailure.changed }
        measurement.wakeSeconds = elapsed
        if elapsed <= 45 && !measurement.didWake {
            measurement.didWake = true
            try event("recoveryStage", "didWake")
        }
    }

    func awaitWake() throws -> Bool {
        guard let started = interruptionTime else { return false }
        for _ in 0..<2400 {
            try checkCancellation()
            if deps.powerSnapshot != nil {
                try recordWakeReceipt()
                if measurement.didWake { return true }
                if measurement.wakeSeconds != nil { return false }
                guard try time() - started < 45 else { return false }
                deps.pause(0.02)
            } else {
                guard try time() - started <= 45 else { return false }
                switch deps.power() {
                case .sleeping: deps.pause(0.02)
                case .woke:
                    measurement.didWake = true
                    try event("recoveryStage", "didWake")
                    return true
                case .awake, .invalid: throw RecoveryFailure.changed
                }
            }
        }
        throw RecoveryFailure.timing
    }
}
