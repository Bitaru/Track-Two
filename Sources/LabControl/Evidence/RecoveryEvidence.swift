import Foundation

struct RecoveryBRestartProof: Codable, Sendable {
    let virtualToVoice: Bool
    let silentSeconds: Double
    let voiceSeconds: Double
    let idleSeconds: Double
}

struct RecoveryRoleMatch: Codable, Equatable, Sendable {
    let beforeID: UInt32
    let afterID: UInt32
}

struct RecoveryMeasurement: Codable, Sendable {
    enum Finding: String, Codable, Sendable {
        case restored, notReady, noAction, noWake, lateWake, unavailable, recheckDeclined
        case unexpectedChange, preflightFailed, stopFailed, shutdownTimedOut, verificationFailed, unstable, timing
    }

    let scenario: RecoveryScenario
    let synthetic: Bool
    var finding: Finding = .notReady
    var first: OutputPreflight?
    var second: OutputPreflight?
    var beforeBRestart: OutputPreflight?
    var bRestartProof: RecoveryBRestartProof?
    var beforeIDs: [UInt32] = []
    var afterIDs: [UInt32] = []
    var beforeIdle: SilentRoutes.Snapshot?
    var afterIdle: SilentRoutes.Snapshot?
    var armed = false
    var lostA = false
    var willSleep = false
    var didWake = false
    var verifiedReady = false
    var actionSeconds: Double?
    var returnSeconds: Double?
    var wakeSeconds: Double?
    var shutdown: RecoveryShutdownEvidence?
    var defaultsBeforeSleep: RecoveryDefaultRoles?
    var defaultsAfterWake: RecoveryDefaultRoles?
    var wakePolicy: RecoveryWakePolicy?
    var wakeRoleMatches: [RecoveryRoleMatch]?

    var outcome: RunOutcome {
        switch finding {
        case .restored: .passed
        case .notReady, .noAction, .noWake, .lateWake, .unavailable, .recheckDeclined: .pending
        default: .failed
        }
    }

    var detail: String {
        switch finding {
        case .restored: "Both preflights completed and the fresh routes returned to idle."
        case .notReady: "Readiness was not confirmed. Start a new run when ready."
        case .noAction: "The requested action was not observed. Start a new run when ready."
        case .noWake: "The wake event was not observed. Start a new run when ready."
        case .lateWake: "The wake event arrived after the time limit. Start a new run when ready."
        case .shutdownTimedOut: "The local shutdown timed out. Review cleanup before another test."
        case .unavailable:
            "The audio check timed out. Review the headsets and Mac audio defaults before another run."
        case .recheckDeclined: "Fresh readiness was not confirmed. Start a new run when ready."
        case .unexpectedChange: "An unexpected route or power change occurred. Review the run before another test."
        case .preflightFailed: "A preflight failed. Review its evidence before another test."
        case .stopFailed: "A local stop failed. Review cleanup before another test."
        case .verificationFailed: "Fresh route verification failed. Review the run before another test."
        case .unstable: "The selected routes were unstable. Review the run before another test."
        case .timing: "A timing limit was exceeded. Review the run before another test."
        }
    }
}

struct RecoveryEvidence: Codable, Sendable {
    let runID: String
    let requestHash: String
    let measurement: RecoveryMeasurement

    func save(store: RunStore) throws {
        try validate(store: store)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(self).write(to: store.directory.appendingPathComponent("recovery.json"), options: .atomic)
    }

    static func read(store: RunStore, result: RunResult) throws -> Self? {
        guard RecoveryScenario(command: store.request.command) != nil else { return nil }
        guard store.request.durationSeconds == RecoveryScenario.duration else { throw RunContractError.invalidDuration }
        guard GateName.allCases.allSatisfy({ result.gates[$0]?.status == .notTested }) else {
            throw RunContractError.invalidGate
        }
        let file = store.directory.appendingPathComponent("recovery.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            if result.outcome == .passed || result.outcome == .failed { throw RunContractError.incompleteResult }
            return nil
        }
        let evidence = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        try evidence.validate(store: store)
        guard evidence.measurement.outcome == result.outcome else { throw RunContractError.invalidIdentity }
        return evidence
    }

    private func validate(store: RunStore) throws {
        let request = store.request
        guard runID == request.runID, requestHash == store.manifest.requestHash,
            RecoveryScenario(command: request.command) == measurement.scenario,
            request.resumedFrom == nil, !measurement.synthetic,
            let data = request.selectionJSON, let selection = try? JSONDecoder().decode(Selection.self, from: data)
        else { throw RunContractError.invalidIdentity }
        try AACPDiagnostic.validate(selection)
        guard request.durationSeconds == RecoveryScenario.duration else { throw RunContractError.invalidDuration }
        try Self.validate(measurement)
    }

