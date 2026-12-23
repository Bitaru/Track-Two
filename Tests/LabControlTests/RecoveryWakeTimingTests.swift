import ConversationCore
import Testing

@testable import LabControl

private final class WakeTimingPanel: RecoveryPrompts {
    let fixture: RecoveryRehearsalFixture
    init(_ fixture: RecoveryRehearsalFixture) { self.fixture = fixture }
    func ready() -> Bool { true }
    func cancelled() -> Bool { false }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() {}
    func action(remainingSeconds: Int) throws { fixture.markActionStart() }
    func waiting() throws { fixture.waiting = true }
}

private final class WakeTimingHarness {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    var wakeOffset: Double?
    var cleanupDelay: Double = 0
    var timeoutGeneration: Int?
    var invalidAfterCleanup = false
    var cleanupFinished = false
    var events: [String] = []

    func snapshot() -> RecoveryPowerSnapshot {
        if invalidAfterCleanup && cleanupFinished {
            return RecoveryPowerSnapshot(state: .invalid, sleepAt: nil, wakeAt: nil)
        }
        guard fixture.power != .awake, let action = fixture.actionAt else {
            return RecoveryPowerSnapshot(state: .awake, sleepAt: nil, wakeAt: nil)
        }
        let sleep = action + 1
        if let offset = wakeOffset, fixture.clock >= sleep + offset {
            return RecoveryPowerSnapshot(state: .woke, sleepAt: sleep, wakeAt: sleep + offset)
        }
        return RecoveryPowerSnapshot(state: .sleeping, sleepAt: sleep, wakeAt: nil)
    }

    func run() throws -> RecoveryMeasurement {
        fixture.fault = "noWake"
        let deps = RecoveryTrial.Dependencies(
            now: { self.fixture.clock }, pause: { self.fixture.advance($0) }, sample: fixture.sample,
            panel: { _ in WakeTimingPanel(self.fixture) }, power: { self.snapshot().state },
            transport: { binding, event, cancelled, body in
                let result = try self.fixture.transport(binding, event, cancelled, body)
                if self.fixture.generations == 1 {
                    self.fixture.clock += self.cleanupDelay
                }
                self.cleanupFinished = true
                if self.timeoutGeneration == self.fixture.generations {
                    let partial = OutputPreflight(
                        synthetic: result.synthetic, starts: result.starts, issue: result.issue ?? .cleanup,
                        recovered: false, inputStages: result.inputStages, localStopSucceeded: nil,
                        inputFailure: result.inputFailure)
                    throw RecoveryShutdownExpired(
                        preflight: partial, shutdown: RecoveryShutdownEvidence(phase: .inputA, elapsedSeconds: 45))
                }
                return result
            }, synthetic: true, powerSnapshot: { self.snapshot() })
        return try RecoveryTrial.run(
            scenario: .sleepWake, event: { self.events.append("\($0):\($1)") },
            cancelled: { false }, dependencies: deps)
    }
}

@Test func t40SleepActionReceiptUsesItsTimestampAtTheBoundary() throws {
    for (offset, accepted) in [(45.0, true), (45.001, false)] {
        let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
        fixture.clock = 60
        let snapshot = RecoveryPowerSnapshot(state: .sleeping, sleepAt: 10 + offset, wakeAt: nil)
        let deps = RecoveryTrial.Dependencies(
            now: { fixture.clock }, pause: { fixture.advance($0) }, sample: fixture.sample,
            panel: { _ in WakeTimingPanel(fixture) }, power: { .sleeping }, transport: fixture.transport,
            synthetic: true, powerSnapshot: { snapshot })
        let session = RecoverySession(
            scenario: .sleepWake, event: { _, _ in }, cancelled: { false }, dependencies: deps)
        session.armedAt = 10
        session.measurement.armed = true
        if accepted {
            #expect(try session.observeSleep(elapsed: 50, now: 60))
            #expect(session.measurement.actionSeconds == 45)
            #expect(session.interruptionTime == 55)
        } else {
            #expect(throws: RecoveryFailure.self) { try session.observeSleep(elapsed: 50, now: 60) }
        }
    }
}

@Test func t40ShutdownDelayedFirstPollUsesReceiptClock() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.clock = 50
    let snapshot = RecoveryPowerSnapshot(state: .woke, sleepAt: 11, wakeAt: 14)
    let deps = RecoveryTrial.Dependencies(
        now: { fixture.clock }, pause: { fixture.advance($0) }, sample: fixture.sample,
        panel: { _ in WakeTimingPanel(fixture) }, power: { .woke }, transport: fixture.transport,
        synthetic: true, powerSnapshot: { snapshot })
    let session = RecoverySession(scenario: .sleepWake, event: { _, _ in }, cancelled: { false }, dependencies: deps)
    session.armedAt = 10
    session.measurement.armed = true
    #expect(try session.observeSleep(elapsed: 40, now: 50))
    #expect(session.measurement.actionSeconds == 1)
    #expect(session.measurement.wakeSeconds == 3)
    #expect(session.measurement.didWake)
}

