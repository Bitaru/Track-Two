import ConversationCore
import Testing

@testable import LabControl

private func outputControlTransport(_ fixture: SilentTrialFixture) throws -> OutputTransport {
    let trial = try fixture.trial()
    return OutputTransport(
        endpoints: trial.endpoints, isolation: trial.isolation, routes: trial.routes,
        makeSink: trial.makeSink, now: trial.adapter.now, sleep: trial.adapter.sleep, synthetic: true,
        inputAdapter: trial.adapter)
}

private final class OutputControlDelayedSink: SilentSink {
    let sink: any SilentSink
    let delay: () -> Void

    init(sink: any SilentSink, delay: @escaping () -> Void) {
        self.sink = sink
        self.delay = delay
    }

    func start() throws {
        delay()
        try sink.start()
    }

    func snapshot() throws -> SilentTotals { try sink.snapshot() }
    func stop() throws { try sink.stop() }
}

@Test func outputControlStartsOnlySelectedOutputsAndAttachesLanes() throws {
    for mode in [OutputMode.bOnly, .abNoMics] {
        let fixture = SilentTrialFixture()
        var retained: (any VoiceTransport)?
        var patch: VoicePatch?
        let result = try outputControlTransport(fixture).run(
            mode: mode, event: fixture.event, cancelled: { false },
            body: { transport in
                retained = transport
                let voice = try VoicePatch(routes: transport.routes, limitSeconds: 5)
                patch = voice
                try transport.connect(voice, microphones: false)
                let expected =
                    mode == .bOnly
                    ? [fixture.endpoints["bOutput"]!.deviceID]
                    : [fixture.endpoints["aOutput"]!.deviceID, fixture.endpoints["bOutput"]!.deviceID]
                #expect(fixture.sinks.map(\.id) == expected)
                #expect(fixture.sinks.last?.voice === voice.aToB)
                if mode == .abNoMics { #expect(fixture.sinks.first?.voice === voice.bToA) }
                voice.select(.aToB)
                let input = [Float](repeating: 0.2, count: 2400)
                #expect(input.withUnsafeBytes { voice.aToB.push($0.baseAddress!, frames: input.count, float32: true) })
                var output = [Float](repeating: 0, count: 128)
                let lane = try #require(fixture.sinks.last?.voice)
                let status = output.withUnsafeMutableBufferPointer {
                    lane.render($0.baseAddress!, frames: 64, channels: 2)
                }
                #expect(status == 1)
                #expect(output.contains { $0 != 0 })
            })
        #expect(result.synthetic && result.issue == nil && result.recovered)
        let expectedCount = mode == .bOnly ? 1 : 2
        #expect(result.starts.count == expectedCount)
        let first = try #require(result.starts.first)
        #expect(result.starts.map(\.destinationA) == (mode == .bOnly ? [false] : [true, false]))
        #expect(first.seconds >= 3)
        if mode == .abNoMics {
            let second = try #require(result.starts.dropFirst().first)
            #expect(second.seconds >= 10)
        }
        #expect(result.starts.allSatisfy { $0.frames > 0 && $0.callbacks > 0 })
        #expect(fixture.adapter.sessions.isEmpty)
        #expect(fixture.sinks.allSatisfy { $0.stops == 1 && !$0.running })
        #expect(patch?.aToB.snapshot().invalidated == true)
        #expect(throws: VoiceTransportFailure.self) { try retained?.poll() }
    }
}

@Test func outputControlRejectsMicrophonesAndMicrophoneMode() throws {
    let fixture = SilentTrialFixture()
    let control = try outputControlTransport(fixture)
    #expect(throws: RunContractError.self) {
        try control.run(mode: .baMics, event: fixture.event, cancelled: { false }, body: { _ in })
    }
    #expect(fixture.sinks.isEmpty)
    let result = try control.run(
        mode: .bOnly, event: fixture.event, cancelled: { false },
        body: { transport in
            let patch = try VoicePatch(routes: transport.routes, limitSeconds: 5)
            try transport.connect(patch, microphones: true)
        })
    #expect(result.issue == .input && result.recovered)
    #expect(fixture.adapter.sessions.isEmpty)
    #expect(fixture.sinks.allSatisfy { $0.voice == nil && !$0.running })
}

