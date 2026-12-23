import Testing

@testable import LabControl

@Test func t40StartupAlertFallbackRejectsProfileDriftBeforeBStarts() throws {
    let fixture = BridgeFixture()
    var moved = false
    var bStarted = false
    fixture.defaultsOverride = {
        .init(input: 10, output: 12, systemOutput: moved ? 90 : 13)
    }
    fixture.onInputStart = { uid in
        if uid == SimulatedAdapter.secondUID { bStarted = true }
    }
    let transport = try fixture.transport()
    transport.routes.observeAlertFallback = { _ in }
    transport.routes.startupProbe = StartupRouteProbe(isBuiltIn: { $0 == 90 }, profile: { _ in
        moved = true
        return .media
    })
    let result = try transport.runRecovery(event: { _, _ in }, cancelled: { false }, body: { _ in })
    #expect(moved)
    #expect(!bStarted)
    #expect(result.issue != nil)
}
