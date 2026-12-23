import ConversationCore
import Testing

@testable import LabControl

private final class VoiceTestPrompts: VoicePrompts {
    var cues: [VoiceCue] = []
    var answers: [VoiceAnswer] = []
    var answering = false
    var stopped = false
    func ready() -> Bool { false }
    func cancelled() -> Bool { stopped }
    func show(_ cue: VoiceCue) throws {
        cues.append(cue)
        if case .answer = cue { answering = true } else { answering = false }
    }
    func response() -> VoiceAnswer? {
        guard answering, !answers.isEmpty else { return nil }
        answering = false
        return answers.removeFirst()
    }
    func close() {}
}

final class VoiceTestTransport: VoiceTransport {
    let routes: SilentRoutes.Snapshot
    var patch: VoicePatch?
    var microphones = false
    var clock = 0.0
    var missingOutput = false
    var missingOutputA = false
    var missingOutputB = false
    var captureOutput: ((Bool, [Float]) -> Void)?
    var missingMicrophoneA = false
    var missingMicrophoneB = false
    var fault = false
    var failConnect = false
    var frozen = false
    var failAt: Double?
    var onSleep: ((Double) -> Void)?
    var sourceLeak = false
    var mutedLeak = false
    var expectedDirection: (() -> VoiceDirection?)?
    var outputAHasSignal = false
    var outputBHasSignal = false
    init() {
        let format = SilentRoutes.Format(rate: 24_000, channels: 1)
        routes = SilentRoutes.Snapshot(aInput: format, bInput: format, aOutput: format, bOutput: format)
    }
    func connect(_ patch: VoicePatch, microphones: Bool) throws {
        self.patch = patch
        self.microphones = microphones
        if failConnect { throw VoiceTransportFailure() }
    }
    func poll() throws {
        if fault || (failAt.map { clock >= $0 } ?? false) { throw VoiceTransportFailure() }
    }
    func now() -> Double { clock }
    func sleep(_ seconds: Double) {
        if !frozen { clock += seconds }
        onSleep?(clock)
        guard let patch else { return }
        let count = Int((seconds * 24_000).rounded())
        guard count > 0 else { return }
        for index in 0..<2 {
            let missing = index == 0 ? missingMicrophoneA : missingMicrophoneB
            if microphones && !missing {
                let samples = [Float](repeating: index == 0 ? 0.1 : -0.1, count: count)
                samples.withUnsafeBytes {
                    _ = patch.input(sourceA: index == 0).push($0.baseAddress!, frames: count, float32: true)
                }
            }
            let destinationA = index == 1
            if !missingOutput && !(destinationA ? missingOutputA : missingOutputB) {
                var output = [Float](repeating: 0, count: count)
                output.withUnsafeMutableBufferPointer {
                    _ = patch.output(destinationA: destinationA).render($0.baseAddress!, frames: count, channels: 1)
                }
                captureOutput?(destinationA, output)
                if microphones {
                    if let direction = expectedDirection?() {
                        let enabled = index == 0 ? direction.sendsA : direction.sendsB
                        mutedLeak = mutedLeak || (!enabled && output.contains { $0 != 0 })
                    }
                    if index == 0 {
                        outputBHasSignal = outputBHasSignal || output.contains { $0 > 0 }
                        sourceLeak = sourceLeak || output.contains { $0 < 0 }
                    } else {
                        outputAHasSignal = outputAHasSignal || output.contains { $0 < 0 }
                        sourceLeak = sourceLeak || output.contains { $0 > 0 }
                    }
                }
            }
        }
    }
}

