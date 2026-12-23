import ConversationCore
import Foundation

extension OutputMeasurement {
    var outcome: RunOutcome {
        if let preflight = microphonePreflight {
            if !preflight.recovered || preflight.issue != nil || preflight.finding != nil { return .failed }
        }
        if let preflight = outputPreflight, !preflight.recovered || preflight.issue != nil { return .failed }
        guard (try? validateOutputStructure()) != nil else { return .failed }
        let blind = phases.dropFirst(mode == .pitchPairs ? 2 : 0)
        if zip(rounds, blind).contains(where: { round, phase in
            mode == .pitchPairs ? round.answer != phase.toneCue?.expectedAnswer : !round.matches
        }) {
            return .failed
        }
        if let issue { return issue == .responseTimeout ? .pending : .failed }
        return rounds.count == mode.roundCount ? .passed : .pending
    }
}

struct OutputEvidence: Codable, Sendable {
    let runID: String
    let requestHash: String
    let measurement: OutputMeasurement

    struct Trial: Codable, Equatable {
        let targetEar: String
        let response: String?
        let matches: Bool?
        let noAnswer: Bool
        let leftHz: Int?
        let rightHz: Int?
        let targetPitch: String?
    }

    private enum CodingKeys: String, CodingKey {
        case runID, requestHash, measurement, trials
    }

    init(runID: String, requestHash: String, measurement: OutputMeasurement) {
        self.runID = runID
        self.requestHash = requestHash
        self.measurement = measurement
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runID = try container.decode(String.self, forKey: .runID)
        requestHash = try container.decode(String.self, forKey: .requestHash)
        measurement = try container.decode(OutputMeasurement.self, forKey: .measurement)
        try measurement.validateOutputStructure()
        guard try container.decode([Trial].self, forKey: .trials) == trials else {
            throw RunContractError.invalidIdentity
        }
    }

