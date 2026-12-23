import ConversationCore

extension VoiceEvidence {
    static func validateAcousticPreflight(_ measurement: VoiceMeasurement, program: AcousticProgram) throws {
        guard measurement.preflight == nil, let output = measurement.outputPreflight else {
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
        try validateAcoustic(measurement, program: program, routes: routes)
    }

    private static func validateAcoustic(
        _ measurement: VoiceMeasurement, program: AcousticProgram, routes: SilentRoutes.Snapshot
    ) throws {
        let blocks = AcousticProgram.Block.allCases
        guard measurement.rounds.isEmpty, measurement.phases.count <= blocks.count,
            measurement.issue != .responseTimeout,
            measurement.issue != nil || measurement.phases.count == blocks.count
        else { throw RunContractError.invalidIdentity }
        var previousA: VoiceStats?
        var previousB: VoiceStats?
        for (index, phase) in measurement.phases.enumerated() {
            let block = blocks[index]
            let interrupted = measurement.issue != nil && index == measurement.phases.count - 1
            let expectedDirection: VoiceDirection = block == .muted ? .silent : program.direction
            let rate = program.direction == .aToB ? routes.bOutput.rate : routes.aOutput.rate
            guard [16000.0, 24000, 44100, 48000].contains(rate),
                phase.acousticBlock == block, phase.direction == expectedDirection,
                phase.delayFrames == (block == .shifted ? Int(rate / 10) : 0),
                phase.seconds.isFinite, phase.seconds > 0, phase.seconds <= program.seconds(block) + 0.25,
                interrupted || phase.seconds >= program.seconds(block) - 0.25
            else { throw RunContractError.invalidIdentity }
            try validateStats(
                phase.aToB, previous: previousA, rates: (routes.aInput.rate, routes.bOutput.rate),
                enabled: expectedDirection.sendsA, requireSignal: !interrupted)
            try validateStats(
                phase.bToA, previous: previousB, rates: (routes.bInput.rate, routes.aOutput.rate),
                enabled: expectedDirection.sendsB, requireSignal: !interrupted)
            if measurement.issue == nil {
                guard acousticNoFaults(phase.aToB), acousticNoFaults(phase.bToA) else {
                    throw RunContractError.invalidIdentity
                }
            }
            previousA = phase.aToB
            previousB = phase.bToA
        }
    }

    private static func acousticNoFaults(_ stats: VoiceStats) -> Bool {
        stats.underflows == 0 && stats.overflows == 0 && stats.droppedFrames == 0 && stats.discontinuities == 0
    }
}
