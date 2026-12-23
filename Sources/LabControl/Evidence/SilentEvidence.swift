import ConversationCore
import Foundation

struct SilentTransition: Codable, Sendable {
    let stage: SilentPlayback.Stage
    let routes: SilentRoutes.Snapshot
}

enum SilentIssue: String, Codable, Sendable {
    case route, input, output, format, timing, cleanup
}

struct SilentMeasurement: Codable, Sendable {
    let synthetic: Bool
    let order: StagedOrder
    let windows: [SilentPlayback.Window]
    let transitions: [SilentTransition]
    let finding: SilentPlayback.Finding?
    let stage: SilentPlayback.Stage
    let issue: SilentIssue?
    let recovered: Bool

    var outcome: RunOutcome {
        if issue != nil || !recovered { return .failed }
        if let finding, finding != .sustained { return .failed }
        return !synthetic && finding == .sustained ? .passed : .pending
    }
}

struct SilentEvidence: Codable, Sendable {
    let runID: String
    let requestHash: String
    let measurement: SilentMeasurement

    static let duration = 10.0

    static func order(command: String) -> StagedOrder? {
        switch command {
        case "silent-playback-ab": .ab
        case "silent-playback-ba": .ba
        default: nil
        }
    }

    func save(store: RunStore) throws {
        try JSONEncoder().encode(self).write(
            to: store.directory.appendingPathComponent("silent.json"), options: .atomic)
    }

    static func read(store: RunStore, result: RunResult) throws -> Self? {
        guard let order = order(command: store.request.command) else { return nil }
        guard store.request.durationSeconds == duration else { throw RunContractError.invalidDuration }
        guard GateName.allCases.allSatisfy({ result.gates[$0]?.status == .notTested }) else {
            throw RunContractError.invalidGate
        }
        let file = store.directory.appendingPathComponent("silent.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            if result.outcome == .passed { throw RunContractError.incompleteResult }
            return nil
        }
        let evidence = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        let measurement = evidence.measurement
        guard evidence.runID == store.request.runID, evidence.requestHash == store.manifest.requestHash,
            !measurement.synthetic, measurement.order == order, measurement.outcome == result.outcome,
            measurement.recovered || measurement.issue != nil,
            measurement.issue != .cleanup || !measurement.recovered,
            measurement.finding == nil || measurement.issue == nil || measurement.issue == .cleanup,
            measurement.finding != nil || measurement.issue != nil
        else { throw RunContractError.invalidIdentity }
        try validate(measurement)
        return evidence
    }

    static func validate(_ measurement: SilentMeasurement, voicePrefix: Bool = false) throws {
        var policy = SilentPlayback(order: measurement.order)
        var stages: [SilentPlayback.Stage] = []
        do {
            for window in measurement.windows {
                if stages.last != policy.stage { stages.append(policy.stage) }
                try policy.observe(window)
            }
        } catch { throw RunContractError.invalidIdentity }
        guard policy.stage == measurement.stage, policy.finding == measurement.finding else {
            throw RunContractError.invalidIdentity
        }
        if stages.last != policy.stage && !(voicePrefix && policy.stage == .second) {
            stages.append(policy.stage)
        }
        let actual = measurement.transitions.map(\.stage)
        let mayInterrupt =
            measurement.issue != nil && measurement.finding == nil
            && measurement.windows.last?.stage != policy.stage
            && !(voicePrefix && policy.stage == .second)
        guard actual == stages || (mayInterrupt && actual == Array(stages.dropLast())) else {
            throw RunContractError.invalidIdentity
        }
        try validateTransitions(measurement.transitions, order: measurement.order)
    }

    private static func validateTransitions(_ transitions: [SilentTransition], order: StagedOrder) throws {
        var previous: SilentTransition?
        for transition in transitions {
            let formats = [
                transition.routes.aInput, transition.routes.bInput,
                transition.routes.aOutput, transition.routes.bOutput
            ]
            guard formats.allSatisfy({ $0.rate.isFinite && $0.rate > 0 && $0.channels > 0 }),
                formats[0].channels == 1, formats[1].channels == 1
            else {
                throw RunContractError.invalidIdentity
            }
            if let previous {
                let old = [
                    previous.routes.aInput, previous.routes.bInput,
                    previous.routes.aOutput, previous.routes.bOutput
                ]
                let oldActive = active(previous.stage, order: order)
                let newActive = active(transition.stage, order: order)
                for index in formats.indices where oldActive[index] && newActive[index] {
                    guard old[index] == formats[index] else { throw RunContractError.invalidIdentity }
                }
            }
            previous = transition
        }
    }

    private static func active(_ stage: SilentPlayback.Stage, order: StagedOrder) -> [Bool] {
        let first = stage == .first
        let second = stage == .second
        return [
            true, stage != .anchor,
            stage == .both || (first && order == .ab) || (second && order == .ba),
            stage == .both || (first && order == .ba) || (second && order == .ab)
        ]
    }
}
