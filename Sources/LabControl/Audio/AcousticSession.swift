import ConversationCore
import Foundation

private struct AcousticPosition {
    let slot: Int
    let start: Double
}

extension VoiceSession {
    func runAcoustic(program: AcousticProgram, patch: VoicePatch, transport: any VoiceTransport) throws {
        patch.select(.silent)
        try prompts.show(.acousticQuiet)
        let start = transport.now() + 2.0
        guard start.isFinite else { throw VoiceSessionTiming() }
        try acousticWait(until: start, transport: transport)
        var slot = 0
        for block in AcousticProgram.Block.allCases {
            let position = AcousticPosition(slot: slot, start: start)
            guard
                try acousticBlock(
                    block, program: program, position: position, patch: patch, transport: transport
                )
            else { return }
            slot += program.count(block)
        }
    }

    private func acousticBlock(
        _ block: AcousticProgram.Block, program: AcousticProgram, position: AcousticPosition,
        patch: VoicePatch, transport: any VoiceTransport
    ) throws -> Bool {
        let expected = position.start + Double(position.slot) * AcousticProgram.interval
        try check(transport)
        guard abs(transport.now() - expected) <= 0.25 else { throw VoiceSessionTiming() }
        let beforeA = patch.aToB.snapshot()
        let beforeB = patch.bToA.snapshot()
        let direction: VoiceDirection = block == .muted ? .silent : program.direction
        let delay: Int
        if block == .shifted {
            delay = try patch.selectShifted(direction)
        } else {
            patch.select(direction)
            delay = 0
        }
        let phaseStart = transport.now()
        for index in position.slot..<(position.slot + program.count(block)) {
            let onset = position.start + Double(index) * AcousticProgram.interval
            try acousticWait(until: onset, transport: transport)
            guard abs(transport.now() - onset) <= 0.25 else { throw VoiceSessionTiming() }
            try prompts.show(.acousticPulse(index + 1))
            try acousticWait(until: onset + 0.6, transport: transport)
            try prompts.show(.acousticQuiet)
        }
        let end = expected + program.seconds(block)
        try acousticWait(until: end, transport: transport)
        let elapsed = transport.now() - phaseStart
        patch.select(.silent)
        guard abs(transport.now() - end) <= 0.25 else { throw VoiceSessionTiming() }
        guard try settle(patch, transport: transport) else { return false }
        let afterA = patch.aToB.snapshot()
        let afterB = patch.bToA.snapshot()
        var phase = VoicePhase(direction: direction, seconds: elapsed, aToB: afterA, bToA: afterB, toneCue: nil)
        phase.acousticBlock = block
        phase.delayFrames = delay
        phase.collectTiming(patch)
        phases.append(phase)
        guard valid(beforeA, afterA, enabled: direction.sendsA),
            valid(beforeB, afterB, enabled: direction.sendsB)
        else {
            issue = .noSignal
            return false
        }
        return true
    }

    private func acousticWait(until deadline: Double, transport: any VoiceTransport) throws {
        guard deadline.isFinite else { throw VoiceSessionTiming() }
        while transport.now() < deadline {
            try check(transport)
            let remaining = deadline - transport.now()
            if remaining > 0 { try sleep(min(0.01, remaining), transport: transport) }
        }
        try check(transport)
    }
}
