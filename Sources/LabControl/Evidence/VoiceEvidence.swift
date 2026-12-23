import ConversationCore
import Foundation

struct VoiceMeasurement: Codable, Sendable {
    let preflight: SilentMeasurement?
    let phases: [VoicePhase]
    let rounds: [SoloRound]
    let issue: VoiceIssue?
    var outputPreflight: OutputPreflight?

    func outcome(command: String) -> RunOutcome {
        if let program = AcousticProgram(command: command) {
            guard issue == nil,
                (try? VoiceEvidence.validate(
                    self, command: command, duration: program.duration)) != nil
            else { return .failed }
            return .passed
        }
        guard (preflight != nil) != (outputPreflight != nil),
            outputPreflight == nil || command == "bridge"
        else { return .failed }
        if let preflight, !preflight.recovered || preflight.issue != nil || preflight.finding != nil {
            return .failed
        }
        if let outputPreflight, !outputPreflight.recovered || outputPreflight.issue != nil { return .failed }
        if issue == .cleanup { return .failed }
        if rounds.contains(where: { !$0.matches }) { return .failed }
        if let issue { return issue == .responseTimeout ? .pending : .failed }
        if command == "bridge" { return .passed }
        guard let correct = try? SoloProgram.validate(rounds) else { return .pending }
        return correct ? .passed : .failed
    }
}

enum VoiceIssue: String, Codable, Sendable {
    case preflight, attachment, transport, timing, responseTimeout, cleanup, noSignal
}

struct VoicePhase: Codable, Sendable {
    let direction: VoiceDirection
    let seconds: Double
    let aToB: VoiceStats
    let bToA: VoiceStats
    var toneCue: ToneCue?
    var acousticBlock: AcousticProgram.Block?
    var delayFrames: Int?
    var timingAToB: VoiceTiming?
    var timingBToA: VoiceTiming?

    mutating func collectTiming(_ patch: VoicePatch) {
        if direction.sendsA {
            timingAToB = VoiceTiming.take(patch.aToB)
            if timingAToB?.tracked == 0 { timingAToB?.delayFrames = delayFrames ?? 0 }
        }
        if direction.sendsB {
            timingBToA = VoiceTiming.take(patch.bToA)
            if timingBToA?.tracked == 0 { timingBToA?.delayFrames = delayFrames ?? 0 }
        }
    }
}

struct VoiceEvidence: Codable, Sendable {
    let runID: String
    let requestHash: String
    let measurement: VoiceMeasurement

    static func supports(_ command: String) -> Bool {
        ["solo-ab", "solo-ba", "bridge"].contains(command) || AcousticProgram(command: command) != nil
    }

    static func validDuration(_ duration: Double, command: String) -> Bool {
        guard duration.isFinite else { return false }
        if let program = AcousticProgram(command: command) { return duration == program.duration }
        switch command {
        case "solo-ab", "solo-ba": return duration == 60
        case "bridge": return (1...300).contains(duration) && duration.rounded(.towardZero) == duration
        default: return false
        }
    }

    func save(store: RunStore) throws {
        try JSONEncoder().encode(self).write(to: store.directory.appendingPathComponent("voice.json"), options: .atomic)
    }

    static func read(store: RunStore, result: RunResult) throws -> Self? {
        let command = store.request.command
        guard supports(command) else { return nil }
        guard validDuration(store.request.durationSeconds, command: command) else {
            throw RunContractError.invalidDuration
        }
        guard GateName.allCases.allSatisfy({ result.gates[$0]?.status == .notTested }) else {
            throw RunContractError.invalidGate
        }
        let file = store.directory.appendingPathComponent("voice.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            if result.outcome == .passed { throw RunContractError.incompleteResult }
            return nil
        }
        let evidence = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        let measurement = evidence.measurement
        guard evidence.runID == store.request.runID, evidence.requestHash == store.manifest.requestHash,
            measurement.outcome(command: command) == result.outcome
        else { throw RunContractError.invalidIdentity }
        try validate(
            measurement, command: command, duration: store.request.durationSeconds,
            fresh: store.request.resumedFrom != nil)
        return evidence
    }