@Test func outputControlStopsOnRouteDriftAndStall() throws {
    for failure in 0..<4 {
        let fixture = SilentTrialFixture()
        let result = try outputControlTransport(fixture).run(
            mode: .bOnly, event: fixture.event, cancelled: { false },
            body: { transport in
                switch failure {
                case 0: fixture.defaultChanged = true
                case 1: fixture.routeUIDChanged = true
                case 2: fixture.routeRate = 44_100
                default: fixture.stale = true
                }
                transport.sleep(0.3)
                try transport.poll()
            })
        #expect(result.issue == (failure == 2 ? .format : failure == 3 ? .output : .route))
        #expect(fixture.sinks.allSatisfy { $0.stops == 1 && !$0.running })
    }
}

@Test func outputControlHandlesStartAndCleanupFailures() throws {
    let failed = SilentTrialFixture()
    failed.failStart = true
    let first = try outputControlTransport(failed).run(
        mode: .abNoMics, event: failed.event, cancelled: { false },
        body: { _ in
            Issue.record("Body ran after failed start")
        })
    #expect(first.issue == .output && first.starts.isEmpty)
    #expect(failed.sinks.count == 1 && failed.sinks[0].stops == 1)
    let cleanup = SilentTrialFixture()
    cleanup.failStop = true
    let second = try outputControlTransport(cleanup).run(
        mode: .bOnly, event: cleanup.event, cancelled: { false }, body: { _ in })
    #expect(second.issue == .cleanup && !second.recovered)
    #expect(cleanup.sinks.allSatisfy { $0.stops == 1 })
}

