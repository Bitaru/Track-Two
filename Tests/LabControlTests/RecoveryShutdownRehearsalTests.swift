import Testing

@testable import LabControl

@Test func t40ShutdownStallRehearsalReportsExpectedFailure() throws {
    let report = try RecoveryRehearsal.runShutdownStall()
    let measurement = report.measurement
    #expect(report.synthetic && report.matchedExpectation)
    #expect(report.scenario == "recovery-shutdown-stall")
    #expect(measurement.finding == .shutdownTimedOut && measurement.outcome == .failed)
    #expect(measurement.armed && measurement.willSleep && measurement.didWake)
    #expect(abs((measurement.wakeSeconds ?? 0) - 9) < 0.000_001 && !measurement.verifiedReady)
    #expect(measurement.shutdown?.phase == .inputA)
    #expect(abs((measurement.shutdown?.elapsedSeconds ?? 0) - 45) < 0.000_001)
    #expect(measurement.first?.localStopSucceeded == nil && measurement.second == nil)
    #expect(abs((report.lateCompletionSeconds ?? 0) - 150) < 0.000_001)
    #expect(report.events.contains("recoveryShutdown:inputA"))
    #expect(report.events.contains("recoveryStop:unconfirmed"))
    #expect(report.events.contains("recoveryIdle:unavailable"))
    #expect(!report.events.contains("recoveryStop:succeeded"))
    #expect(!report.events.contains("recoveryStage:verificationReady"))
    #expect(report.voiceAttachments == 0 && report.audibleSamples == 0)
}

@Test func t40ShutdownStallRequiresPreciseWitnessAndReleasesOriginals() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake, stallInputA: true)
    let gate = RecoveryStallGate()
    fixture.shutdownStall = gate
    defer { gate.proceed.signal() }
    let measurement = try fixture.run()
    let completion = try fixture.finishStall()
    #expect(fixture.shutdownStallMatched(measurement, completion: completion))
    #expect(fixture.stallWakeReceipt != nil)
    #expect((fixture.stallWakeObservedAt ?? 0) >= (fixture.sleepReceipt ?? fixture.clock) + 9)
    #expect((fixture.stallWakeObservedAt ?? fixture.clock) < (fixture.sleepReceipt ?? 0) + 45)
    #expect(fixture.generations == 1 && fixture.startStopCounts == [[2, 2, 2, 2]])
    #expect(fixture.references.count == 5 && fixture.references.allSatisfy { $0.value == nil })
    var wrong = measurement
    wrong.finding = .stopFailed
    #expect(!fixture.shutdownStallMatched(wrong, completion: completion))
    wrong = measurement
    wrong.wakeSeconds = 46
    #expect(!fixture.shutdownStallMatched(wrong, completion: completion))
    #expect(!fixture.shutdownStallMatched(measurement, completion: 149))
    fixture.events.append("recoveryStop:succeeded")
    #expect(!fixture.shutdownStallMatched(measurement, completion: completion))
}

@Test func t40ShutdownStallCancellationDoesNotPretendToStop() throws {
    let fixture = RecoveryRehearsalFixture(scenario: .sleepWake, stallInputA: true)
    fixture.shutdownStall = RecoveryStallGate()
    fixture.cancelled = true
    #expect(throws: IndependentCapture.Problem.self) { try fixture.run() }
    #expect(fixture.generations == 0 && fixture.events.allSatisfy { $0 != "recoveryStop:succeeded" })
}