private func voiceExpectSilent(_ transport: VoiceTestTransport) {
    guard let patch = transport.patch else {
        Issue.record("Missing patch")
        return
    }
    for lane in [patch.aToB, patch.bToA] {
        let input = [Float](repeating: 0.5, count: 1_200)
        #expect(input.withUnsafeBytes { !lane.push($0.baseAddress!, frames: input.count, float32: true) })
        var output = [Float](repeating: 1, count: 512)
        output.withUnsafeMutableBufferPointer {
            _ = lane.render($0.baseAddress!, frames: $0.count, channels: 1)
        }
        #expect(output.allSatisfy { $0 == 0 })
    }
}
@Test func outputControlModeCommandsAndPrefixes() {
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA, .bAddOutputA, .baMics, .abNoMics] {
        #expect(OutputMode(command: mode.command) == mode)
        #expect(mode.acceptsPrefix([]))
        #expect(mode.acceptsPrefix(mode.targets))
        #expect(!mode.acceptsPrefix(mode.targets + [.silent]))
    }
    #expect(OutputMode(command: "output-b-only-extra") == nil)
    #expect(OutputMode(command: "b-only") == nil)
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA] {
        #expect(!mode.acceptsPrefix([.bToA]))
        #expect(!mode.acceptsPrefix([.both]))
        #expect(!mode.acceptsPrefix([.aToB, .aToB, .aToB]))
    }
    #expect(!OutputMode.baMics.acceptsPrefix([.both, .both]))
    #expect(OutputMode.bAddOutputA.rawValue == "b-add-output-a" && OutputMode.bAddOutputA.requiredInputStages == 3)
    #expect(OutputMode.bAddOutputA.usesMicrophones && !OutputMode.bAddOutputA.onlyOutputB)
    #expect(OutputMode.bAddOutputA.targets == OutputMode.abNoMics.targets)
}
@Test func outputControlDualModesPlaySameActualPCMAndPreserveAnswers() throws {
    for mode in [OutputMode.baMics, .abNoMics, .bAddOutputA] {
        let prompts = VoiceTestPrompts()
        prompts.answers = [.right, .left, .neither, .neither]
        let transport = VoiceTestTransport()
        var outputA = [[Float]](repeating: [], count: 4)
        var outputB = [[Float]](repeating: [], count: 4)
        transport.captureOutput = { destinationA, samples in
            guard let cue = prompts.cues.last, case .listen(let index) = cue else { return }
            if destinationA {
                outputA[index - 1].append(contentsOf: samples)
            } else {
                outputB[index - 1].append(contentsOf: samples)
            }
        }
        let session = VoiceSession(prompts: prompts, cancelled: { false })
        try session.run(
            transport: transport, command: mode.command, duration: mode.duration, targets: mode.targets)
        #expect(!transport.microphones)
        #expect(session.issue == nil)
        #expect(session.rounds.count == 4)
        #expect(session.rounds.map(\.matches) == [true, true, false, true])
        #expect(outputB[0].contains { $0 != 0 } && outputA[0].allSatisfy { $0 == 0 })
        #expect(outputA[1].contains { $0 != 0 } && outputB[1].allSatisfy { $0 == 0 })
        #expect(outputA[2].contains { $0 != 0 } && outputA[2] == outputB[2])
        #expect(outputA[3].allSatisfy { $0 == 0 } && outputB[3].allSatisfy { $0 == 0 })
        #expect(outputA[1].prefix(19_000) == outputB[0].prefix(19_000))
        voiceExpectSilent(transport)
    }
}
@Test func outputControlBOnlyKeepsAUnconnectedAndRequiresSilentResponse() throws {
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA] {
        let prompts = VoiceTestPrompts()
        prompts.answers = [.right, .neither, .right, .neither]
        let transport = VoiceTestTransport()
        transport.missingOutputA = true
        var outputB = [[Float]](repeating: [], count: 4)
        transport.captureOutput = { destinationA, samples in
            guard !destinationA, let cue = prompts.cues.last, case .listen(let index) = cue else { return }
            outputB[index - 1].append(contentsOf: samples)
        }
        let session = VoiceSession(prompts: prompts, cancelled: { false })
        let targets: [VoiceDirection] = [.aToB, .silent, .aToB, .silent]
        try session.run(transport: transport, command: mode.command, duration: 60, targets: targets)
        #expect(!transport.microphones)
        #expect(session.issue == nil && session.rounds.count == 4)
        #expect(session.rounds.allSatisfy { $0.matches })
        #expect(session.phases.allSatisfy { $0.bToA.renderedFrames == 0 })
        #expect(session.phases.allSatisfy { $0.aToB.renderedFrames > 0 })
        #expect(outputB[0].contains { $0 != 0 } && outputB[2].contains { $0 != 0 })
        #expect(!outputB[1].isEmpty && outputB[1].allSatisfy { $0 == 0 })
        #expect(!outputB[3].isEmpty && outputB[3].allSatisfy { $0 == 0 })
        #expect(
            prompts.cues == [
                .listen(1), .answer(1), .listen(2), .answer(2),
                .listen(3), .answer(3), .listen(4), .answer(4)
            ])
        voiceExpectSilent(transport)
    }
}
@Test func outputControlRejectsInvalidScheduleBeforeConnecting() {
    struct InvalidSchedule {
        let command: String
        let duration: Double
        let targets: [VoiceDirection]
    }
    let invalid: [InvalidSchedule] = [
        InvalidSchedule(command: "output-b-only", duration: 60, targets: [.aToB, .aToB, .aToB, .silent]),
        InvalidSchedule(command: "output-b-duplex", duration: 60, targets: [.aToB, .bToA, .silent, .silent]),
        InvalidSchedule(command: "output-b-add-mic-a", duration: 60, targets: [.aToB, .both, .silent, .silent]),
        InvalidSchedule(command: "output-b-add-output-a", duration: 60, targets: [.aToB, .bToA, .both, .both]),
        InvalidSchedule(command: "output-b-add-output-a", duration: 59, targets: [.aToB, .bToA, .both, .silent]),
        InvalidSchedule(command: "output-ba-mics", duration: 60, targets: [.aToB, .bToA, .both, .both]),
        InvalidSchedule(command: "output-ab-no-mics", duration: 60, targets: [.aToB, .bToA, .both]),
        InvalidSchedule(command: "output-b-only-extra", duration: 60, targets: [.aToB, .aToB, .silent, .silent]),
        InvalidSchedule(command: "output-b-only", duration: 59, targets: [.aToB, .aToB, .silent, .silent])
    ]
    for schedule in invalid {
        let transport = VoiceTestTransport()
        let session = VoiceSession(prompts: VoiceTestPrompts(), cancelled: { false })
        #expect(throws: SoloProgram.Problem.self) {
            try session.run(
                transport: transport, command: schedule.command, duration: schedule.duration, targets: schedule.targets)
        }
        #expect(transport.patch == nil)
    }
}
@Test func outputControlRejectsUnexpectedAAndStalledBIncludingSilence() throws {
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA] {
        for stalled in [false, true] {
            let prompts = VoiceTestPrompts()
            prompts.answers = [.right]
            let transport = VoiceTestTransport()
            transport.missingOutputA = stalled
            transport.missingOutputB = stalled
            let session = VoiceSession(prompts: prompts, cancelled: { false })
            let targets: [VoiceDirection] =
                stalled
                ? [.silent, .aToB, .aToB, .silent] : mode.targets
            try session.run(transport: transport, command: mode.command, duration: 60, targets: targets)
            #expect(session.issue == .noSignal && session.rounds.isEmpty)
            voiceExpectSilent(transport)
        }
    }
}
@Test func outputControlTimeoutAndCancellationMute() throws {
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA] {
        let transport = VoiceTestTransport()
        transport.missingOutputA = true
        let prompts = VoiceTestPrompts()
        let session = VoiceSession(prompts: prompts, cancelled: { false })
        try session.run(
            transport: transport, command: mode.command, duration: 60, targets: mode.targets)
        #expect(session.issue == .responseTimeout && session.rounds.isEmpty && session.phases.count == 1)
        voiceExpectSilent(transport)

        let stopped = VoiceTestPrompts()
        let cancelling = VoiceTestTransport()
        cancelling.missingOutputA = true
        cancelling.onSleep = { _ in if stopped.answering { stopped.stopped = true } }
        let interrupted = VoiceSession(prompts: stopped, cancelled: { false })
        #expect(throws: IndependentCapture.Problem.self) {
            try interrupted.run(
                transport: cancelling, command: mode.command, duration: 60,
                targets: mode.targets)
        }
        #expect(interrupted.rounds.isEmpty)
        voiceExpectSilent(cancelling)
    }
}
@Test func voiceSessionSoloMeasuresActualCuesAndNeverConnectsMicrophones() throws {
    for command in ["solo-ab", "solo-ba"] {
        let prompts = VoiceTestPrompts()
        prompts.answers = [.right, .left, .both, .neither]
        let transport = VoiceTestTransport()
        let session = VoiceSession(prompts: prompts, cancelled: { false })
        try session.run(
            transport: transport, command: command, duration: 60,
            targets: [.aToB, .bToA, .both, .silent])
        #expect(!transport.microphones)
        #expect(session.issue == nil)
        #expect(session.rounds.count == 4 && session.rounds.allSatisfy(\.matches))
        #expect(session.phases.map(\.direction) == [.aToB, .bToA, .both, .silent])
        #expect(
            prompts.cues == [
                .listen(1), .answer(1), .listen(2), .answer(2),
                .listen(3), .answer(3), .listen(4), .answer(4)
            ])
        voiceExpectSilent(transport)
    }
}
@Test func voiceSessionPreservesWrongAnswers() throws {
    let prompts = VoiceTestPrompts()
    prompts.answers = [.left, .left, .both, .neither]
    let transport = VoiceTestTransport()
    let session = VoiceSession(prompts: prompts, cancelled: { false })
    try session.run(
        transport: transport, command: "solo-ab", duration: 60,
        targets: [.aToB, .bToA, .both, .silent])
    #expect(session.issue == nil)
    #expect(session.rounds.count == 4 && !session.rounds[0].matches)
    voiceExpectSilent(transport)
}
@Test func voiceSessionBridgeUsesCrossRoutesAndProgramWithNonzeroClock() throws {
    let prompts = VoiceTestPrompts()
    let transport = VoiceTestTransport()
    transport.clock = 512
    transport.expectedDirection = {
        guard let cue = prompts.cues.last, case .route(let direction) = cue else { return nil }
        return direction
    }
    var ticks = 0
    transport.onSleep = { [weak transport] _ in
        ticks += 1
        if ticks.isMultiple(of: 3) { transport?.clock += 0.0001 }
    }
    let session = VoiceSession(prompts: prompts, cancelled: { false })
    try session.run(transport: transport, command: "bridge", duration: 1, targets: [])
    #expect(session.issue == nil)
    #expect(session.phases.map(\.direction) == [.aToB, .bToA, .both])
    #expect(prompts.cues == [.route(.aToB), .route(.bToA), .route(.both)])
    #expect(transport.microphones && transport.outputAHasSignal && transport.outputBHasSignal)
    #expect(!transport.sourceLeak && !transport.mutedLeak)
    if session.phases.count == 3 {
        #expect(session.phases[0].aToB.nonzeroFrames > 0 && session.phases[0].bToA.nonzeroFrames == 0)
        #expect(session.phases[1].bToA.nonzeroFrames > 0)
        #expect(session.phases[2].aToB.nonzeroFrames > session.phases[1].aToB.nonzeroFrames)
    }
    voiceExpectSilent(transport)
}
@Test func voiceSessionBridgeRejectsMissingMicrophonePCM() throws {
    for missingA in [true, false] {
        let transport = VoiceTestTransport()
        transport.missingMicrophoneA = missingA
        transport.missingMicrophoneB = !missingA
        let session = VoiceSession(prompts: VoiceTestPrompts(), cancelled: { false })
        try session.run(transport: transport, command: "bridge", duration: 1, targets: [])
        #expect(session.issue == .noSignal)
        #expect(session.phases.count == (missingA ? 1 : 2))
        voiceExpectSilent(transport)
    }
}