    static func validate(_ value: RecoveryMeasurement) throws {
        guard !value.synthetic, validIDs(value.beforeIDs), validIDs(value.afterIDs),
            validSnapshot(value.beforeIdle), validSnapshot(value.afterIdle),
            validTime(value.actionSeconds), validTime(value.returnSeconds), validTime(value.wakeSeconds),
            value.shutdown.map({ validTime($0.elapsedSeconds) }) ?? true,
            (value.shutdown != nil) == (value.finding == .shutdownTimedOut),
            value.wakeSeconds == nil || (value.scenario == .sleepWake && value.willSleep),
            value.wakeSeconds.map({ ($0 <= 45) == value.didWake }) ?? true,
            value.wakeSeconds.map({ $0 <= 45 || value.finding == .lateWake
                || value.finding == .shutdownTimedOut }) ?? true,
            value.wakeSeconds.map({ wake in value.returnSeconds.map { wake <= $0 } ?? true }) ?? true,
            !value.didWake || value.willSleep,
            !value.willSleep || value.armed,
            !value.lostA || value.armed,
            value.scenario == .reconnect ? (!value.willSleep && !value.didWake) : !value.lostA,
            value.actionSeconds == nil || value.armed,
            value.returnSeconds == nil || (value.scenario == .reconnect ? value.lostA : value.didWake),
            !value.verifiedReady || (value.afterIdle != nil && value.afterIDs.count == 4 && value.returnSeconds != nil),
            value.second == nil || value.verifiedReady,
            value.afterIdle == nil || value.first?.localStopSucceeded == true,
            (value.beforeIdle == nil) == value.beforeIDs.isEmpty,
            (value.afterIdle == nil) == value.afterIDs.isEmpty,
            !value.armed || value.beforeIdle != nil,
            (value.lostA || value.willSleep) == (value.actionSeconds != nil),
            (value.afterIdle == nil) == (value.returnSeconds == nil)
        else { throw RunContractError.invalidIdentity }
        if let first = value.first {
            let pending = value.finding == .shutdownTimedOut && value.second == nil && value.beforeBRestart == nil
            try validatePreflight(first, pending: pending)
            if value.armed {
                let issue: VoiceIssue? = first.recovered ? .transport : .cleanup
                guard try first.validate(mode: .bAddOutputA, issue: issue).ready else {
                    throw RunContractError.invalidIdentity
                }
            }
        }
        if let second = value.second {
            try validatePreflight(second, pending: value.finding == .shutdownTimedOut)
        }
        if value.finding != .timing {
            guard value.actionSeconds.map({ $0 <= value.scenario.actionLimit }) ?? true,
                value.returnSeconds.map({ (3...45).contains($0) }) ?? true
            else { throw RunContractError.invalidIdentity }
        }
        try validateDefaultRoles(value)
        try validateRestart(value)
        try validateFinding(value)
        guard value.first?.localStopSucceeded != false || value.finding == .stopFailed,
            value.second?.localStopSucceeded != false || value.finding == .stopFailed
        else { throw RunContractError.invalidIdentity }
        if value.finding == .restored { try validateRestored(value) }
    }

    private static func validateDefaultRoles(_ value: RecoveryMeasurement) throws {
        let hasDiagnostics = value.defaultsBeforeSleep != nil || value.defaultsAfterWake != nil
            || value.wakePolicy != nil || value.wakeRoleMatches != nil
        guard !hasDiagnostics || value.scenario == .sleepWake,
            value.defaultsBeforeSleep == nil || value.armed,
            value.defaultsAfterWake == nil || (value.armed && value.didWake),
            value.wakePolicy == nil || (value.didWake && value.armed)
        else { throw RunContractError.invalidIdentity }
        try validateFallbackLabel(value)
        guard value.wakeRoleMatches == nil || value.wakePolicy == .alertFallback else {
            throw RunContractError.invalidIdentity
        }
        guard let policy = value.wakePolicy else { return }
        guard let before = value.defaultsBeforeSleep, let after = value.defaultsAfterWake,
            let returned = value.returnSeconds, (3...45).contains(returned),
            value.afterIdle != nil, value.beforeIDs.count == 4, value.afterIDs.count == 4
        else { throw RunContractError.invalidIdentity }
        switch policy {
        case .original:
            break
        case .allToB:
            guard before.microphone == .pairA, before.playback == .pairA, before.alerts == .pairA,
                after.microphone == .pairB, after.playback == .pairB, after.alerts == .pairB
            else { throw RunContractError.invalidIdentity }
        case .splitAlerts:
            try validateSplitRoles(before: before, after: after, value: value)
        case .alertFallback:
            guard before.allowsAlertFallback(to: after) else { throw RunContractError.invalidIdentity }
            try validateFallbackIDs(value)
        }
    }

