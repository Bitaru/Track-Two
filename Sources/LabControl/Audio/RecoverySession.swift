import AppKit
import ConversationCore
import CoreAudio
import Foundation

struct RecoveryDisconnect: Error {}

final class RecoverySession {
    let scenario: RecoveryScenario
    let event: RecoveryTrial.Event
    private let cancelled: () -> Bool
    let deps: RecoveryTrial.Dependencies
    var measurement: RecoveryMeasurement
    var panel: (any RecoveryPrompts)?
    private var lastTime: Double = 0
    var interruptionTime: Double?, armedAt: Double?
    var lastPowerSnapshot: RecoveryPowerSnapshot?
    private var lastPresence: String?
    var lastDefaults: String?
    var unarmedPowerChange = false, warming = false
    private var returnDefaultsFrozen = false
    init(
        scenario: RecoveryScenario, event: @escaping RecoveryTrial.Event,
        cancelled: @escaping () -> Bool, dependencies: RecoveryTrial.Dependencies
    ) {
        self.scenario = scenario
        self.event = event
        self.cancelled = cancelled
        deps = dependencies
        measurement = RecoveryMeasurement(scenario: scenario, synthetic: dependencies.synthetic)
    }
    func run() throws -> RecoveryMeasurement {
        defer { panel?.close() }
        do {
            lastTime = try time()
            guard (try powerReceipt()?.state ?? deps.power()) == .awake else { return try fail(.unexpectedChange) }
            guard let initial = try stableIdle(limit: 15, guardSeconds: 0) else { return try fail(.unavailable) }
            if let finding = try initialRun(initial) { return try fail(finding) }
            if let finding = try returnAndVerify(initial) { return try fail(finding) }
            try event("recoveryStage", "restored")
            measurement.finding = .restored
            return measurement
        } catch let expired as RecoveryShutdownExpired {
            return try shutdownExpired(expired)
        } catch RecoveryFailure.timing {
            return try fail(.timing)
        } catch RecoveryFailure.changed {
            return try fail(.unexpectedChange)
        } catch let blocked as SilentRoutes.Blocked {
            if scenario == .sleepWake && measurement.didWake
                && (blocked == .deviceChanged || blocked == .selection) {
                try event("routeFailure", "identity")
            }
            return try fail(blocked == .busy || blocked == .quiescing ? .unstable : .unexpectedChange)
        } catch {
            return try routeFailed(error)
        }
    }
    private func routeFailed(_ error: Error) throws -> RecoveryMeasurement {
        if let fault = error as? RecoveryRouteFault {
            try event("routeFailure", fault.detail)
        } else if let failure = error as? RecoveryReadFailure {
            if let detail = RecoveryRouteFault.readDetail(failure) { try event("routeFailure", detail) }
        } else if !(error is RecoveryDefaultsError) {
            throw error
        }
        return try fail(.unexpectedChange)
    }
    private func initialRun(_ initial: RecoveryBinding) throws -> RecoveryMeasurement.Finding? {
        measurement.beforeIDs = initial.deviceIDs
        measurement.beforeIdle = initial.formats
        guard try approve(verification: false) else { return .notReady }
        try prompt { try panel?.show(.warmup) }
        try event("recoveryStage", "initialWarmup")
        guard try current(initial), validPower() else { return .unexpectedChange }
        try checkCancellation()
        measurement.first = try warmup(initial, events: { name, detail in
            if name != "recoveryBWindow" { try self.transportEvent(name, detail) }
        }, body: action)
        guard let first = measurement.first else { return .preflightFailed }
        guard first.localStopSucceeded == true else { return .stopFailed }
        if !measurement.armed && deps.power() != .awake { return .unexpectedChange }
        guard measurement.armed, healthy(first, initial: true) else { return .preflightFailed }
        guard interruptionTime != nil else { return .noAction }
        return try finishAction(initial)
    }
    private func finishAction(_ initial: RecoveryBinding) throws -> RecoveryMeasurement.Finding? {
        if scenario == .reconnect {
            guard try confirmLoss(initial) else { return .unexpectedChange }
            try prompt { try panel?.waiting() }
        } else {
            try recordWakeReceipt()
            if !measurement.didWake {
                if measurement.wakeSeconds != nil { return .lateWake }
                if try awaitWake() == false {
                    return measurement.wakeSeconds == nil ? .noWake : .lateWake
                }
            }
        }
        return nil
    }
    private func returnAndVerify(_ initial: RecoveryBinding) throws -> RecoveryMeasurement.Finding? {
        try event("recoveryStage", "waitingForIdle")
        let remaining = 45 - (try time() - interruptionTime!)
        guard remaining > 0 else { return .unavailable }
        guard let fresh = try stableIdle(limit: remaining, guardSeconds: 3) else { return .unavailable }
        let elapsed = try time() - interruptionTime!
        guard elapsed >= 3, elapsed <= 45 else { return .timing }
        guard validWakeFallback(initial, fresh) else { return .unexpectedChange }
        measurement.returnSeconds = elapsed
        measurement.afterIDs = fresh.deviceIDs
        measurement.afterIdle = fresh.formats
        returnDefaultsFrozen = true
        if scenario == .sleepWake && measurement.defaultsBeforeSleep != nil && measurement.defaultsAfterWake != nil {
            if fresh.wakeAlertFallbackUID != nil {
                measurement.wakePolicy = .alertFallback
            } else {
                measurement.wakePolicy =
                    fresh.splitAlertUID != nil ? .splitAlerts : (fresh.switchedToB ? .allToB : .original)
            }
        }
        if fresh.wakeAlertFallbackUID != nil {
            try recordDefaults("acceptedAlertFallback")
        } else if fresh.splitAlertUID != nil {
            try recordDefaults("acceptedSplitAlerts")
        } else if fresh.switchedToB {
            try recordDefaults("acceptedAtoB")
        }
        panel?.close()
        panel = nil
        guard try approve(verification: true) else { return .recheckDeclined }
        return try verify(fresh)
    }

