import ConversationCore
import Testing

@testable import LabControl

@Test func t40SplitDefaultsRemainBlockedDuringListening() throws {
    for conversation in [false, true] {
        for pairedSwitch in [false, true] {
            for duringCleanup in [false, true] {
                let fixture = BridgeFixture()
                var changed = false
                var entered = false
                var releaseFailed = false
                var patch: VoicePatch?
                fixture.defaultsOverride = {
                    let stopped = entered && fixture.silent.sinks.allSatisfy { !$0.running }
                    let switched = changed || (duringCleanup && stopped)
                    return AudioDefaults(
                        input: switched && pairedSwitch ? 11 : 10,
                        output: switched && pairedSwitch ? 13 : 12,
                        systemOutput: switched ? 99 : 13)
                }
                let result = try fixture.transport().runListening(
                    options: .init(conversation: conversation, readiness: .init(), release: .strict),
                    event: { kind, _ in
                        if kind == "releaseFailure" { releaseFailed = true }
                    }, cancelled: { false }, body: { transport in
                        entered = true
                        let value = try VoicePatch(routes: transport.routes, limitSeconds: 1)
                        patch = value
                        try transport.connect(value, microphones: conversation)
                        if conversation {
                            value.select(.both)
                            transport.sleep(0.2)
                            #expect(!fixture.renderedA.isEmpty && fixture.renderedA.allSatisfy { $0 < 0 })
                            #expect(!fixture.renderedB.isEmpty && fixture.renderedB.allSatisfy { $0 > 0 })
                        }
                        if !duringCleanup { changed = true }
                    })
                #expect(entered)
                #expect(result.issue == (duringCleanup ? .cleanup : .route) && !result.recovered)
                if duringCleanup { #expect(releaseFailed) }
                #expect(fixture.silent.sinks.count == 2)
                #expect(fixture.silent.sinks.allSatisfy { $0.id == 12 || $0.id == 13 })
                #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
                #expect(fixture.sessions.count == (conversation ? 2 : 0))
                #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
                let lanes = try #require(patch)
                #expect(lanes.aToB.snapshot().invalidated && lanes.bToA.snapshot().invalidated)
            }
        }
    }
}
