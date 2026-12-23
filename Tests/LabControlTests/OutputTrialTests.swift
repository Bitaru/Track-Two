import ConversationCore
import Testing

@testable import LabControl

private final class OutputControlPrompts: VoicePrompts {
    var approved = true
    var stopped = false
    var closed = false
    var cues: [VoiceCue] = []
    var answer: VoiceAnswer?
    var stopOnAnswer = false
    var onAnswer: () -> Void = {}
    func ready() -> Bool { approved }
    func cancelled() -> Bool { stopped }
    func show(_ cue: VoiceCue) throws {
        cues.append(cue)
        if case .answer = cue {
            onAnswer()
            if stopOnAnswer { stopped = true }
        }
    }
    func response() -> VoiceAnswer? {
        guard case .answer = cues.last else { return nil }
        return answer
    }
    func close() { closed = true }
}
private final class OutputControlTransport: VoiceTransport {
    let routes: SilentRoutes.Snapshot
    var clock = 0.0
    var patch: VoicePatch?
    var microphones = true
    var outputA = true
    init() {
        let format = SilentRoutes.Format(rate: 24_000, channels: 1)
        routes = SilentRoutes.Snapshot(aInput: format, bInput: format, aOutput: format, bOutput: format)
    }
    func connect(_ patch: VoicePatch, microphones: Bool) throws {
        self.patch = patch
        self.microphones = microphones
    }
    func poll() throws {}
    func now() -> Double { clock }
    func sleep(_ seconds: Double) {
        clock += seconds
        guard let patch else { return }
        let count = Int((seconds * 24_000).rounded())
        guard count > 0 else { return }
        for destinationA in [false, true] {
            if destinationA && !outputA { continue }
            var samples = [Float](repeating: 0, count: count)
            samples.withUnsafeMutableBufferPointer {
                _ = patch.output(destinationA: destinationA).render($0.baseAddress!, frames: count, channels: 1)
            }
        }
    }
}
private func outputControlMicrophonePreflight(
    issue: SilentIssue? = nil, recovered: Bool = true, complete: Bool = true
) -> SilentMeasurement {
    SilentMeasurement(
        synthetic: true, order: .ba, windows: [], transitions: [], finding: nil,
        stage: complete ? .second : .anchor, issue: issue, recovered: recovered)
}
private func outputControlOutputPreflight(
    mode: OutputMode, issue: SilentIssue? = nil, recovered: Bool = true, complete: Bool = true
) -> OutputPreflight {
    let transport = OutputControlTransport()
    let destinations = mode.startsALast ? [false, true] : (mode.onlyOutputB ? [false] : [true, false])
    let starts =
        complete
        ? destinations.enumerated().map { index, destination in
            OutputStart(
                destinationA: destination, routes: transport.routes, seconds: index == 0 ? 3 : 10,
                frames: 1, callbacks: 1)
        } : []
    let stages = (0..<mode.requiredInputStages).map { index in
        OutputInputStage(
            withA: index > 0, routes: transport.routes, seconds: index == 0 ? 3 : 10,
            bFrames: 1, bNonzeroSamples: 1, aFrames: index > 0 ? 1 : nil,
            aNonzeroSamples: index > 0 ? 1 : nil, outputFrames: 1, outputCallbacks: 1)
    }
    return OutputPreflight(
        synthetic: true, starts: starts, issue: issue, recovered: recovered,
        inputStages: mode.requiredInputStages > 0 ? stages : nil)
}

