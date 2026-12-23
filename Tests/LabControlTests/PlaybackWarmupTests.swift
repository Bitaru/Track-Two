import Testing

@testable import LabControl

private final class PlaybackWarmupFixture {
    let bridge = BridgeFixture()
    var defaults: AudioDefaults
    var events: [(String, String)] = []
    var starts: [UInt32] = []
    var switchedAt: Double?

    init(output: UInt32 = 12) {
        defaults = AudioDefaults(input: 10, output: output, systemOutput: 12)
        bridge.defaultsOverride = { [unowned self] in self.defaults }
        bridge.onSinkStart = { [unowned self] id in self.starts.append(id) }
    }

    func transport() throws -> OutputTransport {
        let transport = try bridge.transport()
        transport.routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { _ in .media })
        transport.routes.playbackHidden = { _ in false }
        return transport
    }

    var options: OutputTransport.Listening {
        .init(conversation: false, readiness: .init(), release: .init(processes: { [] }, ownPID: 1))
    }

    func record(_ kind: String, _ detail: String) { events.append((kind, detail)) }
}

@Test func t60PlaybackWarmupStartsSelectedDefaultAndKeepsLaneRoles() throws {
    for (defaultOutput, expected) in [(UInt32(13), [UInt32(13), 12]), (12, [12, 13]), (91, [12, 13])] {
        let fixture = PlaybackWarmupFixture(output: defaultOutput)
        var routed = false
        let result = try fixture.transport().runListening(
            options: fixture.options, event: fixture.record, cancelled: { false }, body: { transport in
                let patch = try VoicePatch(routes: transport.routes, limitSeconds: 2)
                try transport.connect(patch, microphones: false)
                let sinkA = try #require(fixture.bridge.silent.sinks.first(where: { $0.id == 12 }))
                let sinkB = try #require(fixture.bridge.silent.sinks.first(where: { $0.id == 13 }))
                #expect(sinkA.voice === patch.bToA)
                #expect(sinkB.voice === patch.aToB)
                routed = true
            })
        #expect(result.issue == nil && result.recovered && routed)
        #expect(fixture.starts == expected)
        #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

@Test func t60PlaybackWarmupSettlesSelectedChangesOnEitherLeg() throws {
    for leg in [1, 2] {
        let fixture = PlaybackWarmupFixture()
        fixture.bridge.onSinkStart = { id in
            fixture.starts.append(id)
            if fixture.starts.count == leg {
                fixture.defaults = AudioDefaults(input: 11, output: 13, systemOutput: 13)
                fixture.switchedAt = fixture.bridge.now()
            }
        }
        var routedAt: Double?
        let result = try fixture.transport().runListening(
            options: fixture.options, event: fixture.record, cancelled: { false },
            body: { _ in routedAt = fixture.bridge.now() })
        #expect(result.issue == nil && result.recovered)
        #expect(try #require(routedAt) - #require(fixture.switchedAt) >= 0.5)
        #expect(fixture.events.contains { $0.0 == "playbackDefaults" && $0.1.contains("status=accepted") })
        #expect(fixture.events.filter { $0.0 == "playbackDefaults" && $0.1.contains("status=baseline") }.count == 1)
        let details = fixture.events.filter { $0.0 == "playbackDefaults" || $0.0 == "playbackStage" }
        #expect(details.allSatisfy { !$0.1.contains("out-a") && !$0.1.contains("out-b") })
        #expect(details.allSatisfy { !$0.1.contains(SimulatedAdapter.firstUID) })
        #expect(details.allSatisfy { !$0.1.contains(SimulatedAdapter.secondUID) })
    }
}

@Test func t60PlaybackWarmupRejectsSpeakerAndBusyRoutes() throws {
    for busy in [false, true] {
        let fixture = PlaybackWarmupFixture()
        fixture.bridge.silent.busyInput = busy
        if !busy {
            fixture.bridge.onSinkStart = { _ in
                fixture.defaults = AudioDefaults(input: 10, output: 91, systemOutput: 12)
            }
        }
        var routed = false
        let result = try fixture.transport().runListening(
            options: fixture.options, event: fixture.record, cancelled: { false }, body: { _ in routed = true })
        #expect(!routed && result.issue != nil)
        #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running })
    }
}

@Test func t60PlaybackWarmupRejectsChurnAndLateDrift() throws {
    for late in [false, true] {
        let fixture = PlaybackWarmupFixture()
        var routed = false
        fixture.bridge.onSleep = {
            guard !late, !fixture.bridge.silent.sinks.isEmpty else { return }
            let alternate = Int(fixture.bridge.now() * 10).isMultiple(of: 2)
            fixture.defaults = alternate
                ? AudioDefaults(input: 10, output: 12, systemOutput: 12)
                : AudioDefaults(input: 11, output: 13, systemOutput: 13)
        }
        let result = try fixture.transport().runListening(
            options: fixture.options, event: { kind, detail in
                fixture.record(kind, detail)
                if late && kind == "playbackStage" && detail == "warmupA" {
                    fixture.defaults = AudioDefaults(input: 10, output: 91, systemOutput: 12)
                }
            }, cancelled: { false }, body: { _ in routed = true })
        #expect(!routed && result.issue != nil)
        #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running })
    }
}

@Test func t60PlaybackWarmupCancellationAtStartStageDoesNotStartSink() throws {
    for stage in ["prepareA", "startA"] {
        let fixture = PlaybackWarmupFixture()
        var cancelled = false
        #expect(throws: IndependentCapture.Problem.self) {
            try fixture.transport().runListening(
                options: fixture.options, event: { kind, detail in
                    fixture.record(kind, detail)
                    if kind == "playbackStage" && detail == stage { cancelled = true }
                }, cancelled: { cancelled }, body: { _ in Issue.record("Unexpected handoff") })
        }
        #expect(fixture.starts.isEmpty)
    }
}

@Test func t60PlaybackWarmupCancellationStopsSinks() throws {
    let fixture = PlaybackWarmupFixture()
    var stopped = false
    fixture.bridge.onSinkStart = { _ in stopped = true }
    #expect(throws: IndependentCapture.Problem.self) {
        try fixture.transport().runListening(
            options: fixture.options, event: fixture.record, cancelled: { stopped },
            body: { _ in Issue.record("Unexpected handoff") })
    }
    #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t62PlaybackActiveMatchedMoveKeepsBothSinksUntilStop() throws {
    for fromA in [true, false] {
        let fixture = PlaybackWarmupFixture(output: fromA ? 12 : 13)
        fixture.defaults = AudioDefaults(input: fromA ? 10 : 11, output: fromA ? 12 : 13, systemOutput: 12)
        let result = try fixture.transport().runListening(
            options: fixture.options, event: fixture.record, cancelled: { false }, body: { transport in
                fixture.defaults = AudioDefaults(input: fromA ? 11 : 10, output: fromA ? 13 : 12,
                                                 systemOutput: 12)
                try transport.poll()
                transport.sleep(0.6)
                try transport.poll()
                #expect(fixture.bridge.silent.sinks.allSatisfy { $0.running })
            })
        #expect(result.issue == nil && result.recovered)
        #expect(fixture.starts.count == 2)
        #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        let text = fixture.events.map(\.1).joined(separator: " ")
        #expect(text.contains("stage=active status=accepted"))
        #expect(!text.contains("out-a") && !text.contains("out-b"))
        #expect(!text.contains(SimulatedAdapter.firstUID) && !text.contains(SimulatedAdapter.secondUID))
    }
}

@Test func t60PlaybackWarmupRejectsActiveDriftAndKeepsClipStrict() throws {
    for active in [false, true] {
        let fixture = PlaybackWarmupFixture()
        if !active {
            fixture.bridge.onSinkStart = { _ in
                fixture.defaults = AudioDefaults(input: 11, output: 13, systemOutput: 13)
            }
        }
        var routed = false
        let options = active ? fixture.options : .init(conversation: false, readiness: .init(), release: .strict)
        let result = try fixture.transport().runListening(
            options: options, event: fixture.record, cancelled: { false }, body: { transport in
                routed = true
                fixture.defaults = AudioDefaults(input: 11, output: 13, systemOutput: 13)
                try transport.poll()
            })
        #expect(result.issue == .route)
        #expect(routed == active)
        #expect(fixture.bridge.silent.sinks.allSatisfy { !$0.running })
    }
}
