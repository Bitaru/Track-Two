import ConversationCore
import Foundation
import RealtimeCore

private struct VoicePhasePlan {
    let direction: VoiceDirection
    let seconds: Double
    let solo: Bool
    var outputMode: OutputMode?
    var toneCue: ToneCue?
}

final class VoiceSession {
    let prompts: any VoicePrompts
    private let cancelled: () -> Bool
    var phases: [VoicePhase] = []
    private(set) var rounds: [SoloRound] = []
    var issue: VoiceIssue?
    private var previousTime = 0.0
    private var stagnant = 0
    private var scratch = [Float](repeating: 0, count: 2_400)

    init(prompts: any VoicePrompts, cancelled: @escaping () -> Bool) {
        self.prompts = prompts
        self.cancelled = cancelled
    }

    func run(transport: any VoiceTransport, command: String, duration: Double, targets: [VoiceDirection]) throws {
        let acoustic = AcousticProgram(command: command)
        let bridge = command == "bridge" || acoustic != nil
        let outputMode = OutputMode(command: command)
        try validateVoiceCommand(command, mode: outputMode, duration: duration, targets: targets)
        try checkCancelled()
        let patch: VoicePatch
        do {
            let limit = voicePatchLimit(duration: duration, bridge: bridge, acoustic: acoustic, mode: outputMode)
            patch = try VoicePatch(routes: transport.routes, limitSeconds: limit)
            guard !bridge || prepareVoiceTiming(patch, duration: duration) else {
                issue = .attachment
                return
            }
        } catch {
            issue = .attachment
            return
        }
        defer { patch.select(.silent) }
        do {
            try transport.connect(patch, microphones: bridge)
        } catch {
            issue = .attachment
            throw error
        }
        previousTime = transport.now()
        guard previousTime.isFinite else {
            issue = .timing
            return
        }
        do {
            try runProgram(command: command, duration: duration, targets: targets, patch: patch, transport: transport)
        } catch is VoiceSessionTiming {
            issue = .timing
        } catch IndependentCapture.Problem.cancelled {
            throw IndependentCapture.Problem.cancelled
        } catch is VoiceTransportFailure {
            issue = issue ?? .transport
            throw VoiceTransportFailure()
        } catch let failure as SilentEventError {
            throw failure
        } catch {
            try checkCancelled()
            issue = .transport
        }
    }

    private func runProgram(
        command: String, duration: Double, targets: [VoiceDirection],
        patch: VoicePatch, transport: any VoiceTransport
    ) throws {
        if let acoustic = AcousticProgram(command: command) {
            try runAcoustic(program: acoustic, patch: patch, transport: transport)
        } else if command == "bridge" {
            let program = try VoiceProgram(seconds: duration)
            try runBridge(program: program, duration: duration, patch: patch, transport: transport)
        } else if OutputMode(command: command) == .pitchPairs {
            try runPitchPairs(targets: targets, patch: patch, transport: transport)
        } else {
            try runSolo(targets: targets, mode: OutputMode(command: command), patch: patch, transport: transport)
        }
    }

    private func runBridge(
        program: VoiceProgram, duration: Double, patch: VoicePatch, transport: any VoiceTransport
    ) throws {
        var offset = 0.0
        while let direction = program.direction(at: offset) {
            let seconds = direction == .both ? duration : 2.0
            try check(transport)
            try prompts.show(.route(direction))
            try check(transport)
            patch.select(direction)
            let plan = VoicePhasePlan(direction: direction, seconds: seconds, solo: false)
            guard try phase(plan, patch: patch, transport: transport) else { return }
            offset += seconds
        }
    }

    private func runSolo(
        targets: [VoiceDirection], mode: OutputMode?, patch: VoicePatch, transport: any VoiceTransport
    ) throws {
        for (offset, direction) in targets.enumerated() {
            let index = offset + 1
            try check(transport)
            try prompts.show(.listen(index))
            try check(transport)
            patch.select(direction)
            let plan = VoicePhasePlan(direction: direction, seconds: 1, solo: true, outputMode: mode)
            guard try phase(plan, patch: patch, transport: transport) else { return }
            // Discard any answer entered before this question became visible.
            _ = prompts.response()
            try prompts.show(.answer(index))
            guard let answer = try answer(transport: transport) else {
                issue = .responseTimeout
                return
            }
            rounds.append(SoloRound(direction: direction, answer: answer))
        }
    }