@Test func t40ShutdownRejectsInvalidReceiptSequences() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake)
    fixture.clock = 50
    var snapshot = RecoveryPowerSnapshot(state: .sleeping, sleepAt: 11, wakeAt: nil)
    let deps = RecoveryTrial.Dependencies(
        now: { fixture.clock }, pause: { fixture.advance($0) }, sample: fixture.sample,
        panel: { _ in WakeTimingPanel(fixture) }, power: { snapshot.state }, transport: fixture.transport,
        synthetic: true, powerSnapshot: { snapshot })
    let session = RecoverySession(scenario: .sleepWake, event: { _, _ in }, cancelled: { false }, dependencies: deps)
    session.armedAt = 10
    session.measurement.armed = true
    #expect(try session.observeSleep(elapsed: 40, now: 50))
    for invalid in [
        RecoveryPowerSnapshot(state: .awake, sleepAt: nil, wakeAt: nil),
        RecoveryPowerSnapshot(state: .woke, sleepAt: 12, wakeAt: 13),
        RecoveryPowerSnapshot(state: .woke, sleepAt: 11, wakeAt: 51),
        RecoveryPowerSnapshot(state: .woke, sleepAt: 11, wakeAt: 10),
        RecoveryPowerSnapshot(state: .sleeping, sleepAt: .nan, wakeAt: nil)
    ] {
        snapshot = invalid
        #expect(throws: RecoveryFailure.self) { try session.recordWakeReceipt() }
    }
}

@Test func t40ShutdownTimelyWakeSurvivesDelayedCleanupPoll() throws {
    let harness = WakeTimingHarness()
    harness.wakeOffset = 2
    harness.cleanupDelay = 46
    let result = try harness.run()
    #expect(result.didWake)
    #expect(result.wakeSeconds == 2)
    #expect(result.finding == .unavailable)
    #expect(harness.fixture.generations == 1)
}

@Test func t40ShutdownWakeBoundaryAndLateWake() throws {
    for (offset, expected) in [(45.0, RecoveryMeasurement.Finding.unavailable), (45.1, .lateWake)] {
        let harness = WakeTimingHarness()
        harness.wakeOffset = offset
        harness.cleanupDelay = 46
        let result = try harness.run()
        #expect(result.finding == expected)
        #expect(abs((result.wakeSeconds ?? -1) - offset) < 0.000_001)
        #expect(result.didWake == (offset == 45))
        #expect(harness.fixture.generations == 1)
    }
}

@Test func t40ShutdownWakeOnFirstPollAndWhileWaiting() throws {
    for offset in [0.0, 2.0] {
        let harness = WakeTimingHarness()
        harness.wakeOffset = offset
        let result = try harness.run()
        #expect(result.finding == .restored)
        #expect(result.didWake)
        #expect(abs((result.wakeSeconds ?? -1) - offset) < 0.000_001)
        #expect(harness.fixture.generations == 2)
    }
}

@Test func t40ShutdownExpiredRetainsWakeAndPartialPreflight() throws {
    for offset: Double? in [nil, 2] {
        let harness = WakeTimingHarness()
        harness.wakeOffset = offset
        harness.cleanupDelay = 46
        harness.timeoutGeneration = 1
        let result = try harness.run()
        #expect(result.finding == .shutdownTimedOut)
        #expect(result.first?.localStopSucceeded == nil)
        #expect(result.shutdown?.phase == .inputA)
        if let offset {
            #expect(abs((result.wakeSeconds ?? -1) - offset) < 0.000_001)
        } else {
            #expect(result.wakeSeconds == nil)
        }
        #expect(result.didWake == (offset != nil))
        #expect(Array(harness.events.suffix(4)) == [
            "recoveryShutdown:inputA", "recoveryStop:unconfirmed", "recoveryIdle:unavailable",
            "recoveryStage:shutdownTimedOut"
        ])
        #expect(harness.fixture.generations == 1)
    }
}

@Test func t40ShutdownTimeoutTakesPrecedenceOverInvalidReceipt() throws {
    let harness = WakeTimingHarness()
    harness.invalidAfterCleanup = true
    harness.timeoutGeneration = 1
    let result = try harness.run()
    #expect(result.finding == .shutdownTimedOut)
    #expect(result.shutdown?.phase == .inputA)
    #expect(result.willSleep)
    #expect(!result.didWake)
    #expect(result.wakeSeconds == nil)
    #expect(harness.fixture.generations == 1)
}

@Test func t40ShutdownSecondGenerationExpiresWithoutRestart() throws {
    let harness = WakeTimingHarness()
    harness.wakeOffset = 0
    harness.timeoutGeneration = 2
    let result = try harness.run()
    #expect(result.finding == .shutdownTimedOut)
    #expect(result.first?.localStopSucceeded == true)
    #expect(result.second?.localStopSucceeded == nil)
    #expect(result.shutdown?.phase == .inputA)
    #expect(harness.fixture.generations == 2)
}