    private static func validateSplitRoles(
        before: RecoveryDefaultRoles, after: RecoveryDefaultRoles, value: RecoveryMeasurement
    ) throws {
        let fromA = before.microphone == .pairA && before.playback == .pairA
            && after.microphone == .pairB && after.playback == .pairB
        let fromB = before.microphone == .pairB && before.playback == .pairB
            && after.microphone == .pairA && after.playback == .pairA
        guard fromA || fromB, before.alerts == .pairA || before.alerts == .pairB,
            after.alerts == .builtIn
        else { throw RunContractError.invalidIdentity }
        let input = fromA ? 0 : 1
        let output = fromA ? 2 : 3
        let destinationInput = fromA ? 1 : 0
        let destinationOutput = fromA ? 3 : 2
        guard value.beforeIDs[input] != value.afterIDs[destinationInput],
            value.beforeIDs[output] != value.afterIDs[destinationOutput]
        else { throw RunContractError.invalidIdentity }
    }

    private static func validateFinding(_ value: RecoveryMeasurement) throws {
        switch value.finding {
        case .notReady:
            guard !value.armed, value.first == nil, value.second == nil else {
                throw RunContractError.invalidIdentity
            }
        case .noAction:
            guard value.armed, value.first != nil, !value.lostA, !value.willSleep, value.second == nil else {
                throw RunContractError.invalidIdentity
            }
        case .noWake:
            guard value.scenario == .sleepWake, value.first != nil, value.willSleep, !value.didWake,
                value.wakeSeconds == nil, value.second == nil
            else {
                throw RunContractError.invalidIdentity
            }
        case .lateWake:
            guard value.scenario == .sleepWake, value.first != nil, value.willSleep, !value.didWake,
                let wake = value.wakeSeconds, wake > 45, value.second == nil,
                value.returnSeconds == nil, !value.verifiedReady
            else { throw RunContractError.invalidIdentity }
        case .shutdownTimedOut:
            try validateShutdown(value)
        default:
            try validateLaterFinding(value)
        }
    }

    private static func validateLaterFinding(_ value: RecoveryMeasurement) throws {
        if value.finding == .unavailable, value.second != nil { throw RunContractError.invalidIdentity }
        if value.finding == .recheckDeclined {
            let witnessed = value.scenario == .reconnect ? value.lostA : value.didWake
            guard value.armed, witnessed, value.first?.localStopSucceeded == true,
                value.afterIdle != nil, value.afterIDs.count == 4, value.returnSeconds != nil,
                value.second == nil, !value.verifiedReady
            else { throw RunContractError.invalidIdentity }
        }
        if value.finding == .stopFailed {
            let firstFailed = value.first?.localStopSucceeded == false && value.second == nil
            let secondFailed = value.first?.localStopSucceeded == true && value.second?.localStopSucceeded == false
            guard firstFailed || secondFailed else { throw RunContractError.invalidIdentity }
        }
    }

    private static func validateShutdown(_ value: RecoveryMeasurement) throws {
        guard value.shutdown != nil else { throw RunContractError.invalidIdentity }
        if let second = value.second {
            guard value.first?.localStopSucceeded == true, second.localStopSucceeded == nil,
                !second.recovered, second.issue != nil
            else { throw RunContractError.invalidIdentity }
        } else if value.beforeBRestart != nil {
            guard value.first?.localStopSucceeded == true, value.verifiedReady else {
                throw RunContractError.invalidIdentity
            }
        } else {
            guard let first = value.first, first.localStopSucceeded == nil, !first.recovered,
                first.issue != nil, value.afterIdle == nil, value.returnSeconds == nil, !value.verifiedReady
            else { throw RunContractError.invalidIdentity }
        }
    }