    private func phase(_ plan: VoicePhasePlan, patch: VoicePatch, transport: any VoiceTransport) throws -> Bool {
        let direction = plan.direction
        let seconds = plan.seconds
        let start = transport.now()
        let end = start + seconds
        guard end.isFinite, end > start else {
            issue = .timing
            return false
        }
        let beforeA = patch.aToB.snapshot()
        let beforeB = patch.bToA.snapshot()
        var positions = [0, 0]
        while transport.now() < end {
            try check(transport)
            if plan.solo {
                if direction.sendsA {
                    try feed(patch.aToB, position: &positions[0], sourceA: true, tone: plan.toneCue?.right)
                }
                if direction.sendsB {
                    try feed(
                        patch.bToA, position: &positions[1], sourceA: plan.outputMode != nil,
                        tone: plan.toneCue?.left)
                }
            }
            let remaining = end - transport.now()
            if remaining > 0 { try sleep(min(0.01, remaining), transport: transport) }
        }
        let elapsed = transport.now() - start
        patch.select(.silent)
        guard elapsed.isFinite, elapsed > 0, elapsed <= seconds + 0.25 else {
            issue = .timing
            return false
        }
        guard try settle(patch, transport: transport) else { return false }
        let afterA = patch.aToB.snapshot()
        let afterB = patch.bToA.snapshot()
        var recorded = VoicePhase(
            direction: direction, seconds: elapsed, aToB: afterA, bToA: afterB, toneCue: plan.toneCue)
        if !plan.solo { recorded.collectTiming(patch) }
        phases.append(recorded)
        if elapsed < seconds - 0.25 {
            issue = .timing
            return false
        }
        let validA = valid(beforeA, afterA, enabled: direction.sendsA)
        let validB = validOutputA(beforeB, afterB, plan: plan)
        guard validA && validB else {
            issue = .noSignal
            return false
        }
        return true
    }

    func settle(_ patch: VoicePatch, transport: any VoiceTransport) throws -> Bool {
        let start = transport.now()
        let deadline = start + 0.05
        guard deadline.isFinite, deadline > start else {
            issue = .timing
            return false
        }
        while !patch.aToB.quiescent() || !patch.bToA.quiescent() {
            try check(transport)
            let remaining = deadline - transport.now()
            guard remaining > 0 else {
                issue = .timing
                return false
            }
            try sleep(min(0.001, remaining), transport: transport)
        }
        try check(transport)
        return true
    }

    private func validOutputA(_ before: VoiceStats, _ after: VoiceStats, plan: VoicePhasePlan) -> Bool {
        guard plan.outputMode?.onlyOutputB == true else { return valid(before, after, enabled: plan.direction.sendsB) }
        return after.renderedFrames == 0 && after.acceptedFrames == 0 && after.nonzeroFrames == 0
    }

    func valid(_ before: VoiceStats, _ after: VoiceStats, enabled: Bool) -> Bool {
        guard after.renderedFrames > before.renderedFrames else { return false }
        if enabled {
            return after.acceptedFrames > before.acceptedFrames && after.nonzeroFrames > before.nonzeroFrames
        }
        return after.acceptedFrames == before.acceptedFrames && after.nonzeroFrames == before.nonzeroFrames
    }

    private func feed(_ lane: VoiceLane, position: inout Int, sourceA: Bool, tone: VoiceTone?) throws {
        let target = Int(lane.inputRate * 0.05)
        let count = min(scratch.count, max(0, target - lane.snapshot().queuedFrames))
        guard count > 0 else { return }
        let accepted = scratch.withUnsafeMutableBufferPointer { buffer in
            let samples = UnsafeMutableBufferPointer(start: buffer.baseAddress!, count: count)
            VirtualSpeaker.fill(
                samples, startFrame: position, rate: lane.inputRate, sourceA: sourceA, cue: true, tone: tone)
            return lane.push(UnsafeRawPointer(samples.baseAddress!), frames: count, float32: true)
        }
        if !accepted {
            issue = .transport
            throw VoiceTransportFailure()
        }
        position += count
    }