    static func validate(
        _ measurement: VoiceMeasurement, command: String, duration: Double, fresh: Bool = false
    ) throws {
        guard supports(command), validDuration(duration, command: command),
            measurement.phases.allSatisfy({ $0.toneCue == nil }),
            measurement.rounds.allSatisfy({ $0.answer != .low && $0.answer != .high })
        else { throw RunContractError.invalidIdentity }
        let acoustic = AcousticProgram(command: command)
        try validateTiming(measurement, permitsTiming: acoustic != nil
            || (command == "bridge" && measurement.outputPreflight != nil))
        if let program = acoustic {
            try validateAcousticPreflight(measurement, program: program)
            return
        }
        guard measurement.phases.allSatisfy({ $0.acousticBlock == nil && $0.delayFrames == nil }) else {
            throw RunContractError.invalidIdentity
        }
        if let output = measurement.outputPreflight {
            try validateBridgePreflight(output, measurement: measurement, command: command, duration: duration)
            return
        }
        guard let preflight = measurement.preflight, !(fresh && command == "bridge"),
            !preflight.synthetic, preflight.order == (command == "solo-ba" ? .ba : .ab),
            preflight.recovered || measurement.issue == .cleanup || preflight.issue == .cleanup,
            preflight.issue != .cleanup || !preflight.recovered,
            measurement.issue != .cleanup || !preflight.recovered,
            !preflight.windows.contains(where: { $0.stage == .second || $0.stage == .recovery }),
            !preflight.transitions.contains(where: { $0.stage == .second || $0.stage == .recovery })
        else {
            throw RunContractError.invalidIdentity
        }
        try SilentEvidence.validate(preflight, voicePrefix: true)
        let ready = preflight.stage == .second && preflight.finding == nil
        if !ready {
            guard measurement.issue == .preflight || measurement.issue == .cleanup,
                measurement.phases.isEmpty, measurement.rounds.isEmpty,
                preflight.finding != nil || preflight.issue != nil || measurement.issue == .preflight
            else {
                throw RunContractError.invalidIdentity
            }
        } else {
            guard measurement.issue != .preflight,
                preflight.issue == nil || (measurement.issue != nil && measurement.issue != .responseTimeout)
            else { throw RunContractError.invalidIdentity }
            guard let routes = preflight.transitions.last?.routes else { throw RunContractError.invalidIdentity }
            try validateActive(measurement, command: command, duration: duration, routes: routes)
        }
    }

    private static func validateTiming(_ measurement: VoiceMeasurement, permitsTiming: Bool) throws {
        // Older runs can lack timing or the paired output fields. Never mix formats in one run.
        let first = measurement.phases.first { $0.timingAToB != nil || $0.timingBToA != nil }
        let timing = first?.timingAToB ?? first?.timingBToA
        let required = (timing: timing != nil, schedule: timing?.outputSchedule != nil)
        var previousA: UInt64 = 0
        var previousB: UInt64 = 0
        for phase in measurement.phases {
            guard phase.aToB.acceptedFrames >= previousA, phase.bToA.acceptedFrames >= previousB else {
                throw RunContractError.invalidIdentity
            }
            try validateTimingDirection(
                phase.timingAToB, enabled: phase.direction.sendsA,
                required: required, permitsTiming: permitsTiming,
                limits: (phase.delayFrames ?? 0, phase.aToB.acceptedFrames - previousA))
            try validateTimingDirection(
                phase.timingBToA, enabled: phase.direction.sendsB,
                required: required, permitsTiming: permitsTiming,
                limits: (phase.delayFrames ?? 0, phase.bToA.acceptedFrames - previousB))
            previousA = phase.aToB.acceptedFrames
            previousB = phase.bToA.acceptedFrames
        }
    }

    private static func validateTimingDirection(
        _ timing: VoiceTiming?, enabled: Bool, required: (timing: Bool, schedule: Bool), permitsTiming: Bool,
        limits: (delay: Int, acceptedFrames: UInt64)
    ) throws {
        guard let timing else {
            if required.timing && enabled { throw RunContractError.invalidIdentity }
            return
        }
        guard permitsTiming, enabled, (timing.outputSchedule != nil) == required.schedule,
            timing.valid(delay: limits.delay, acceptedFrames: limits.acceptedFrames)
        else {
            throw RunContractError.invalidIdentity
        }
    }

    private static func validateBridgePreflight(
        _ output: OutputPreflight, measurement: VoiceMeasurement, command: String, duration: Double
    ) throws {
        guard command == "bridge", measurement.preflight == nil else {
            throw RunContractError.invalidIdentity
        }
        let (ready, routes) = try output.validate(mode: .bAddOutputA, issue: measurement.issue)
        if !ready {
            guard measurement.phases.isEmpty, measurement.rounds.isEmpty,
                measurement.issue == .preflight || measurement.issue == .cleanup
            else { throw RunContractError.invalidIdentity }
            return
        }
        guard measurement.issue != .preflight, let routes else { throw RunContractError.invalidIdentity }
        try validateActive(measurement, command: command, duration: duration, routes: routes)
    }

