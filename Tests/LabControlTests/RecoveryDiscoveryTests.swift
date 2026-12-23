import ConversationCore
import CoreAudio
import Testing

@testable import LabControl

private final class RecoveryProofPanel: RecoveryPrompts {
    let fixture: RecoveryRehearsalFixture
    let verification: Bool
    init(_ fixture: RecoveryRehearsalFixture, verification: Bool) {
        self.fixture = fixture
        self.verification = verification
    }
    func ready() -> Bool {
        if verification { fixture.rechecked = true }
        return true
    }
    func cancelled() -> Bool { false }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() {}
    func action(remainingSeconds: Int) throws { fixture.markActionStart() }
    func waiting() throws { fixture.waiting = true }
}
private func runRecoveryProof(
    _ fixture: RecoveryRehearsalFixture,
    observeEvent: ((String, String, Double) -> Void)? = nil,
    sample: @escaping (RecoveryRehearsalFixture) throws -> RecoveryPresence
) throws -> RecoveryMeasurement {
    let dependencies = RecoveryTrial.Dependencies(
        now: { fixture.clock }, pause: { fixture.advance($0) },
        sample: { _ in try sample(fixture) },
        panel: { verification in RecoveryProofPanel(fixture, verification: verification) },
        power: { fixture.power }, transport: fixture.transport, synthetic: true)
    return try RecoveryTrial.run(
        scenario: .reconnect,
        event: { name, detail in
            fixture.events.append("\(name):\(detail)")
            observeEvent?(name, detail, fixture.clock)
        },
        cancelled: { fixture.cancelled }, dependencies: dependencies)
}

@Test func t40PhysicalLossProofWaitsForTeardownAndGradualRemoval() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var lossReads = 0
    let result = try runRecoveryProof(fixture) { fixture in
        if fixture.actionAt != nil && !fixture.waiting {
            #expect(fixture.checks == [true])
            lossReads += 1
            if lossReads == 1 { return .partial }
            if lossReads == 2 { return .busy }
            if lossReads == 3 {
                throw RecoveryReadFailure(status: kAudioHardwareBadObjectError, selector: 123)
            }
        }
        return try fixture.sample()
    }
    #expect(result.finding == .restored)
    #expect(result.first?.localStopSucceeded == true)
    #expect(result.first?.recovered == false)
    #expect(lossReads >= 4)
    let stop = fixture.events.firstIndex(of: "recoveryStop:succeeded")
    let loss = fixture.events.firstIndex(of: "recoveryStage:confirmingLoss")
    #expect(stop != nil && loss != nil)
    if let stop, let loss, stop < loss {
        let retirement = fixture.events[stop..<loss]
        #expect(retirement.contains("recoveryIdle:unavailable"))
        #expect(!retirement.contains("recoveryIdle:confirmed"))
        #expect(!retirement.contains { $0.hasPrefix("settling:") })
    } else {
        Issue.record("Expected local stop before loss confirmation")
    }
    #expect(fixture.events.contains("recoveryPresence:partial"))
    #expect(
        fixture.events.contains(
            "recoveryRead:phase=loss role=unknown selector=123 status=\(kAudioHardwareBadObjectError)"))
}

@Test func t40PhysicalLossProofUsesLossPurpose() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var purposes: [RecoverySamplePurpose] = []
    let dependencies = RecoveryTrial.Dependencies(
        now: { fixture.clock }, pause: { fixture.advance($0) },
        sample: { purpose in
            purposes.append(purpose)
            return try fixture.sample(purpose)
        },
        panel: { RecoveryProofPanel(fixture, verification: $0) },
        power: { fixture.power }, transport: fixture.transport, synthetic: true)
    let result = try RecoveryTrial.run(
        scenario: .reconnect, event: { _, _ in }, cancelled: { fixture.cancelled },
        dependencies: dependencies)
    #expect(result.finding == .restored)
    #expect(purposes.contains(.loss) && purposes.contains(.reconnected))
    #expect(purposes.first == .strict)
}