@Test func voiceSessionStopDuringBridgeAndAnswerMutes() {
    for bridge in [true, false] {
        let prompts = VoiceTestPrompts()
        let transport = VoiceTestTransport()
        transport.onSleep = { time in
            if bridge ? time >= 2.2 : prompts.answering { prompts.stopped = true }
        }
        let session = VoiceSession(prompts: prompts, cancelled: { false })
        #expect(throws: IndependentCapture.Problem.self) {
            try session.run(
                transport: transport, command: bridge ? "bridge" : "solo-ab", duration: 1,
                targets: bridge ? [] : [.aToB, .bToA, .both, .silent])
        }
        #expect(session.phases.count == 1)
        voiceExpectSilent(transport)
    }
}

@Test func voiceSessionStartupAndClockFaultsMute() throws {
    let startup = VoiceTestTransport()
    startup.failConnect = true
    let failed = VoiceSession(prompts: VoiceTestPrompts(), cancelled: { false })
    #expect(throws: VoiceTransportFailure.self) {
        try failed.run(transport: startup, command: "bridge", duration: 1, targets: [])
    }
    #expect(failed.issue == .attachment && failed.phases.isEmpty)
    voiceExpectSilent(startup)

    let frozen = VoiceTestTransport()
    frozen.frozen = true
    let timing = VoiceSession(prompts: VoiceTestPrompts(), cancelled: { false })
    try timing.run(transport: frozen, command: "bridge", duration: 1, targets: [])
    #expect(timing.issue == .timing && timing.phases.isEmpty)
    voiceExpectSilent(frozen)
}