@Test func outputControlPropagatesCancellationAndEventErrorsAfterStop() throws {
    for cancellation in [true, false] {
        let fixture = SilentTrialFixture()
        var cancelled = false
        var stopped = false
        #expect(throws: (any Error).self) {
            try outputControlTransport(fixture).run(
                mode: .bOnly,
                event: { kind, _ in
                    if kind == "stopped" { stopped = true }
                    if kind == "progress" {
                        if cancellation { cancelled = true } else { throw SilentTrialEventError.rejected }
                    }
                }, cancelled: { cancelled }, body: { _ in })
        }
        #expect(stopped && fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

@Test func outputControlRejectsBusyInputAndStalledStartup() throws {
    for busy in [true, false] {
        let fixture = SilentTrialFixture()
        fixture.busyInput = busy
        fixture.stale = !busy
        let result = try outputControlTransport(fixture).run(
            mode: .bOnly, event: fixture.event, cancelled: { false },
            body: { _ in
                Issue.record("Body ran without a valid preflight")
            })
        #expect(result.issue == (busy ? .route : .output))
        #expect(result.starts.isEmpty)
        #expect(fixture.adapter.sessions.isEmpty)
        #expect(fixture.sinks.allSatisfy { $0.stops == 1 })
    }
}

@Test func outputControlBoundsColdAndOngoingStartup() throws {
    let cold = SilentTrialFixture()
    cold.slowStart = true
    let accepted = try outputControlTransport(cold).run(
        mode: .bOnly, event: cold.event, cancelled: { false }, body: { _ in })
    #expect(accepted.issue == nil && accepted.recovered)
    #expect(accepted.starts.count == 1)
    #expect(cold.sinks.count == 1)
    #expect(cold.sinks.allSatisfy { $0.starts == 1 && $0.stops == 1 && !$0.running })

    let late = SilentTrialFixture()
    let trial = try late.trial()
    let delayed = OutputTransport(
        endpoints: trial.endpoints, isolation: trial.isolation, routes: trial.routes,
        makeSink: { identifier in
            OutputControlDelayedSink(sink: try trial.makeSink(identifier)) { late.adapter.sleep(2.1) }
        }, now: trial.adapter.now, sleep: trial.adapter.sleep, synthetic: true)
    let expired = try delayed.run(
        mode: .bOnly, event: late.event, cancelled: { false },
        body: { _ in
            Issue.record("Body ran after the cold output missed its start deadline")
        })
    #expect(expired.issue == .timing && expired.starts.isEmpty)
    #expect(late.sinks.count == 1)
    #expect(late.sinks.allSatisfy { $0.starts == 1 && $0.stops == 1 && !$0.running })

    let ongoing = SilentTrialFixture()
    ongoing.onSinkConstruction = {
        if ongoing.sinks.count == 2 { ongoing.slowStart = true }
    }
    let rejected = try outputControlTransport(ongoing).run(
        mode: .abNoMics, event: ongoing.event, cancelled: { false },
        body: { _ in
            Issue.record("Body ran after the ongoing output missed its start deadline")
        })
    #expect(rejected.issue == .timing)
    #expect(rejected.starts.count == 1)
    #expect(rejected.starts.first?.destinationA == true)
    #expect(ongoing.sinks.count == 2)
    #expect(ongoing.sinks.allSatisfy { $0.starts == 1 && $0.stops == 1 && !$0.running })
}

@Test func outputControlCleansUpPartialDualStart() throws {
    let fixture = SilentTrialFixture()
    fixture.onSinkConstruction = {
        if fixture.sinks.count == 2 { fixture.failStart = true }
    }
    let result = try outputControlTransport(fixture).run(
        mode: .abNoMics, event: fixture.event, cancelled: { false },
        body: { _ in
            Issue.record("Body ran after the second start failed")
        })
    #expect(result.issue == .output && result.starts.map(\.destinationA) == [true])
    #expect(fixture.sinks.count == 2)
    #expect(fixture.sinks.allSatisfy { $0.stops == 1 && !$0.running })
}

@Test func outputControlMonitorsAndEmitsHeartbeatDuringBody() throws {
    let fixture = SilentTrialFixture()
    var progress = 0
    var events: [String] = []
    let result = try outputControlTransport(fixture).run(
        mode: .bOnly,
        event: { kind, _ in
            events.append(kind)
            if kind == "progress" { progress += 1 }
        }, cancelled: { false },
        body: { transport in
            let before = progress
            transport.sleep(2.1)
            try transport.poll()
            #expect(progress >= before + 2)
        })
    #expect(result.issue == nil && result.recovered)
    let stopped = try #require(events.lastIndex(of: "stopped"))
    #expect(events[(stopped + 1)...].contains("idle"))
}

@Test func outputControlDuplexStagesKeepOnlySelectedPathsOpen() throws {
    for mode in [OutputMode.bDuplex, .bAddMicA] {
        let fixture = SilentTrialFixture()
        let result = try outputControlTransport(fixture).run(
            mode: mode, event: fixture.event, cancelled: { false },
            body: { transport in
                #expect(fixture.sinks.map(\.id) == [fixture.endpoints["bOutput"]!.deviceID])
                #expect(
                    fixture.adapter.sessions.map(\.uid)
                        == (mode == .bDuplex
                            ? [SimulatedAdapter.secondUID] : [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID]))
                let patch = try VoicePatch(routes: transport.routes, limitSeconds: 5)
                try transport.connect(patch, microphones: false)
                #expect(fixture.sinks[0].voice === patch.aToB)
                transport.sleep(0.5)
                try transport.poll()
                patch.select(.aToB)
                var output = [Float](repeating: 1, count: 128)
                _ = output.withUnsafeMutableBufferPointer {
                    patch.aToB.render($0.baseAddress!, frames: 64, channels: 2)
                }
                #expect(output.allSatisfy { $0 == 0 })
                #expect(patch.aToB.snapshot().invalidated == false)
            })
        let stages = try #require(result.inputStages)
        let first = try #require(stages.first)
        let start = try #require(result.starts.first)
        #expect(result.issue == nil && result.recovered)
        #expect(result.starts.count == 1 && !start.destinationA)
        #expect(stages.count == (mode == .bDuplex ? 1 : 2))
        #expect(!first.withA && first.aFrames == nil && first.aNonzeroSamples == nil)
        #expect(first.seconds == start.seconds && first.routes == start.routes)
        #expect(first.outputFrames == start.frames && first.outputCallbacks == start.callbacks)
        #expect(first.bFrames > 0 && first.bNonzeroSamples > 0 && first.bNonzeroSamples <= first.bFrames)
        if mode == .bAddMicA {
            let second = try #require(stages.last)
            #expect(second.withA && (10...10.35).contains(second.seconds))
            #expect((second.aFrames ?? 0) > 0 && (second.aNonzeroSamples ?? 0) > 0)
            #expect(second.bFrames > 0 && second.bNonzeroSamples > 0)
            #expect(second.outputFrames > 0 && second.outputCallbacks > 0)
        }
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running && $0.starts == 1 })
        #expect(fixture.sinks.allSatisfy { !$0.running && $0.starts == 1 && $0.stops == 1 })
    }
}