    var trials: [Trial] {
        let pitch = measurement.mode == .pitchPairs
        let phases = measurement.phases.dropFirst(pitch ? 2 : 0)
        return phases.enumerated().map { index, phase in
            let target: String
            switch phase.direction {
            case .aToB: target = "right"
            case .bToA: target = "left"
            case .both: target = "both"
            case .silent: target = "neither"
            }
            let round = index < measurement.rounds.count ? measurement.rounds[index] : nil
            return Trial(
                targetEar: target, response: round?.answer.rawValue,
                matches: round.map { pitch ? $0.answer == phase.toneCue?.expectedAnswer : $0.matches },
                noAnswer: round == nil, leftHz: pitch ? phase.toneCue?.left?.rawValue : nil,
                rightHz: pitch ? phase.toneCue?.right?.rawValue : nil,
                targetPitch: pitch ? phase.toneCue?.expectedAnswer?.rawValue : nil)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(runID, forKey: .runID)
        try container.encode(requestHash, forKey: .requestHash)
        try container.encode(measurement, forKey: .measurement)
        try container.encode(trials, forKey: .trials)
    }

    func save(store: RunStore) throws {
        try validate(store: store)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(self).write(
            to: store.directory.appendingPathComponent("output-control.json"), options: .atomic)
    }

    static func read(store: RunStore, result: RunResult) throws -> Self? {
        guard let mode = OutputMode(command: store.request.command) else { return nil }
        guard store.request.durationSeconds == mode.duration else { throw RunContractError.invalidDuration }
        guard GateName.allCases.allSatisfy({ result.gates[$0]?.status == .notTested }) else {
            throw RunContractError.invalidGate
        }
        let file = store.directory.appendingPathComponent("output-control.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            if result.outcome == .passed { throw RunContractError.incompleteResult }
            return nil
        }
        let evidence = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        try evidence.validate(store: store)
        guard evidence.measurement.outcome == result.outcome else { throw RunContractError.invalidIdentity }
        return evidence
    }

    private func validate(store: RunStore) throws {
        guard let mode = OutputMode(command: store.request.command), mode == measurement.mode,
            runID == store.request.runID, requestHash == store.manifest.requestHash
        else {
            throw RunContractError.invalidIdentity
        }
        guard store.request.durationSeconds == mode.duration else { throw RunContractError.invalidDuration }
        try measurement.validateOutputStructure()
        guard measurement.phases.allSatisfy({ $0.acousticBlock == nil && $0.delayFrames == nil }) else {
            throw RunContractError.invalidIdentity
        }
        let (ready, routes) = try validatePreflight(mode: mode)
        if !ready {
            guard measurement.phases.isEmpty, measurement.rounds.isEmpty,
                measurement.issue == .preflight || measurement.issue == .cleanup
            else {
                throw RunContractError.invalidIdentity
            }
            return
        }
        guard measurement.issue != .preflight, let routes else { throw RunContractError.invalidIdentity }
        try validatePhases(routes: routes)
    }

    private func validatePreflight(mode: OutputMode) throws -> (Bool, SilentRoutes.Snapshot?) {
        if mode == .baMics { return try validateMicrophonePreflight() }
        return try validateOutputPreflight(mode: mode)
    }

    private func validateMicrophonePreflight() throws -> (Bool, SilentRoutes.Snapshot?) {
        guard let preflight = measurement.microphonePreflight, measurement.outputPreflight == nil,
            !preflight.synthetic, preflight.order == .ba,
            !preflight.windows.contains(where: { $0.stage == .second || $0.stage == .recovery }),
            !preflight.transitions.contains(where: { $0.stage == .second || $0.stage == .recovery }),
            preflight.recovered || measurement.issue == .cleanup,
            measurement.issue != .cleanup || !preflight.recovered,
            preflight.issue != .cleanup || !preflight.recovered
        else { throw RunContractError.invalidIdentity }
        try SilentEvidence.validate(preflight, voicePrefix: true)
        let ready = preflight.stage == .second && preflight.finding == nil
        if ready && preflight.issue != nil {
            guard measurement.issue != nil && measurement.issue != .responseTimeout else {
                throw RunContractError.invalidIdentity
            }
        }
        return (ready, preflight.transitions.last?.routes)
    }

    private func validateOutputPreflight(mode: OutputMode) throws -> (Bool, SilentRoutes.Snapshot?) {
        guard let preflight = measurement.outputPreflight, measurement.microphonePreflight == nil else {
            throw RunContractError.invalidIdentity
        }
        return try preflight.validate(mode: mode, issue: measurement.issue)
    }

    private func validatePhases(routes: SilentRoutes.Snapshot) throws {
        let phases = measurement.phases
        var previousA: VoiceStats?
        var previousB: VoiceStats?
        for (index, phase) in phases.enumerated() {
            let interrupted =
                measurement.issue != nil && measurement.issue != .responseTimeout
                && index == phases.count - 1
            guard phase.seconds.isFinite, phase.seconds > 0, phase.seconds <= 1.25,
                interrupted || phase.seconds >= 0.75
            else { throw RunContractError.invalidIdentity }
            try VoiceEvidence.validateStats(
                phase.aToB, previous: previousA, rates: (routes.aInput.rate, routes.bOutput.rate),
                enabled: phase.direction.sendsA, requireSignal: !interrupted)
            if measurement.mode.onlyOutputB {
                let stats = phase.bToA
                try VoiceEvidence.validateStats(
                    stats, previous: previousB, rates: (routes.bInput.rate, routes.aOutput.rate),
                    enabled: false, requireSignal: false)
                guard stats.acceptedFrames == 0, stats.renderedFrames == 0, stats.nonzeroFrames == 0,
                    stats.underflows == 0, stats.overflows == 0, stats.droppedFrames == 0,
                    stats.discontinuities == 0, stats.queuedFrames == 0, stats.highWaterFrames == 0,
                    stats.peak == 0, stats.correctionPPM == 0
                else {
                    throw RunContractError.invalidIdentity
                }
            } else {
                try VoiceEvidence.validateStats(
                    phase.bToA, previous: previousB, rates: (routes.bInput.rate, routes.aOutput.rate),
                    enabled: phase.direction.sendsB, requireSignal: !interrupted)
            }
            previousA = phase.aToB
            previousB = phase.bToA
        }
    }
}