@Test func outputControlSelectsTransportAndRunsBlindBody() throws {
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA, .bAddOutputA, .baMics, .abNoMics] {
        let prompts = OutputControlPrompts()
        let transport = OutputControlTransport()
        transport.outputA = !mode.onlyOutputB
        var selected = ""
        let dependencies = OutputTrial.Dependencies(
            now: { 0 }, sleep: { _ in },
            microphones: { _, _, body in
                selected = "microphones"
                try body(transport)
                return outputControlMicrophonePreflight()
            },
            outputs: { _, _, body in
                selected = "outputs"
                try body(transport)
                return outputControlOutputPreflight(mode: mode)
            })
        let result = try OutputTrial.run(
            mode: mode, prompts: prompts, event: { _, _ in }, cancelled: { false }, dependencies: dependencies)
        #expect(selected == (mode == .baMics ? "microphones" : "outputs"))
        #expect((result.microphonePreflight != nil) == (mode == .baMics))
        #expect((result.outputPreflight != nil) == (mode != .baMics))
        if mode.requiredInputStages > 0 {
            #expect(mode.usesMicrophones)
            let destinations = mode == .bAddOutputA ? [false, true] : [false]
            #expect(result.outputPreflight?.starts.map(\.destinationA) == destinations)
            #expect(result.outputPreflight?.inputStages?.count == mode.requiredInputStages)
        }
        #expect(!transport.microphones)
        #expect(prompts.closed && prompts.cues.first == .warmup)
        #expect(result.issue == .responseTimeout)
        #expect(result.phases.count == 1 && result.rounds.isEmpty)
        #expect(result.outcome == .pending)
        #expect(transport.clock >= 11 && transport.clock < 11.1)
    }
}

@Test func outputControlPreflightAndCleanupOverrideTimeout() {
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA, .bAddOutputA, .baMics, .abNoMics] {
        for cleanup in [false, true] {
            let microphone =
                mode == .baMics
                ? outputControlMicrophonePreflight(recovered: !cleanup, complete: false) : nil
            let output =
                mode == .baMics
                ? nil : outputControlOutputPreflight(mode: mode, recovered: !cleanup, complete: false)
            let result = OutputTrial.measurement(
                OutputMeasurement(
                    mode: mode, microphonePreflight: microphone, outputPreflight: output,
                    phases: [], rounds: [], issue: .responseTimeout))
            #expect(result.issue == (cleanup ? .cleanup : .preflight))
        }
        let microphone = mode == .baMics ? outputControlMicrophonePreflight(issue: .route) : nil
        let output = mode == .baMics ? nil : outputControlOutputPreflight(mode: mode, issue: .route)
        let result = OutputTrial.measurement(
            OutputMeasurement(
                mode: mode, microphonePreflight: microphone, outputPreflight: output,
                phases: [], rounds: [], issue: .responseTimeout))
        #expect(result.issue == .transport)
    }
}

@Test func outputControlAddedMicrophoneRequiresBothInputStages() {
    for mode in [OutputMode.bDuplex, .bAddMicA, .bAddOutputA] {
        for count in 0..<mode.requiredInputStages {
            var preflight = outputControlOutputPreflight(mode: mode)
            preflight.inputStages = Array(preflight.inputStages!.prefix(count))
            let result = OutputTrial.measurement(
                OutputMeasurement(
                    mode: mode, microphonePreflight: nil, outputPreflight: preflight,
                    phases: [], rounds: [], issue: .responseTimeout))
            #expect(result.issue == .preflight)
        }
    }
}

@Test func outputControlAddedOutputStartupFailureSkipsBlindBody() throws {
    let prompts = OutputControlPrompts()
    let base = outputControlOutputPreflight(mode: .bAddOutputA)
    var microphonePreflightCalled = false
    let dependencies = OutputTrial.Dependencies(
        now: { 0 }, sleep: { _ in },
        microphones: { _, _, _ in
            microphonePreflightCalled = true
            return outputControlMicrophonePreflight()
        },
        outputs: { _, _, _ in
            OutputPreflight(
                synthetic: base.synthetic, starts: Array(base.starts.prefix(1)), issue: .output,
                recovered: true, inputStages: Array(base.inputStages!.prefix(2)))
        })
    let result = try OutputTrial.run(
        mode: .bAddOutputA, prompts: prompts, event: { _, _ in }, cancelled: { false },
        dependencies: dependencies)
    #expect(result.issue == .preflight && result.outcome == .failed)
    #expect(result.outputPreflight?.inputStages?.map(\.withA) == [false, true])
    #expect(result.phases.isEmpty && result.rounds.isEmpty)
    #expect(!microphonePreflightCalled && prompts.closed && prompts.cues == [.warmup])
}