    private func answer(transport: any VoiceTransport, pitch: Bool = false) throws -> VoiceAnswer? {
        let start = transport.now()
        let end = start + 10
        guard end.isFinite, end > start else {
            issue = .timing
            throw VoiceSessionTiming()
        }
        while transport.now() < end {
            try check(transport)
            if let answer = prompts.response() {
                try check(transport)
                if transport.now() < end && (!pitch || (answer != .left && answer != .right)) { return answer }
            }
            let remaining = end - transport.now()
            if remaining > 0 { try sleep(min(0.02, remaining), transport: transport) }
        }
        return nil
    }

    private func checkCancelled() throws {
        if cancelled() || prompts.cancelled() { throw IndependentCapture.Problem.cancelled }
    }

    func check(_ transport: any VoiceTransport) throws {
        try checkCancelled()
        try transport.poll()
        let current = transport.now()
        guard current.isFinite, current >= previousTime, current - previousTime <= 0.35 else {
            issue = .timing
            throw VoiceSessionTiming()
        }
        if current == previousTime { stagnant += 1 } else { stagnant = 0 }
        guard stagnant < 100 else {
            issue = .timing
            throw VoiceSessionTiming()
        }
        previousTime = current
    }

    func sleep(_ seconds: Double, transport: any VoiceTransport) throws {
        guard seconds > 0 else { return }
        transport.sleep(seconds)
        try check(transport)
    }
}

extension VoiceSession {
    private func runPitchPairs(
        targets: [VoiceDirection], patch: VoicePatch, transport: any VoiceTransport
    ) throws {
        let cues = try ToneCue.shuffled(for: targets)
        for cue in ToneCue.references {
            try check(transport)
            try prompts.show(.reference(cue == .referenceLow ? .low : .high))
            try check(transport)
            patch.select(cue.direction)
            let plan = VoicePhasePlan(
                direction: cue.direction, seconds: 1, solo: true, outputMode: .pitchPairs, toneCue: cue)
            guard try phase(plan, patch: patch, transport: transport) else { return }
        }
        for (offset, cue) in cues.enumerated() {
            let index = offset + 1
            try check(transport)
            try prompts.show(.listen(index))
            try check(transport)
            patch.select(cue.direction)
            let plan = VoicePhasePlan(
                direction: cue.direction, seconds: 1, solo: true, outputMode: .pitchPairs, toneCue: cue)
            guard try phase(plan, patch: patch, transport: transport) else { return }
            _ = prompts.response()
            try prompts.show(.answer(index))
            guard let answer = try answer(transport: transport, pitch: true) else {
                issue = .responseTimeout
                return
            }
            rounds.append(SoloRound(direction: cue.direction, answer: answer))
        }
    }
}

private func prepareVoiceTiming(_ patch: VoicePatch, duration: Double) -> Bool {
    let capacity = UInt32(min(65_536, Int(ceil(max(duration, 2) * 100))))
    return lab_voice_prepare_timing(patch.aToB.handle, capacity) == 1
        && lab_voice_prepare_timing(patch.bToA.handle, capacity) == 1
}

private func voicePatchLimit(
    duration: Double, bridge: Bool, acoustic: AcousticProgram?, mode: OutputMode?
) -> Double {
    if bridge { return duration + (acoustic == nil ? 5 : 8) }
    return mode == .pitchPairs ? 19 : 5
}

private func validateVoiceCommand(
    _ command: String, mode: OutputMode?, duration: Double, targets: [VoiceDirection]
) throws {
    if let mode {
        guard duration == mode.duration, targets.count == mode.roundCount, mode.acceptsPrefix(targets) else {
            throw SoloProgram.Problem.invalidOrder
        }
    } else {
        guard VoiceEvidence.supports(command) else { throw SoloProgram.Problem.invalidOrder }
        if command == "bridge" {
            try VoiceTrial.validateBridge(duration: duration, targets: targets)
        } else if let acoustic = AcousticProgram(command: command) {
            guard duration == acoustic.duration, targets.isEmpty else { throw RunContractError.invalidDuration }
        } else {
            _ = try SoloProgram(order: targets)
        }
    }
}

struct VoiceSessionTiming: Error {}