@Test func outputControlDuplexFailsClosedOnInputLossAndCleanup() throws {
    for mode in [OutputMode.bDuplex, .bAddMicA] {
        for failure in 0..<3 {
            let fixture = SilentTrialFixture()
            fixture.adapter.silentInput = { uid in
                if failure == 0 && uid == SimulatedAdapter.secondUID { return .missing }
                if failure == 1 && uid == SimulatedAdapter.secondUID { return .silence }
                if failure == 2 && uid == SimulatedAdapter.firstUID { return .missing }
                return .signal
            }
            if failure == 2 && mode == .bDuplex { continue }
            let result = try outputControlTransport(fixture).run(
                mode: mode, event: fixture.event, cancelled: { false },
                body: { _ in Issue.record("Body ran after input loss") })
            #expect(result.issue == .input && result.recovered)
            #expect(result.inputStages?.count == (failure == 2 ? 1 : 0))
            #expect(result.starts.count == (failure == 2 ? 1 : 0))
            #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
            #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        }
    }
}

@Test func outputControlDuplexMonitorsInputsDuringAnswers() throws {
    for mode in [OutputMode.bDuplex, .bAddMicA] {
        let fixture = SilentTrialFixture()
        let result = try outputControlTransport(fixture).run(
            mode: mode, event: fixture.event, cancelled: { false },
            body: { transport in
                fixture.adapter.silentInput = { uid in
                    uid == SimulatedAdapter.secondUID ? .missing : .signal
                }
                transport.sleep(0.5)
                try transport.poll()
            })
        #expect(result.issue == .input && result.recovered)
        #expect(result.inputStages?.count == (mode == .bDuplex ? 1 : 2))
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
    }
}

@Test func outputControlDuplexRejectsRouteFormatAndCleanupFailures() throws {
    for mode in [OutputMode.bDuplex, .bAddMicA] {
        for failure in 0..<3 {
            let fixture = SilentTrialFixture()
            let result = try outputControlTransport(fixture).run(
                mode: mode, event: fixture.event, cancelled: { false },
                body: { transport in
                    switch failure {
                    case 0: fixture.routeUIDChanged = true
                    case 1: fixture.routeRate = 44_100
                    default: fixture.failStop = true
                    }
                    if failure != 2 { try transport.poll() }
                })
            #expect(result.issue == (failure == 0 ? .route : failure == 1 ? .format : .cleanup))
            #expect(result.recovered == (failure == 1))
            #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
            #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        }
    }
}

@Test func outputControlDuplexChecksBDuringAStartup() throws {
    let fixture = SilentTrialFixture()
    fixture.onInputConstruction = {
        if fixture.adapter.sessions.count == 2 {
            fixture.adapter.silentInput = { uid in
                uid == SimulatedAdapter.secondUID ? .missing : .signal
            }
        }
    }
    let result = try outputControlTransport(fixture).run(
        mode: .bAddMicA, event: fixture.event, cancelled: { false },
        body: { _ in Issue.record("Body ran after B stalled") })
    #expect(result.issue == .input && result.inputStages?.count == 1 && result.starts.count == 1)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running && $0.starts == 1 })
    #expect(fixture.sinks.count == 1 && fixture.sinks[0].stops == 1)
}

@Test func outputControlDuplexCancellationStopsStartedInputs() throws {
    let fixture = SilentTrialFixture()
    var cancelled = false
    #expect(throws: IndependentCapture.Problem.self) {
        try outputControlTransport(fixture).run(
            mode: .bAddMicA,
            event: { kind, _ in
                if kind == "progress" { cancelled = true }
            }, cancelled: { cancelled }, body: { _ in Issue.record("Body ran after cancellation") })
    }
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
    #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func outputControlRejectsMissedHeartbeatDeadline() throws {
    let fixture = SilentTrialFixture()
    let result = try outputControlTransport(fixture).run(
        mode: .bOnly, event: fixture.event, cancelled: { false },
        body: { transport in
            fixture.adapter.sleep(0.5)
            try transport.poll()
        })
    #expect(result.issue == .timing && result.recovered)
    #expect(fixture.sinks.allSatisfy { !$0.running })
}