    private static func validateActive(
        _ measurement: VoiceMeasurement, command: String, duration: Double, routes: SilentRoutes.Snapshot
    ) throws {
        let bridge = command == "bridge"
        let maxPhases = bridge ? 3 : 4
        guard measurement.phases.count <= maxPhases, measurement.rounds.count <= 4,
            !bridge || measurement.rounds.isEmpty,
            measurement.issue != .responseTimeout
                || (!bridge && measurement.rounds.count < 4
                    && measurement.phases.count == measurement.rounds.count + 1),
            measurement.issue != nil || measurement.phases.count == maxPhases
        else { throw RunContractError.invalidIdentity }
        if !bridge {
            guard Set(measurement.phases.map(\.direction)).count == measurement.phases.count,
                measurement.rounds.count <= measurement.phases.count,
                measurement.phases.count - measurement.rounds.count <= 1,
                zip(measurement.rounds, measurement.phases).allSatisfy({ $0.0.direction == $0.1.direction }),
                measurement.issue != nil || measurement.rounds.count == 4
            else { throw RunContractError.invalidIdentity }
        }
        var previousA: VoiceStats?
        var previousB: VoiceStats?
        for (index, phase) in measurement.phases.enumerated() {
            let expected: Double = bridge ? (index == 2 ? duration : 2) : 1
            let interrupted =
                measurement.issue != nil && index == measurement.phases.count - 1
                && measurement.issue != .responseTimeout
            guard phase.seconds.isFinite, phase.seconds > 0, phase.seconds <= expected + 0.25,
                interrupted || phase.seconds >= expected - 0.25,
                !bridge || phase.direction == [VoiceDirection.aToB, .bToA, .both][index]
            else {
                throw RunContractError.invalidIdentity
            }
            try validateStats(
                phase.aToB, previous: previousA, rates: (routes.aInput.rate, routes.bOutput.rate),
                enabled: phase.direction.sendsA,
                requireSignal: !interrupted)
            try validateStats(
                phase.bToA, previous: previousB, rates: (routes.bInput.rate, routes.aOutput.rate),
                enabled: phase.direction.sendsB,
                requireSignal: !interrupted)
            previousA = phase.aToB
            previousB = phase.bToA
        }
    }

    static func validateStats(
        _ stats: VoiceStats, previous: VoiceStats?, rates: (input: Double, output: Double),
        enabled: Bool, requireSignal: Bool
    ) throws {
        guard stats.inputRate == rates.input, stats.outputRate == rates.output,
            [16000.0, 24000, 44100, 48000].contains(rates.input),
            [16000.0, 24000, 44100, 48000].contains(rates.output),
            stats.correctionPPM.isFinite, abs(stats.correctionPPM) <= 2000,
            stats.peak.isFinite, stats.peak >= 0, stats.peak <= 0.08000001,
            stats.capacityFrames == Int(ceil(rates.input * 0.12)) + 2,
            stats.queuedFrames >= 0, stats.queuedFrames <= stats.highWaterFrames,
            stats.highWaterFrames <= stats.capacityFrames, !stats.invalidated,
            stats.nonzeroFrames <= stats.renderedFrames,
            (stats.nonzeroFrames == 0) == (stats.peak == 0)
        else { throw RunContractError.invalidIdentity }
        if let previous {
            guard stats.acceptedFrames >= previous.acceptedFrames, stats.renderedFrames >= previous.renderedFrames,
                stats.nonzeroFrames >= previous.nonzeroFrames, stats.underflows >= previous.underflows,
                stats.overflows >= previous.overflows, stats.droppedFrames >= previous.droppedFrames,
                stats.discontinuities >= previous.discontinuities, stats.highWaterFrames >= previous.highWaterFrames,
                stats.peak >= previous.peak
            else { throw RunContractError.invalidIdentity }
        }
        let nonzero = stats.nonzeroFrames - (previous?.nonzeroFrames ?? 0)
        let accepted = stats.acceptedFrames - (previous?.acceptedFrames ?? 0)
        let rendered = stats.renderedFrames - (previous?.renderedFrames ?? 0)
        guard nonzero <= rendered, !requireSignal || rendered > 0,
            enabled ? (!requireSignal || (nonzero > 0 && accepted > 0)) : (nonzero == 0 && accepted == 0)
        else { throw RunContractError.invalidIdentity }
    }
}