@Test func outputControlAddedOutputCompleteAndIncompletePreflightPrecedence() {
    let mode = OutputMode.bAddOutputA
    for missing in [false, true] {
        for cleanup in [false, true] {
            for transportIssue in [false, true] {
                let base = outputControlOutputPreflight(mode: mode)
                let preflight = OutputPreflight(
                    synthetic: base.synthetic,
                    starts: missing ? Array(base.starts.prefix(1)) : base.starts,
                    issue: transportIssue ? .output : (missing ? .output : nil),
                    recovered: !cleanup,
                    inputStages: missing ? Array(base.inputStages!.prefix(2)) : base.inputStages)
                let result = OutputTrial.measurement(
                    OutputMeasurement(
                        mode: mode, microphonePreflight: nil, outputPreflight: preflight,
                        phases: [], rounds: [], issue: .responseTimeout))
                let expected: VoiceIssue =
                    cleanup ? .cleanup : (missing ? .preflight : (transportIssue ? .transport : .responseTimeout))
                #expect(result.issue == expected)
            }
        }
    }
}

@Test func outputControlReadinessAndCancellationCloseWithoutStarting() {
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA, .bAddOutputA] {
        let prompts = OutputControlPrompts()
        prompts.approved = false
        var opened = false
        var clock = 0.0
        let dependencies = OutputTrial.Dependencies(
            now: { clock }, sleep: { clock += $0 },
            microphones: { _, _, _ in
                opened = true
                return outputControlMicrophonePreflight()
            },
            outputs: { _, _, _ in
                opened = true
                return outputControlOutputPreflight(mode: mode)
            })
        #expect(throws: VoiceTrial.Problem.self) {
            try OutputTrial.run(
                mode: mode, prompts: prompts, event: { _, _ in }, cancelled: { false }, dependencies: dependencies)
        }
        #expect(prompts.closed && !opened && prompts.cues.isEmpty)
        #expect(clock >= 15 && clock < 15.1)
    }
}

@Test func outputControlAddedOutputCancellationBeforeReady() {
    let prompts = OutputControlPrompts()
    prompts.stopped = true
    var opened = false
    let dependencies = OutputTrial.Dependencies(
        now: { 0 }, sleep: { _ in },
        microphones: { _, _, _ in
            opened = true
            return outputControlMicrophonePreflight()
        },
        outputs: { _, _, _ in
            opened = true
            return outputControlOutputPreflight(mode: .bAddOutputA)
        })
    #expect(throws: IndependentCapture.Problem.self) {
        try OutputTrial.run(
            mode: .bAddOutputA, prompts: prompts, event: { _, _ in }, cancelled: { false },
            dependencies: dependencies)
    }
    #expect(prompts.closed && !opened && prompts.cues.isEmpty)
}

@Test func outputControlAddedOutputWrongAnswersFailClosed() throws {
    let prompts = OutputControlPrompts()
    prompts.answer = .left
    let transport = OutputControlTransport()
    let dependencies = OutputTrial.Dependencies(
        now: { 0 }, sleep: { _ in },
        microphones: { _, _, _ in
            Issue.record("Output control must not use the microphone preflight")
            return outputControlMicrophonePreflight()
        },
        outputs: { _, _, body in
            try body(transport)
            return outputControlOutputPreflight(mode: .bAddOutputA)
        })
    let result = try OutputTrial.run(
        mode: .bAddOutputA, prompts: prompts, event: { _, _ in }, cancelled: { false },
        dependencies: dependencies)
    #expect(result.rounds.count == 4)
    #expect(result.rounds.contains { !$0.matches })
    #expect(result.outcome == .failed)
    #expect(!transport.microphones && prompts.closed)
}

@Test func outputControlPitchFirstUnansweredAndCancellation() throws {
    for cancel in [false, true] {
        let prompts = OutputControlPrompts()
        prompts.stopOnAnswer = cancel
        let transport = OutputControlTransport()
        let dependencies = OutputTrial.Dependencies(
            now: { 0 }, sleep: { _ in },
            microphones: { _, _, _ in
                Issue.record("Pitch control must use the output transport")
                return outputControlMicrophonePreflight()
            },
            outputs: { _, _, body in
                try body(transport)
                return outputControlOutputPreflight(mode: .pitchPairs)
            })
        if cancel {
            #expect(throws: IndependentCapture.Problem.self) {
                try OutputTrial.run(
                    mode: .pitchPairs, prompts: prompts, event: { _, _ in },
                    cancelled: { false }, dependencies: dependencies)
            }
        } else {
            let result = try OutputTrial.run(
                mode: .pitchPairs, prompts: prompts, event: { _, _ in },
                cancelled: { false }, dependencies: dependencies)
            #expect(result.issue == .responseTimeout && result.outcome == .pending)
            #expect(result.phases.count == 3 && result.rounds.isEmpty)
            #expect(result.phases.prefix(2).compactMap(\.toneCue) == ToneCue.references)
            let blind = try #require(result.phases.last?.toneCue)
            #expect(ToneCue.deck.contains(blind))
            #expect(result.phases.allSatisfy { $0.toneCue != nil })
            #expect(prompts.cues.contains(.answer(1)))
        }
        #expect(prompts.closed && !transport.microphones)
        #expect(prompts.cues.contains(.reference(.low)) && prompts.cues.contains(.reference(.high)))
    }
}