    private static func validateRestored(_ value: RecoveryMeasurement) throws {
        guard let first = value.first, let second = value.second,
            value.armed, value.verifiedReady,
            value.scenario == .reconnect ? value.lostA : (value.willSleep && value.didWake),
            let action = value.actionSeconds, (0...value.scenario.actionLimit).contains(action),
            let returned = value.returnSeconds, (3...45).contains(returned),
            value.beforeIDs.count == 4, value.afterIDs.count == 4,
            value.beforeIdle != nil, value.afterIdle != nil,
            first.localStopSucceeded == true, second.localStopSucceeded == true,
            first.issue != .format, first.issue != .timing,
            second.issue == nil, second.recovered
        else { throw RunContractError.invalidIdentity }
        let firstResult = try first.validate(mode: .bAddOutputA, issue: first.recovered ? .transport : .cleanup)
        let secondResult = try second.validate(mode: .bAddOutputA, issue: nil)
        guard firstResult.ready, secondResult.ready else { throw RunContractError.invalidIdentity }
    }

    private static func validIDs(_ ids: [UInt32]) -> Bool {
        ids.isEmpty || (ids.count == 4 && Set(ids).count == 4 && ids.allSatisfy { $0 > 1 })
    }

    private static func validTime(_ value: Double?) -> Bool {
        value.map { $0.isFinite && $0 >= 0 } ?? true
    }

    private static func validSnapshot(_ snapshot: SilentRoutes.Snapshot?) -> Bool {
        guard let snapshot else { return true }
        let formats = [snapshot.aInput, snapshot.bInput, snapshot.aOutput, snapshot.bOutput]
        return formats[0].channels == 1 && formats[1].channels == 1
            && formats.allSatisfy { $0.rate.isFinite && $0.rate > 0 && $0.channels > 0 }
    }
}

private func validateRestart(_ value: RecoveryMeasurement) throws {
    guard (value.beforeBRestart == nil) == (value.bRestartProof == nil) else {
        throw RunContractError.invalidIdentity
    }
    guard let prior = value.beforeBRestart, let proof = value.bRestartProof else { return }
    guard proof.virtualToVoice, proof.silentSeconds.isFinite, (3...3.35).contains(proof.silentSeconds),
        proof.voiceSeconds.isFinite, proof.voiceSeconds >= 0.5,
        proof.idleSeconds.isFinite, proof.idleSeconds >= 0.5, proof.idleSeconds < 3,
        value.scenario == .sleepWake, value.armed, value.willSleep, value.didWake,
        value.verifiedReady, value.first?.localStopSucceeded == true,
        [.restored, .unexpectedChange, .timing, .unavailable, .preflightFailed,
         .stopFailed, .shutdownTimedOut, .verificationFailed, .unstable].contains(value.finding),
        !prior.synthetic, prior.issue == .input, prior.recovered, prior.localStopSucceeded == true,
        prior.starts.isEmpty, let stages = prior.inputStages, stages.isEmpty,
        let failure = prior.inputFailure, failure.stage == .inputB, failure.role == .bInput,
        failure.reason == .noSignal, failure.aInput == nil, failure.formatIssue == nil,
        failure.bInput.sampleBuffers > 0, failure.bInput.frames > 0,
        failure.bInput.nonzeroSamples == 0
    else { throw RunContractError.invalidIdentity }
    try validatePreflight(prior, pending: false)
}

private func validatePreflight(_ preflight: OutputPreflight, pending: Bool) throws {
    let issue: VoiceIssue? = !preflight.recovered ? .cleanup : (preflight.issue == nil ? nil : .transport)
    _ = try preflight.validate(mode: .bAddOutputA, issue: issue)
    guard pending ? preflight.localStopSucceeded == nil : preflight.localStopSucceeded != nil else {
        throw RunContractError.invalidIdentity
    }
}

private func validateFallbackLabel(_ value: RecoveryMeasurement) throws {
    guard value.returnSeconds != nil, let before = value.defaultsBeforeSleep,
        let after = value.defaultsAfterWake, before.allowsAlertFallback(to: after)
    else { return }
    guard value.wakePolicy == .alertFallback else { throw RunContractError.invalidIdentity }
}

private func validateFallbackIDs(_ value: RecoveryMeasurement) throws {
    let reused = value.beforeIDs.enumerated().contains { index, id in
        value.afterIDs.enumerated().contains { $0.offset != index && $0.element == id }
    }
    guard reused else {
        guard value.wakeRoleMatches == nil else { throw RunContractError.invalidIdentity }
        return
    }
    let expected = zip(value.beforeIDs, value.afterIDs).map {
        RecoveryRoleMatch(beforeID: $0.0, afterID: $0.1)
    }
    guard value.wakeRoleMatches == expected else { throw RunContractError.invalidIdentity }
}
