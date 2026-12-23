import ConversationCore
import Testing

@testable import LabControl

private final class ActionTimingHarness: RecoveryPrompts {
    let fixture: RecoveryRehearsalFixture
    var ticks: [Int] = []
    var actionExitAt: Double?
    var sleepOffset: Double?
    var wakeOffset: Double = 1
    var cancelAt: Int?
    var cancelledFlag = false
    var missingReturn = false

    init(_ scenario: RecoveryScenario) {
        fixture = RecoveryRehearsalFixture(scenario: scenario)
        fixture.fault = "noAction"
    }

    func ready() -> Bool { true }
    func cancelled() -> Bool { cancelledFlag }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() {}
    func action(remainingSeconds: Int) throws {
        fixture.markActionStart()
        ticks.append(remainingSeconds)
        if remainingSeconds == cancelAt { cancelledFlag = true }
    }
    func waiting() throws { fixture.waiting = true }

    func snapshot() -> RecoveryPowerSnapshot {
        guard let start = fixture.actionAt, let offset = sleepOffset, fixture.clock >= start + offset else {
            return RecoveryPowerSnapshot(state: .awake, sleepAt: nil, wakeAt: nil)
        }
        let sleep = start + offset
        let woke = fixture.clock >= sleep + wakeOffset
        fixture.power = woke ? .woke : .sleeping
        return RecoveryPowerSnapshot(state: fixture.power, sleepAt: sleep, wakeAt: woke ? sleep + wakeOffset : nil)
    }

    func run() throws -> RecoveryMeasurement {
        let deps = RecoveryTrial.Dependencies(
            now: { self.fixture.clock }, pause: { self.fixture.advance($0) },
            sample: { purpose in
                if self.missingReturn && self.fixture.waiting { return .missingA }
                return try self.fixture.sample(purpose)
            }, panel: { _ in self }, power: { self.snapshot().state },
            transport: { binding, event, cancelled, body in
                let isAction = self.fixture.generations == 0
                return try self.fixture.transport(binding, event, cancelled) { transport in
                    defer {
                        if isAction { self.actionExitAt = self.fixture.clock }
                    }
                    try body(transport)
                }
            }, synthetic: true,
            powerSnapshot: fixture.scenario == .sleepWake ? { self.snapshot() } : nil)
        return try RecoveryTrial.run(
            scenario: fixture.scenario, event: { _, _ in },
            cancelled: { self.cancelledFlag }, dependencies: deps)
    }
}

@Test func t40SleepAtTwentySixSecondsKeepsOneCountdown() throws {
    let harness = ActionTimingHarness(.sleepWake)
    harness.sleepOffset = 26
    let result = try harness.run()
    #expect(result.finding == .restored)
    #expect(result.actionSeconds == 26)
    #expect(result.willSleep && result.didWake)
    #expect(harness.ticks.first == 45)
    #expect(harness.ticks.contains(20))
    #expect(zip(harness.ticks, harness.ticks.dropFirst()).allSatisfy { $0 > $1 })
    #expect(harness.fixture.generations == 2)
}

@Test func t40ActionCountdownExpiresWithoutZeroOrDuplicates() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        let harness = ActionTimingHarness(scenario)
        let result = try harness.run()
        let limit = scenario == .sleepWake ? 45 : 20
        #expect(result.finding == .noAction)
        #expect(harness.ticks == Array((1...limit).reversed()))
        let start = try #require(harness.fixture.actionAt)
        let exit = try #require(harness.actionExitAt)
        #expect(exit - start >= Double(limit))
        #expect(exit - start < Double(limit) + 0.1)
        #expect(harness.fixture.generations == 1)
        #expect(harness.fixture.checks == [true])
        #expect(harness.fixture.references.allSatisfy { $0.value == nil })
    }
}

@Test func t40ActionCountdownCancellationPropagates() throws {
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        let harness = ActionTimingHarness(scenario)
        harness.cancelAt = scenario == .sleepWake ? 42 : 17
        #expect(throws: IndependentCapture.Problem.self) { try harness.run() }
        #expect(harness.ticks.last == harness.cancelAt)
        #expect(harness.fixture.generations == 1)
    }
}

@Test func t40SleepRecoveryDeadlineStartsAtSleepReceipt() throws {
    let harness = ActionTimingHarness(.sleepWake)
    harness.sleepOffset = 26
    harness.wakeOffset = 1
    harness.missingReturn = true
    let result = try harness.run()
    let start = try #require(harness.fixture.actionAt)
    #expect(result.finding == .unavailable)
    #expect(result.actionSeconds == 26)
    #expect(result.wakeSeconds == 1)
    #expect(abs(harness.fixture.clock - (start + 26 + 45)) < 0.1)
}