@Test func outputControlPitchMonitorsBothInputsDuringAnswer() throws {
    for uid in [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID] {
        try outputControlPitchAnswerInputFailure(uid)
    }
}

private func outputControlPitchAnswerInputFailure(_ missingUID: String) throws {
    let fixture = SilentTrialFixture()
    let trial = try fixture.trial()
    let prompts = OutputControlPrompts()
    prompts.onAnswer = {
        fixture.adapter.silentInput = { $0 == missingUID ? .missing : .signal }
    }
    let output = OutputTransport(
        endpoints: trial.endpoints, isolation: trial.isolation, routes: trial.routes,
        makeSink: trial.makeSink, now: trial.adapter.now,
        sleep: { seconds in
            trial.adapter.sleep(seconds)
            for sink in fixture.sinks {
                guard let lane = sink.voice else { continue }
                let frames = Int((seconds * lane.outputRate).rounded())
                guard frames > 0 else { continue }
                var samples = [Float](repeating: 0, count: frames * 2)
                samples.withUnsafeMutableBufferPointer {
                    _ = lane.render($0.baseAddress!, frames: frames, channels: 2)
                }
            }
        }, synthetic: true, inputAdapter: trial.adapter)
    let dependencies = OutputTrial.Dependencies(
        now: trial.adapter.now, sleep: trial.adapter.sleep,
        microphones: { _, _, _ in
            Issue.record("Pitch control must use the output transport")
            return outputControlMicrophonePreflight()
        },
        outputs: { event, cancelled, body in
            try output.run(mode: .pitchPairs, event: event, cancelled: cancelled, body: body)
        })
    let result = try OutputTrial.run(
        mode: .pitchPairs, prompts: prompts, event: fixture.event,
        cancelled: { false }, dependencies: dependencies)
    #expect(prompts.cues.contains(.answer(1)) && prompts.closed)
    #expect(result.phases.count == 3 && result.rounds.isEmpty)
    #expect(result.outputPreflight?.issue == .input && result.issue == .transport)
    #expect(result.outcome == .failed)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running && $0.starts == 1 })
    #expect(fixture.sinks.allSatisfy { !$0.running && $0.starts == 1 && $0.stops == 1 })
}

private enum OutputControlTestError: Error { case failure }
@Test func outputControlThrownTransportFailureClosesPanel() {
    let prompts = OutputControlPrompts()
    let dependencies = OutputTrial.Dependencies(
        now: { 0 }, sleep: { _ in },
        microphones: { _, _, _ in throw OutputControlTestError.failure },
        outputs: { _, _, _ in throw OutputControlTestError.failure })
    #expect(throws: OutputControlTestError.self) {
        try OutputTrial.run(
            mode: .bOnly, prompts: prompts, event: { _, _ in }, cancelled: { false }, dependencies: dependencies)
    }
    #expect(prompts.closed)
}

@Test func outputControlStopAfterPreflightIsNeverSuccess() {
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA, .bAddOutputA] {
        let prompts = OutputControlPrompts()
        let dependencies = OutputTrial.Dependencies(
            now: { 0 }, sleep: { _ in },
            microphones: { _, _, _ in outputControlMicrophonePreflight() },
            outputs: { _, _, _ in
                prompts.stopped = true
                return outputControlOutputPreflight(mode: mode)
            })
        #expect(throws: IndependentCapture.Problem.self) {
            try OutputTrial.run(
                mode: mode, prompts: prompts, event: { _, _ in }, cancelled: { false }, dependencies: dependencies)
        }
        #expect(prompts.closed)
    }
}
