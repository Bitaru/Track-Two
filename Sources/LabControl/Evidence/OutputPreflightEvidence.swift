import ConversationCore
import Foundation

extension OutputPreflight {
    func validate(mode: OutputMode, issue: VoiceIssue?) throws -> (ready: Bool, routes: SilentRoutes.Snapshot?) {
        guard !synthetic, recovered || issue == .cleanup,
            issue != .cleanup || !recovered,
            self.issue != .cleanup || !recovered
        else { throw RunContractError.invalidIdentity }
        let expected = mode.startsALast ? [false, true] : (mode.onlyOutputB ? [false] : [true, false])
        guard starts.count <= expected.count,
            starts.map(\.destinationA) == Array(expected.prefix(starts.count))
        else { throw RunContractError.invalidIdentity }
        try validateStarts(starts, mode: mode)
        let stages = inputStages
        if mode.requiredInputStages == 0 {
            guard stages == nil else { throw RunContractError.invalidIdentity }
        } else {
            guard let stages, stages.count <= mode.requiredInputStages else {
                throw RunContractError.invalidIdentity
            }
            let startCount = stages.isEmpty ? 0 : (mode.startsALast && stages.count == 3 ? 2 : 1)
            guard starts.count == startCount else { throw RunContractError.invalidIdentity }
            try validateInputStages(stages, starts: starts, mode: mode)
        }
        let ready = starts.count == expected.count && (stages?.count ?? 0) == mode.requiredInputStages
        if let inputFailure {
            try inputFailure.validate(mode: mode, issue: self.issue, stages: stages, starts: starts)
        }
        guard ready || self.issue != nil else { throw RunContractError.invalidIdentity }
        if ready && self.issue != nil {
            guard issue != nil && issue != .responseTimeout else { throw RunContractError.invalidIdentity }
        }
        return (ready, stages?.last?.routes ?? starts.last?.routes)
    }

    private func validateInputStages(
        _ stages: [OutputInputStage], starts: [OutputStart], mode: OutputMode
    ) throws {
        for (index, stage) in stages.enumerated() {
            let duration = index == 0 ? 3.0 : 10.0
            let formats = [stage.routes.aInput, stage.routes.bInput, stage.routes.aOutput, stage.routes.bOutput]
            guard stage.withA == (index > 0),
                stage.seconds.isFinite, stage.seconds >= duration, stage.seconds <= duration + 0.35,
                stage.routes.aInput.channels == 1, stage.routes.bInput.channels == 1,
                formats.allSatisfy({ $0.rate.isFinite && $0.rate > 0 && $0.channels > 0 }),
                stage.bFrames > 0, stage.bNonzeroSamples > 0, stage.bNonzeroSamples <= stage.bFrames,
                stage.outputFrames > 0, stage.outputCallbacks > 0, stage.outputCallbacks <= stage.outputFrames
            else { throw RunContractError.invalidIdentity }
            if index == 0 {
                let start = starts[0]
                guard stage.aFrames == nil, stage.aNonzeroSamples == nil,
                    stage.routes == start.routes, stage.seconds == start.seconds,
                    stage.outputFrames == start.frames, stage.outputCallbacks == start.callbacks
                else { throw RunContractError.invalidIdentity }
            } else {
                guard let frames = stage.aFrames, let nonzero = stage.aNonzeroSamples,
                    frames > 0, nonzero > 0, nonzero <= frames,
                    stage.routes.bInput == stages[index - 1].routes.bInput,
                    stage.routes.bOutput == stages[index - 1].routes.bOutput
                else { throw RunContractError.invalidIdentity }
                if index == 2 {
                    let start = starts[1]
                    guard mode.startsALast, stage.routes.aInput == stages[1].routes.aInput,
                        stage.routes == start.routes, stage.seconds == start.seconds
                    else { throw RunContractError.invalidIdentity }
                }
            }
        }
    }

    private func validateStarts(_ starts: [OutputStart], mode: OutputMode) throws {
        for (index, start) in starts.enumerated() {
            let duration = index == 0 ? 3.0 : 10.0
            let formats = [start.routes.aInput, start.routes.bInput, start.routes.aOutput, start.routes.bOutput]
            guard start.seconds.isFinite, start.seconds >= duration, start.seconds <= duration + 0.35,
                start.frames > 0, start.callbacks > 0, start.callbacks <= start.frames,
                start.routes.aInput.channels == 1, start.routes.bInput.channels == 1,
                formats.allSatisfy({ $0.rate.isFinite && $0.rate > 0 && $0.channels > 0 })
            else { throw RunContractError.invalidIdentity }
            if index > 0 && mode == .abNoMics {
                guard starts[index - 1].routes.aOutput == start.routes.aOutput else {
                    throw RunContractError.invalidIdentity
                }
            }
        }
    }
}
