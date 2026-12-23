import ConversationCore
import Testing

@testable import LabControl

private final class SplitSessionPanel: RecoveryPrompts {
    let harness: SplitSessionHarness
    let verification: Bool
    init(_ harness: SplitSessionHarness, verification: Bool) {
        self.harness = harness
        self.verification = verification
    }
    func ready() -> Bool {
        if verification && harness.decline { return false }
        if verification { harness.approved = true }
        return true
    }
    func cancelled() -> Bool { false }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() {}
    func action(remainingSeconds: Int) throws { harness.fixture.markActionStart() }
    func waiting() throws { harness.fixture.waiting = true }
}

private final class SplitSessionHarness {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    let before = RecoveryDefaultRoles(microphone: .pairA, playback: .pairA, alerts: .pairB)
    let after = RecoveryDefaultRoles(microphone: .pairB, playback: .pairB, alerts: .builtIn)
    let rejected = RecoveryDefaultRoles(microphone: .pairB, playback: .pairA, alerts: .builtIn)
    var observed: RecoveryDefaultRoles?
    var events: [String] = []
    var decline = false
    var approved = false
    var rejectReturn = false
    var driftOnRecheck = false

    func sample(_ purpose: RecoverySamplePurpose) throws -> RecoveryPresence {
        let presence = try fixture.sample(purpose)
        guard purpose == .woken else { return presence }
        observed = rejectReturn || (approved && driftOnRecheck) ? rejected : after
        if rejectReturn { throw RecoveryDefaultsMismatch(presence: presence, unavailable: false) }
        guard case .idle(var binding) = presence else { return presence }
        binding.splitAlertUID = approved && driftOnRecheck ? "different" : "built-in"
        return .idle(binding)
    }

    func run() throws -> RecoveryMeasurement {
        observed = rejected
        let deps = RecoveryTrial.Dependencies(
            now: { self.fixture.clock }, pause: { self.fixture.advance($0) }, sample: sample,
            panel: { SplitSessionPanel(self, verification: $0) }, power: { self.fixture.power },
            transport: { binding, event, cancelled, body in
                try self.fixture.transport(binding, event, cancelled) { transport in
                    if self.fixture.generations == 1 { self.observed = self.before }
                    try body(transport)
                }
            }, synthetic: true, defaultRoles: { self.observed })
        return try RecoveryTrial.run(
            scenario: .sleepWake, event: { self.events.append("\($0):\($1)") },
            cancelled: { false }, dependencies: deps)
    }
}

@Test func t40SplitSessionRecordsAlignedAndAcceptedRoles() throws {
    let harness = SplitSessionHarness()
    let result = try harness.run()
    #expect(result.finding == .restored)
    #expect(result.defaultsBeforeSleep == harness.before)
    #expect(result.defaultsAfterWake == harness.after)
    #expect(result.wakePolicy == .splitAlerts)
    let accepted = try #require(harness.events.firstIndex(of: "recoveryDefaults:acceptedSplitAlerts"))
    let ready = try #require(harness.events.firstIndex(of: "recoveryStage:verificationReady"))
    #expect(accepted < ready)
    #expect(harness.events.filter { $0 == "recoveryDefaults:acceptedSplitAlerts" }.count == 1)
    #expect(!harness.events.contains("recoveryDefaults:accepted"))
}

@Test func t40SplitSessionRetainsRejectedWakeObservation() throws {
    let harness = SplitSessionHarness()
    harness.rejectReturn = true
    let result = try harness.run()
    #expect(result.finding == .unavailable)
    #expect(result.defaultsBeforeSleep == harness.before)
    #expect(result.defaultsAfterWake == harness.rejected)
    #expect(result.wakePolicy == nil && !result.verifiedReady)
    #expect(!harness.events.contains("recoveryStage:verificationReady"))
}

@Test func t40SplitSessionNoWakeOrActionDoesNotInventWakeEvidence() throws {
    for fault in ["noWake", "noAction"] {
        let harness = SplitSessionHarness()
        harness.fixture.fault = fault
        let result = try harness.run()
        #expect(result.defaultsBeforeSleep == harness.before)
        #expect(result.defaultsAfterWake == nil && result.wakePolicy == nil)
        #expect(!result.verifiedReady)
    }
}

@Test func t40SplitSessionDeclineAndChangedRecheckKeepAcceptedEvidence() throws {
    let declined = SplitSessionHarness()
    declined.decline = true
    let first = try declined.run()
    #expect(first.finding == .recheckDeclined && !first.verifiedReady)
    #expect(first.defaultsAfterWake == declined.after && first.wakePolicy == .splitAlerts)

    let changed = SplitSessionHarness()
    changed.driftOnRecheck = true
    let second = try changed.run()
    #expect(second.finding == .unexpectedChange && second.verifiedReady)
    #expect(second.defaultsAfterWake == changed.after && second.wakePolicy == .splitAlerts)
    #expect(changed.fixture.generations == 1)
    #expect(!changed.events.contains("recoveryDefaults:accepted"))
}