@Test func t40PhysicalLossProofWaitsForLaggingIdleInventory() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var initial: RecoveryPresence?
    var lossReads = 0
    var idleAt: Double?
    var missingAt: Double?
    let result = try runRecoveryProof(fixture) { fixture in
        if fixture.actionAt == nil {
            let presence = try fixture.sample()
            if case .idle = presence { initial = presence }
            return presence
        }
        if !fixture.waiting {
            #expect(fixture.generations == 1 && fixture.checks == [true])
            lossReads += 1
            if lossReads == 1, let initial {
                idleAt = fixture.clock
                return initial
            }
            missingAt = fixture.clock
            return .missingA
        }
        if !fixture.rechecked {
            #expect(fixture.generations == 1 && fixture.checks == [true])
        }
        return try fixture.sample()
    }
    #expect(result.finding == .restored)
    #expect(result.lostA && result.verifiedReady)
    #expect(fixture.events.contains("recoveryStage:lostA"))
    #expect(lossReads == 2)
    if let idleAt, let missingAt {
        #expect(missingAt > idleAt && missingAt - idleAt < 2)
    } else {
        Issue.record("Expected idle inventory followed by A loss")
    }
    #expect(fixture.generations == 2 && fixture.rechecked)
}

@Test func t40PhysicalRepeatedIdleInventoryNeverProvesLoss() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var initial: RecoveryPresence?
    var lossReads = 0
    let result = try runRecoveryProof(fixture) { fixture in
        if fixture.actionAt == nil {
            let presence = try fixture.sample()
            if case .idle = presence { initial = presence }
            return presence
        }
        if !fixture.waiting, let initial {
            lossReads += 1
            #expect(fixture.generations == 1 && fixture.checks == [true])
            return initial
        }
        return try fixture.sample()
    }
    #expect(lossReads > 1)
    #expect(result.finding == .unexpectedChange)
    #expect(!result.lostA && !result.verifiedReady)
    #expect(!fixture.waiting && !fixture.rechecked)
    #expect(fixture.generations == 1 && fixture.checks == [true])
}

@Test func t40PhysicalLossProofStopsBeforeSamplingOnStopFailure() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    fixture.fault = "stopFailure"
    var sampledAfterAction = false
    let result = try runRecoveryProof(fixture) { fixture in
        if fixture.actionAt != nil { sampledAfterAction = true }
        return try fixture.sample()
    }
    #expect(result.finding == .stopFailed)
    #expect(result.first?.localStopSucceeded == false)
    #expect(!sampledAfterAction && !fixture.waiting)
}
@Test func t40PhysicalLossProofRejectsExpiredAndNontransientReads() throws {
    for expired in [true, false] {
        let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
        var injected = false
        let result = try runRecoveryProof(fixture) { fixture in
            if fixture.actionAt != nil && !fixture.waiting {
                injected = true
                if expired {
                    fixture.clock += 2
                    return .missingA
                }
                throw RecoveryReadFailure(status: -99, selector: 456)
            }
            return try fixture.sample()
        }
        #expect(injected)
        #expect(result.finding == .unexpectedChange)
        #expect(!result.lostA && !fixture.waiting)
        #expect(result.first?.localStopSucceeded == true)
    }
}
@Test func t40PhysicalPersistentBadObjectNeverProvesLoss() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var lossReads = 0
    var lossReadTimes: [Double] = []
    var armedAt: Double?
    var interruptedAt: Double?
    let result = try runRecoveryProof(
        fixture,
        observeEvent: { name, detail, clock in
            if name == "recoveryStage" && detail == "armed" { armedAt = clock }
            if name == "incident" && detail == "route" { interruptedAt = clock }
        },
        sample: { fixture in
            if fixture.actionAt != nil && !fixture.waiting {
                lossReads += 1
                lossReadTimes.append(fixture.clock)
                throw RecoveryReadFailure(status: kAudioHardwareBadObjectError, selector: 123)
            }
            return try fixture.sample()
        })
    #expect(lossReads > 1)
    #expect(result.finding == .unexpectedChange)
    #expect(!result.lostA && !result.verifiedReady)
    #expect(result.first?.localStopSucceeded == true)
    #expect(fixture.generations == 1 && fixture.checks == [true])
    #expect(!fixture.waiting && !fixture.rechecked)
    if let armedAt, let interruptedAt {
        let deadline = min(armedAt + 20, interruptedAt + 2)
        let epsilon = 1e-9
        #expect(fixture.clock - interruptedAt >= 2 - epsilon)
        #expect(fixture.clock - interruptedAt <= 2 + epsilon)
        #expect(fixture.clock <= armedAt + 20 + epsilon)
        #expect(lossReadTimes.allSatisfy { $0 < deadline })
    } else {
        Issue.record("Expected arming and a monitored route interruption")
    }
}

