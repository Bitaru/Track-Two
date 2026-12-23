import ConversationCore
import Testing

@testable import LabControl

private final class OutputControlCountedSink: SilentSink, VoiceOutput {
    let sink: any SilentSink

    init(_ sink: any SilentSink) { self.sink = sink }

    func start() throws { try sink.start() }
    func stop() throws { try sink.stop() }
    func attachVoice(_ lane: VoiceLane) throws {
        guard let output = sink as? any VoiceOutput else { throw SilentInterruption(issue: .output) }
        try output.attachVoice(lane)
    }
    func snapshot() throws -> SilentTotals {
        let value = try sink.snapshot()
        return .init(
            callbacks: value.callbacks * 2, frames: value.frames * 2,
            rate: value.rate, channels: value.channels)
    }
}

private func outputControlLastSinkTransport(_ fixture: SilentTrialFixture) throws -> OutputTransport {
    let trial = try fixture.trial()
    return OutputTransport(
        endpoints: trial.endpoints, isolation: trial.isolation, routes: trial.routes,
        makeSink: { id in
            let sink = try trial.makeSink(id)
            return id == fixture.endpoints["bOutput"]!.deviceID ? OutputControlCountedSink(sink) : sink
        }, now: trial.adapter.now, sleep: trial.adapter.sleep, synthetic: true,
        inputAdapter: trial.adapter)
}

@Test func outputControlLastSinkKeepsAllPathsOpen() throws {
    for mode in [OutputMode.bAddOutputA, .pitchPairs] {
        try outputControlCheckLastSink(mode)
    }
}

private func outputControlCheckLastSink(_ mode: OutputMode) throws {
    let fixture = SilentTrialFixture()
    fixture.onSinkConstruction = {
        if fixture.sinks.count == 1 {
            #expect(fixture.adapter.sessions.map(\.uid) == [SimulatedAdapter.secondUID])
            #expect(fixture.adapter.sessions.allSatisfy { $0.running })
        } else {
            #expect(fixture.adapter.sessions.map(\.uid) == [SimulatedAdapter.secondUID, SimulatedAdapter.firstUID])
            #expect(fixture.adapter.sessions.allSatisfy { $0.running })
            #expect(fixture.sinks[0].running && !fixture.sinks[1].running)
        }
    }
    let result = try outputControlLastSinkTransport(fixture).run(
        mode: mode, event: fixture.event, cancelled: { false },
        body: { transport in
            #expect(
                fixture.sinks.map(\.id) == [
                    fixture.endpoints["bOutput"]!.deviceID, fixture.endpoints["aOutput"]!.deviceID
                ])
            #expect(fixture.sinks.allSatisfy { $0.running })
            #expect(fixture.adapter.sessions.allSatisfy { $0.running })
            let patch = try VoicePatch(routes: transport.routes, limitSeconds: 5)
            try transport.connect(patch, microphones: false)
            #expect(fixture.sinks[0].voice === patch.aToB)
            #expect(fixture.sinks[1].voice === patch.bToA)
            transport.sleep(0.5)
            try transport.poll()
        })
    let stages = try #require(result.inputStages)
    #expect(result.issue == nil && result.recovered)
    #expect(result.starts.map(\.destinationA) == [false, true])
    #expect(stages.map(\.withA) == [false, true, true])
    #expect(stages.count == 3 && result.starts.count == 2)
    for (stage, duration) in zip(stages, [3.0, 10.0, 10.0]) {
        #expect((duration...(duration + 0.35)).contains(stage.seconds))
        #expect(stage.bFrames > 0 && stage.bNonzeroSamples > 0)
        #expect(stage.outputFrames > 0 && stage.outputCallbacks > 0)
        if stage.withA { #expect((stage.aFrames ?? 0) > 0 && (stage.aNonzeroSamples ?? 0) > 0) }
    }
    let last = try #require(stages.last)
    let start = try #require(result.starts.last)
    #expect(last.seconds == start.seconds && last.routes == start.routes)
    #expect(last.outputFrames > start.frames && last.outputCallbacks > start.callbacks)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running && $0.starts == 1 })
    #expect(fixture.sinks.allSatisfy { !$0.running && $0.starts == 1 && $0.stops == 1 })
}

@Test func outputControlLastSinkRejectsStartupFailures() throws {
    for failure in 0..<3 {
        let fixture = SilentTrialFixture()
        fixture.onSinkConstruction = {
            if fixture.sinks.count == 2 {
                switch failure {
                case 0: fixture.failStart = true
                case 1: fixture.stale = true
                default: fixture.routeRate = 44_100
                }
            }
        }
        let result = try outputControlLastSinkTransport(fixture).run(
            mode: .bAddOutputA, event: fixture.event, cancelled: { false },
            body: { _ in Issue.record("Body ran after last sink failure") })
        #expect(result.issue == (failure == 2 ? .format : .output))
        #expect(result.inputStages?.count == 2 && result.starts.map(\.destinationA) == [false])
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running && $0.starts == 1 })
        #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

@Test func outputControlLastSinkMonitorsAnswersAndCancellation() throws {
    for mode in [OutputMode.bAddOutputA, .pitchPairs] {
        for uid in [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID] {
            try outputControlCheckMissingInput(mode, uid: uid)
        }
        try outputControlCheckLastSinkCancellation(mode)
    }
}

private func outputControlCheckMissingInput(_ mode: OutputMode, uid missingUID: String) throws {
    let fixture = SilentTrialFixture()
    let result = try outputControlLastSinkTransport(fixture).run(
        mode: mode, event: fixture.event, cancelled: { false },
        body: { transport in
            fixture.adapter.silentInput = { uid in
                uid == missingUID ? .missing : .signal
            }
            transport.sleep(0.5)
            try transport.poll()
        })
    #expect(result.issue == .input && result.inputStages?.count == 3 && result.starts.count == 2)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
    #expect(fixture.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

private func outputControlCheckLastSinkCancellation(_ mode: OutputMode) throws {
    let cancelled = SilentTrialFixture()
    var stop = false
    cancelled.onSinkConstruction = { if cancelled.sinks.count == 2 { stop = true } }
    #expect(throws: IndependentCapture.Problem.self) {
        try outputControlLastSinkTransport(cancelled).run(
            mode: mode, event: cancelled.event, cancelled: { stop },
            body: { _ in Issue.record("Body ran after cancellation") })
    }
    #expect(cancelled.adapter.sessions.allSatisfy { !$0.running })
    #expect(cancelled.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}