    private func validWakeFallback(_ initial: RecoveryBinding, _ fresh: RecoveryBinding) -> Bool {
        guard fresh.wakeAlertFallbackUID != nil else { return true }
        guard scenario == .sleepWake, let before = measurement.defaultsBeforeSleep,
            let after = measurement.defaultsAfterWake, before.allowsAlertFallback(to: after),
            let matches = wakeIdentityMatches(initial, fresh, before: before, after: after)
        else { return false }
        if matches.enumerated().contains(where: { index, match in
            matches.enumerated().contains { $0.offset != index && $0.element.beforeID == match.afterID }
        }) {
            measurement.wakeRoleMatches = matches
        }
        return true
    }

    private func confirmLoss(_ initial: RecoveryBinding) throws -> Bool {
        guard let interrupted = interruptionTime, let armedAt else { return false }
        let deadline = min(armedAt + scenario.actionLimit, interrupted + 2)
        try event("recoveryStage", "confirmingLoss")
        lastPresence = nil
        for _ in 0..<42 {
            try checkCancellation()
            guard validPower() else { throw RecoveryFailure.changed }
            guard try time() < deadline else { return false }
            let presence = try sample(phase: "loss", transient: true, purpose: .loss)
            try checkCancellation()
            guard validPower() else { throw RecoveryFailure.changed }
            let now = try time()
            guard now < deadline else { return false }
            switch presence {
            case .missingA:
                measurement.lostA = true
                measurement.actionSeconds = now - armedAt
                try event("recoveryStage", "lostA")
                return true
            case .idle(let binding) where binding != initial:
                return false
            case .missingOther:
                return false
            default:
                deps.pause(min(0.05, deadline - now))
            }
        }
        throw RecoveryFailure.timing
    }
}
extension RecoverySession {
    fileprivate func stableIdle(limit: Double, guardSeconds: Double) throws -> RecoveryBinding? {
        let start = try time()
        let deadline = min(start + limit, interruptionTime.map { $0 + 45 } ?? start + limit)
        var stable: RecoveryBinding?
        var since = start
        var previousSample = start
        for _ in 0..<3000 {
            try checkCancellation()
            guard validPower() else { throw RecoveryFailure.changed }
            guard try time() < deadline else { return nil }
            let presence = try sample(
                phase: interruptionTime == nil ? "initial" : "return",
                transient: scenario == .reconnect && measurement.lostA, purpose: samplePurpose)
            try checkCancellation()
            guard validPower() else { throw RecoveryFailure.changed }
            let now = try time()
            guard now < deadline else { return nil }
            if now - previousSample > 0.25 { stable = nil }
            previousSample = now
            if presence == .missingOther && scenario == .reconnect && interruptionTime != nil {
                throw RecoveryFailure.changed
            }
            let binding = RecoveryRoutes.stableBinding(presence, stable: &stable, since: &since, now: now)
            if let binding, now - (interruptionTime ?? start) >= guardSeconds {
                return binding
            }
            deps.pause(min(0.05, deadline - now))
        }
        throw RecoveryFailure.timing
    }
    fileprivate func approve(verification: Bool) throws -> Bool {
        panel = try deps.panel(verification)
        try event("recoveryStage", verification ? "verificationReady" : "initialReady")
        let start = try time()
        for _ in 0..<400 {
            try checkCancellation()
            guard validPower() else { throw RecoveryFailure.changed }
            let ready = panel?.ready() == true
            try checkCancellation()
            guard validPower() else { throw RecoveryFailure.changed }
            if try time() - start >= 15 { return false }
            if ready { return true }
            deps.pause(0.05)
        }
        throw RecoveryFailure.timing
    }
    private var samplePurpose: RecoverySamplePurpose {
        if scenario == .sleepWake && measurement.didWake { return .woken }
        if scenario == .reconnect && measurement.lostA { return .reconnected }
        return .strict
    }
    func current(_ binding: RecoveryBinding) throws -> Bool {
        try checkCancellation()
        guard validPower() else { throw RecoveryFailure.changed }
        _ = try time()
        let purpose = samplePurpose
        let presence = try sample(
            phase: measurement.verifiedReady ? "recheck" : "initial", transient: false, purpose: purpose)
        try checkCancellation()
        guard validPower() else { throw RecoveryFailure.changed }
        _ = try time()
        guard case .idle(let latest) = presence else { return false }
        if purpose != .strict && latest.defaults != binding.defaults {
            try recordDefaults("changed")
        }
        return latest == binding
    }
    func sample(
        phase: String, transient: Bool, purpose: RecoverySamplePurpose
    ) throws -> RecoveryPresence? {
        defer {
            if scenario == .sleepWake && purpose == .woken && !returnDefaultsFrozen {
                measurement.defaultsAfterWake = deps.defaultRoles?()
            }
        }
        do {
            let presence = try deps.sample(purpose)
            try recordPresence(presence.detail)
            let returning = purpose == .woken || purpose == .reconnected
            if returning, case .idle(let binding) = presence, !binding.switchedToB,
                binding.splitAlertUID == nil, binding.wakeAlertFallbackUID == nil {
                try recordDefaults("accepted")
            }
            return presence
        } catch let mismatch as RecoveryDefaultsMismatch {
            try checkCancellation()
            guard validPower() else { throw RecoveryFailure.changed }
            _ = try time()
            try recordPresence(mismatch.presence.detail)
            try recordDefaults(mismatch.unavailable ? "unavailable" : "changed")
            return nil
        } catch RecoveryDefaultsError.unavailable {
            try recordDefaults("unavailable")
            throw RecoveryDefaultsError.unavailable
        } catch SilentRoutes.Blocked.defaultsChanged {
            try recordDefaults("changed")
            throw SilentRoutes.Blocked.defaultsChanged
        } catch let failure as RecoveryReadFailure {
            try checkCancellation()
            guard validPower() else { throw RecoveryFailure.changed }
            _ = try time()
            let allowedRoles = ["aInput", "aOutput", "bInput", "bOutput", "other"]
            let role = failure.role.flatMap { allowedRoles.contains($0) ? $0 : nil } ?? "unknown"
            try event(
                "recoveryRead",
                "phase=\(phase) role=\(role) selector=\(failure.selector) status=\(failure.status)")
            try recordPresence("unreadable")
            guard transient, role != "bInput", role != "bOutput",
                failure.status == kAudioHardwareBadObjectError || failure.status == kAudioHardwareBadDeviceError
            else { throw failure }
            return nil
        }
    }
    fileprivate func recordPresence(_ detail: String) throws {
        if lastPresence != detail {
            try event("recoveryPresence", detail)
            lastPresence = detail
        }
    }
    func validPower() -> Bool {
        deps.power() == (scenario == .sleepWake && measurement.didWake ? .woke : .awake)
    }
    func time() throws -> Double {
        let value = deps.now()
        guard value.isFinite, value >= lastTime else { throw RecoveryFailure.timing }
        lastTime = value
        return value
    }
    func checkCancellation() throws {
        if transportCancelled() {
            if unarmedPowerChange { throw RecoveryFailure.changed }
            throw IndependentCapture.Problem.cancelled
        }
    }
    func prompt(_ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch {
            try checkCancellation()
            throw error
        }
    }
    func transportCancelled() -> Bool {
        if cancelled() { return true }
        let panelCancelled = panel?.cancelled() == true
        let power = deps.power()
        let interruptedWarmup = warming && !validPower()
        let interruptedBeforeArming = !measurement.armed && power != .awake
        if interruptedWarmup || interruptedBeforeArming {
            if let live = panel as? VoicePanel, MainActor.assumeIsolated({ live.state.stopped }) { return true }
            unarmedPowerChange = true
            return true
        }
        let sleepVisibilityLoss =
            scenario == .sleepWake && measurement.armed
            && !measurement.didWake && power != .awake
        if sleepVisibilityLoss, let live = panel as? VoicePanel {
            return MainActor.assumeIsolated { live.state.stopped }
        }
        return panelCancelled
    }
    func fail(_ finding: RecoveryMeasurement.Finding) throws -> RecoveryMeasurement {
        measurement.finding = finding
        try event("recoveryStage", finding.rawValue)
        return measurement
    }
}
enum RecoveryFailure: Error { case timing, changed }