@Test func t40PhysicalCancellationDuringRepeatedLossReadsPropagates() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var lossReads = 0
    do {
        _ = try runRecoveryProof(fixture) { fixture in
            if fixture.actionAt != nil && !fixture.waiting {
                lossReads += 1
                if lossReads == 3 { fixture.cancelled = true }
                throw RecoveryReadFailure(status: kAudioHardwareBadObjectError, selector: 123)
            }
            return try fixture.sample()
        }
        Issue.record("Expected cancellation to propagate")
    } catch IndependentCapture.Problem.cancelled {
    } catch {
        Issue.record("Expected cancellation, got \(error)")
    }
    #expect(lossReads == 3)
    #expect(fixture.events.contains("recoveryStop:succeeded"))
    #expect(fixture.generations == 1 && fixture.checks == [true])
    #expect(!fixture.waiting && !fixture.rechecked)
}

@Test func t40PhysicalPowerChangeDuringLossSamplingNeverProvesLoss() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var sampled = false
    let result = try runRecoveryProof(fixture) { fixture in
        if fixture.actionAt != nil && !fixture.waiting {
            sampled = true
            fixture.power = .invalid
            return .missingA
        }
        return try fixture.sample()
    }
    #expect(sampled)
    #expect(result.finding == .unexpectedChange)
    #expect(!result.lostA && !result.verifiedReady)
    #expect(result.first?.localStopSucceeded == true)
    #expect(fixture.generations == 1 && fixture.checks == [true])
    #expect(!fixture.waiting && !fixture.rechecked)
}

@Test func t40PhysicalBusyReturnMustBecomeStablyIdle() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var lastBusy: Double?
    var firstReady: Double?
    var recheckAt: Double?
    let result = try runRecoveryProof(fixture) { fixture in
        let busy = fixture.actionAt.map { fixture.clock - $0 < 4 } ?? false
        if fixture.waiting && !fixture.rechecked && busy {
            lastBusy = fixture.clock
            return .busy
        }
        if fixture.waiting, firstReady == nil { firstReady = fixture.clock }
        if fixture.rechecked, recheckAt == nil { recheckAt = fixture.clock }
        return try fixture.sample()
    }
    #expect(result.finding == .restored)
    #expect(lastBusy != nil && firstReady != nil && recheckAt != nil)
    if let firstReady, let recheckAt {
        #expect(recheckAt - firstReady >= 0.5)
    }
}
@Test func t40PhysicalReturnAllowsPartialAndTransientReads() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var reads = 0
    let result = try runRecoveryProof(fixture) { fixture in
        if fixture.waiting && !fixture.rechecked {
            reads += 1
            if reads == 1 { return .partial }
            if reads == 2 {
                throw RecoveryReadFailure(status: kAudioHardwareBadDeviceError, selector: 789)
            }
        }
        return try fixture.sample()
    }
    #expect(result.finding == .restored)
    #expect(reads > 2)
    #expect(
        fixture.events.contains(
            "recoveryRead:phase=return role=unknown selector=789 status=\(kAudioHardwareBadDeviceError)"))
}

@Test func t40PhysicalReturnReadFailureRestartsStableWindow() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .reconnect)
    var failedAt: Double?
    let result = try runRecoveryProof(fixture) { fixture in
        let readyToFail = fixture.actionAt.map { fixture.clock - $0 >= 3.9 } ?? false
        if fixture.waiting && failedAt == nil && readyToFail {
            failedAt = fixture.clock
            throw RecoveryReadFailure(status: kAudioHardwareBadObjectError, selector: 321)
        }
        return try fixture.sample()
    }
    #expect(result.finding == .restored)
    #expect(failedAt != nil)
    #expect(fixture.clock - (failedAt ?? fixture.clock) >= 0.5)
}
