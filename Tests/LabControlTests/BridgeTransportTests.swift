import ConversationCore
import Testing

@testable import LabControl

@Test func voiceBridgeRoutesRolesWithoutSelfRoute() throws {
    let fixture = BridgeFixture()
    var patch: VoicePatch?
    let result = try fixture.transport().runBridge(
        event: { _, _ in }, cancelled: { false },
        body: { transport in
            let value = try VoicePatch(routes: transport.routes, limitSeconds: 2)
            patch = value
            try transport.connect(value, microphones: true)
            value.select(.aToB)
            transport.sleep(0.2)
            #expect(fixture.renderedA.isEmpty)
            #expect(!fixture.renderedB.isEmpty && fixture.renderedB.allSatisfy { $0 > 0 })
            fixture.clearRendered()
            value.select(.bToA)
            transport.sleep(0.2)
            #expect(!fixture.renderedA.isEmpty && fixture.renderedA.allSatisfy { $0 < 0 })
            #expect(fixture.renderedB.isEmpty)
            fixture.clearRendered()
            value.select(.both)
            transport.sleep(0.2)
            #expect(!fixture.renderedA.isEmpty && fixture.renderedA.allSatisfy { $0 < 0 })
            #expect(!fixture.renderedB.isEmpty && fixture.renderedB.allSatisfy { $0 > 0 })
        })
    #expect(result.issue == nil && result.recovered)
    #expect(result.starts.map(\.destinationA) == [false, true])
    #expect(result.inputStages?.map(\.withA) == [false, true, true])
    #expect(fixture.silent.adapter.sessions.allSatisfy { !$0.running && $0.starts == 1 })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.starts == 1 && $0.stops == 1 })
    #expect(patch?.aToB.snapshot().invalidated == true && patch?.bToA.snapshot().invalidated == true)
}

@Test func voiceBridgeToneModesRejectMicrophones() throws {
    for mode in [OutputMode.bOnly, .abNoMics, .bAddMicA, .bAddOutputA, .pitchPairs] {
        let fixture = BridgeFixture()
        var patch: VoicePatch?
        let result = try fixture.transport().run(
            mode: mode, event: { _, _ in }, cancelled: { false },
            body: { transport in
                let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                patch = value
                try transport.connect(value, microphones: true)
            })
        #expect(result.issue == .input && result.recovered)
        #expect(fixture.sessions.allSatisfy { $0.lane == nil && !$0.running })
        #expect(patch?.aToB.snapshot().invalidated == true && patch?.bToA.snapshot().invalidated == true)
    }
}

@Test func voiceBridgePartialAttachmentInvalidatesAndCleansUp() throws {
    let fixture = BridgeFixture()
    fixture.failInputUID = SimulatedAdapter.secondUID
    var patch: VoicePatch?
    let result = try fixture.transport().runBridge(
        event: { _, _ in }, cancelled: { false },
        body: { transport in
            let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
            patch = value
            try transport.connect(value, microphones: true)
        })
    #expect(result.issue == .input && result.recovered)
    #expect(fixture.sessions.first(where: { $0.uid == SimulatedAdapter.firstUID })?.lane != nil)
    #expect(fixture.sessions.allSatisfy { !$0.running })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running })
    #expect(patch?.aToB.snapshot().invalidated == true && patch?.bToA.snapshot().invalidated == true)
}

@Test func voiceBridgeRejectsWrongIntentAndStaleGeneration() throws {
    for stale in [false, true] {
        let fixture = BridgeFixture()
        var patch: VoicePatch?
        let result = try fixture.transport().runBridge(
            event: { _, _ in }, cancelled: { false },
            body: { transport in
                let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                patch = value
                if stale { value.aToB.invalidate() }
                try transport.connect(value, microphones: stale)
            })
        #expect(result.issue != nil && result.recovered)
        #expect(fixture.sessions.allSatisfy { $0.lane == nil && !$0.running })
        #expect(patch?.aToB.snapshot().invalidated == true && patch?.bToA.snapshot().invalidated == true)
    }
}

@Test func voiceBridgeRejectsRouteAndFormatChanges() throws {
    for format in [false, true] {
        let fixture = BridgeFixture()
        var patch: VoicePatch?
        let result = try fixture.transport().runBridge(
            event: { _, _ in }, cancelled: { false },
            body: { transport in
                let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                patch = value
                if format { fixture.silent.routeRate = 24_000 } else { fixture.silent.routeUIDChanged = true }
                try transport.connect(value, microphones: true)
            })
        #expect(result.issue != nil)
        #expect(fixture.sessions.allSatisfy { $0.lane == nil && !$0.running })
        #expect(patch?.aToB.snapshot().invalidated == true && patch?.bToA.snapshot().invalidated == true)
    }
}

@Test func voiceBridgeRejectsMismatchedLaneRates() throws {
    let fixture = BridgeFixture()
    var patch: VoicePatch?
    let result = try fixture.transport().runBridge(
        event: { _, _ in }, cancelled: { false },
        body: { transport in
            let routes = transport.routes
            let other = SilentRoutes.Snapshot(
                aInput: .init(rate: 24_000, channels: routes.aInput.channels),
                bInput: routes.bInput, aOutput: routes.aOutput, bOutput: routes.bOutput)
            let value = try VoicePatch(routes: other, limitSeconds: 1)
            patch = value
            try transport.connect(value, microphones: true)
        })
    #expect(result.issue == .format && result.recovered)
    #expect(fixture.sessions.allSatisfy { $0.lane == nil && !$0.running })
    #expect(patch?.aToB.snapshot().invalidated == true && patch?.bToA.snapshot().invalidated == true)
}

@Test func voiceBridgeFailedPreflightNeverHandsOff() throws {
    let fixture = BridgeFixture()
    fixture.silent.stale = true
    var called = false
    let result = try fixture.transport().runBridge(
        event: { _, _ in }, cancelled: { false }, body: { _ in called = true })
    #expect(!called && result.issue != nil && result.recovered)
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.lane == nil })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running })
}

@Test func voiceBridgeCancellationCleansUp() throws {
    let fixture = BridgeFixture()
    var cancel = false
    var patch: VoicePatch?
    #expect(throws: IndependentCapture.Problem.self) {
        try fixture.transport().runBridge(
            event: { _, _ in }, cancelled: { cancel },
            body: { transport in
                let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                patch = value
                try transport.connect(value, microphones: true)
                cancel = true
                try transport.poll()
            })
    }
    #expect(fixture.sessions.allSatisfy { !$0.running })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running })
    #expect(patch?.aToB.snapshot().invalidated == true && patch?.bToA.snapshot().invalidated == true)
}
