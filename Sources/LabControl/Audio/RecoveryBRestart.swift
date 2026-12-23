import ConversationCore
import Foundation

private struct RecoveryBWitness {
    private enum Profile {
        case initial, virtual, voice, invalid
    }

    private enum Defaults {
        case unchanged, changing, aligned, invalid
    }

    private var profile: Profile = .initial
    private var defaults: Defaults = .unchanged
    private var voiceAt: Double?
    private var silentSeconds: Double?
    private var voiceSeconds: Double?
    private var otherFailure = false

    mutating func observe(_ name: String, _ detail: String, now: () throws -> Double) throws {
        if name == "routeProfileB" {
            if profile == .initial && detail == "virtual" {
                profile = .virtual
            } else if profile == .virtual && detail == "voice" {
                profile = .voice
                voiceAt = try now()
            } else {
                profile = .invalid
            }
        } else if name == "recoveryBWindow" {
            if let duration = Double(detail), duration.isFinite, (3...3.35).contains(duration),
                profile == .voice, let voiceAt {
                silentSeconds = duration
                voiceSeconds = try now() - voiceAt
            }
        } else if name == "startupDefaults" {
            observeDefaults(detail)
        } else if name == "routeFailure" || name == "cleanupRouteFailure"
            || name == "recoveryStopFailure" || name == "recoveryRead"
            || (name == "recoveryDefaults" && (detail == "changed" || detail == "unavailable"))
            || (name == "voiceStage" && detail != "inputB")
            || (name == "incident" && detail != "input") {
            otherFailure = true
        }
    }

    private mutating func observeDefaults(_ detail: String) {
        switch (defaults, detail) {
        case (.unchanged, "changing"):
            defaults = .changing
        case (.changing, "builtInAligned"):
            defaults = .aligned
        default:
            defaults = .invalid
        }
    }

    var eligible: Bool {
        profile == .voice && silentSeconds != nil && (voiceSeconds ?? 0) >= 0.5
            && !otherFailure && (defaults == .unchanged || defaults == .aligned)
    }

    func proof(idleSeconds: Double) -> RecoveryBRestartProof? {
        guard eligible, let silentSeconds, let voiceSeconds, voiceSeconds.isFinite else { return nil }
        return RecoveryBRestartProof(
            virtualToVoice: true, silentSeconds: silentSeconds, voiceSeconds: voiceSeconds, idleSeconds: idleSeconds)
    }
}

extension RecoverySession {
    func warmup(
        _ binding: RecoveryBinding, events: @escaping RecoveryTrial.Event, body: @escaping RecoveryTrial.Body
    ) throws -> OutputPreflight {
        warming = true
        defer { warming = false }
        do {
            return try deps.transport(binding, events, transportCancelled, { transport in
                self.warming = false
                try body(transport)
            })
        } catch IndependentCapture.Problem.cancelled where unarmedPowerChange {
            throw RecoveryFailure.changed
        }
    }

    func verify(_ fresh: RecoveryBinding) throws -> RecoveryMeasurement.Finding? {
        measurement.verifiedReady = true
        try prompt { try panel?.show(.warmup) }
        try event("recoveryStage", "verificationWarmup")
        if scenario == .sleepWake { deps.pinWake?(fresh) }
        guard try current(fresh), validPower() else { return .unexpectedChange }
        try checkCancellation()
        var witness = RecoveryBWitness()
        measurement.second = try warmup(fresh, events: { name, detail in
            try witness.observe(name, detail, now: self.time)
            if name != "recoveryBWindow" { try self.transportEvent(name, detail) }
        }, body: verificationBody)
        try checkVerificationState()
        guard let second = measurement.second else { return .verificationFailed }
        guard second.localStopSucceeded == true else { return .stopFailed }
        let expected = deps.verifiedBinding?(fresh) ?? fresh
        if healthy(second, initial: false) {
            guard try current(expected), validPower() else { return .verificationFailed }
            return nil
        }
        guard restartEligible(second, witness: witness) else { return .verificationFailed }
        return try restartB(expected, before: second, witness: witness)
    }

    private func restartEligible(_ result: OutputPreflight, witness: RecoveryBWitness) -> Bool {
        guard scenario == .sleepWake, measurement.didWake, witness.eligible,
            result.issue == .input, result.recovered, result.starts.isEmpty,
            result.inputStages?.isEmpty == true, let failure = result.inputFailure,
            failure.stage == .inputB, failure.role == .bInput, failure.reason == .noSignal,
            failure.aInput == nil, failure.formatIssue == nil
        else { return false }
        return failure.bInput.sampleBuffers > 0 && failure.bInput.frames > 0
            && failure.bInput.nonzeroSamples == 0
    }

    private func restartB(
        _ expected: RecoveryBinding, before: OutputPreflight, witness: RecoveryBWitness
    ) throws -> RecoveryMeasurement.Finding? {
        try event("recoveryRestartB", "rechecking")
        guard let idleSeconds = try restartIdle(expected),
            let proof = witness.proof(idleSeconds: idleSeconds) else { return .verificationFailed }
        try checkVerificationState()
        measurement.beforeBRestart = before
        measurement.bRestartProof = proof
        measurement.second = nil
        try event("recoveryRestartB", "reopening")
        try checkVerificationState()
        guard try current(expected) else { return .verificationFailed }
        measurement.second = try warmup(expected, events: { name, detail in
            if name != "recoveryBWindow" { try self.transportEvent(name, detail) }
        }, body: verificationBody)
        try checkVerificationState()
        guard let final = measurement.second else { return .verificationFailed }
        guard final.localStopSucceeded == true else { return .stopFailed }
        guard healthy(final, initial: false), try current(expected), validPower() else {
            return .verificationFailed
        }
        try event("recoveryRestartB", "verified")
        return nil
    }

    private func verificationBody(_ transport: any VoiceTransport) throws {
        guard validPower() else { throw RecoveryFailure.changed }
        try transport.poll()
    }

    private func checkVerificationState() throws {
        try checkCancellation()
        guard validPower() else { throw RecoveryFailure.changed }
        _ = try time()
    }

    private func restartIdle(_ expected: RecoveryBinding) throws -> Double? {
        let deadline = try time() + 3
        var since: Double?
        var previous: Double?
        for _ in 0..<100 {
            try checkVerificationState()
            guard try time() < deadline else { return nil }
            let presence = try sample(phase: "recheck", transient: false, purpose: .woken)
            try checkVerificationState()
            let now = try time()
            guard now < deadline, case .idle(let binding) = presence, binding == expected else { return nil }
            if previous == nil || now - previous! > 0.25 { since = now }
            previous = now
            if let since, now - since >= 0.5 { return now - since }
            deps.pause(min(0.05, deadline - now))
        }
        throw RecoveryFailure.timing
    }
}