@Test func voiceSessionTransportFaultKeepsCompletedPhaseAndMutes() {
    let transport = VoiceTestTransport()
    transport.failAt = 2.2
    let session = VoiceSession(prompts: VoiceTestPrompts(), cancelled: { false })
    #expect(throws: VoiceTransportFailure.self) {
        try session.run(transport: transport, command: "bridge", duration: 1, targets: [])
    }
    #expect(session.phases.count == 1 && session.phases[0].direction == .aToB)
    #expect(session.issue == .transport)
    voiceExpectSilent(transport)
}

@Test func voiceSessionTimeoutAndMissingOutputAreNotSuccess() throws {
    let prompts = VoiceTestPrompts()
    let transport = VoiceTestTransport()
    let session = VoiceSession(prompts: prompts, cancelled: { false })
    try session.run(
        transport: transport, command: "solo-ba", duration: 60,
        targets: [.aToB, .bToA, .both, .silent])
    #expect(session.issue == .responseTimeout && session.phases.count == 1 && session.rounds.isEmpty)
    voiceExpectSilent(transport)
    let missing = VoiceTestTransport()
    missing.missingOutput = true
    let failed = VoiceSession(prompts: VoiceTestPrompts(), cancelled: { false })
    try failed.run(transport: missing, command: "bridge", duration: 1, targets: [])
    #expect(failed.issue == .noSignal && failed.phases.count == 1)
    #expect(missing.microphones)
    voiceExpectSilent(missing)
}
