import Testing

@testable import LabControl

@Test func t40MicCaptureSilentWindowsIdentifyInputs() throws {
    for silentRoles in [[true, false], [false, true], [true, true]] {
        let fixture = BridgeFixture()
        var inPair = false
        var pairStart = 0.0
        var incidentTime = 0.0
        fixture.silent.adapter.silentInput = { uid in
            guard inPair else { return .signal }
            let silent = uid == SimulatedAdapter.firstUID ? silentRoles[0] : silentRoles[1]
            return silent ? .silence : .signal
        }
        let result = try fixture.transport().runRecovery(
            event: { kind, detail in
                if kind == "voiceStage" && detail == "inputA" {
                    inPair = true
                    pairStart = fixture.now()
                }
                if kind == "incident" { incidentTime = fixture.now() }
            }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
        let failure = try #require(result.inputFailure)
        let expected: InputFailure.Role =
            silentRoles == [true, true]
            ? .both
            : (silentRoles[0] ? .aInput : .bInput)
        #expect(result.issue == .input && failure.stage == .inputA)
        #expect(((incidentTime - pairStart) * 1_000_000_000).rounded() == 10_000_000_000)
        #expect(failure.role == expected && failure.reason == .noSignal)
        let countsA = try #require(failure.aInput)
        #expect(countsA.frames > 0 && failure.bInput.frames > 0)
        #expect((countsA.nonzeroSamples == 0) == silentRoles[0])
        #expect((failure.bInput.nonzeroSamples == 0) == silentRoles[1])
        #expect(result.inputStages?.count == 1)
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
        #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

@Test func t40MicCaptureStartupFailureSurvivesCleanupFailure() throws {
    let fixture = BridgeFixture()
    fixture.silent.failStop = true
    var inPair = false
    var incidents: [String] = []
    fixture.silent.adapter.silentInput = { uid in
        inPair && uid == SimulatedAdapter.firstUID ? .silence : .signal
    }
    let monitor = OutputMonitor(
        transport: try fixture.transport(),
        event: { kind, detail in
            if kind == "voiceStage" && detail == "inputA" { inPair = true }
            if kind == "incident" { incidents.append(detail) }
        }, cancelled: { false }, recovery: true)
    let result = try monitor.run(mode: .bAddOutputA) { _ in Issue.record("Unexpected handoff") }
    let failure = try #require(result.inputFailure)
    let countsA = try #require(failure.aInput)
    #expect(result.issue == .input && !result.recovered && result.localStopSucceeded == false)
    #expect(incidents == ["input", "cleanup"])
    #expect(failure.stage == .inputA && failure.role == .aInput && failure.reason == .noSignal)
    #expect(countsA.frames > 0 && countsA.nonzeroSamples == 0)
    #expect(failure.bInput.frames > 0 && failure.bInput.nonzeroSamples > 0)
    #expect(result.inputStages?.count == 1)
    #expect(monitor.inputs == nil && monitor.streams.isEmpty)
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func t40MicCaptureStallRetainsPriorWindowCounts() throws {
    for first in [true, false] {
        let fixture = BridgeFixture()
        var pairStart: Double?
        fixture.silent.adapter.silentInput = { uid in
            let stalledUID = first ? SimulatedAdapter.firstUID : SimulatedAdapter.secondUID
            if uid == stalledUID, let pairStart, fixture.now() - pairStart > 2 {
                return .missing
            }
            return .signal
        }
        let result = try fixture.transport().runRecovery(
            event: { kind, detail in
                if kind == "voiceStage" && detail == "inputA" { pairStart = fixture.now() }
            }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
        let failure = try #require(result.inputFailure)
        #expect(result.issue == .input && failure.stage == .inputA)
        #expect(failure.role == (first ? .aInput : .bInput) && failure.reason == .noProgress)
        #expect((failure.aInput?.frames ?? 0) > 0 && failure.bInput.frames > 0)
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

@Test func t40MicCaptureSilentBAfterEarlierStages() throws {
    for silentStage in [InputFailure.Stage.outputB, .outputA] {
        let fixture = BridgeFixture()
        var silent = false
        fixture.silent.adapter.silentInput = { uid in
            silent && uid == SimulatedAdapter.secondUID ? .silence : .signal
        }
        let result = try fixture.transport().runRecovery(
            event: { kind, detail in
                if kind == "voiceStage" && detail == silentStage.rawValue { silent = true }
            }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
        let failure = try #require(result.inputFailure)
        let stages = try #require(result.inputStages)
        #expect(result.issue == .input && failure.stage == silentStage)
        #expect(failure.role == .bInput && failure.reason == .noSignal)
        #expect(failure.bInput.frames > 0 && failure.bInput.nonzeroSamples == 0)
        #expect(stages.count == (silentStage == .outputB ? 0 : 2))
        #expect(stages.allSatisfy { $0.bFrames > 0 && $0.bNonzeroSamples > 0 })
        if silentStage == .outputA {
            let countsA = try #require(failure.aInput)
            #expect(countsA.frames > 0 && countsA.nonzeroSamples > 0)
            if stages.count == 2 {
                #expect((stages[1].aFrames ?? 0) > 0 && (stages[1].aNonzeroSamples ?? 0) > 0)
            }
        } else {
            #expect(failure.aInput == nil)
        }
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
        #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

@Test func t40MicCaptureConstructionStartAndReadFailures() throws {
    for reason in [InputFailure.Reason.prepare, .start, .read] {
        for first in [false, true] {
            let fixture = BridgeFixture()
            let uid = first ? SimulatedAdapter.firstUID : SimulatedAdapter.secondUID
            switch reason {
            case .prepare: fixture.failInputConstructionUID = uid
            case .start: fixture.failInputStartUID = uid
            case .read:
                fixture.inputCheck = { checked in
                    if checked == uid { throw IndependentCapture.Problem.unavailable("Synthetic read failed") }
                }
            default: break
            }
            let result = try fixture.transport().runRecovery(
                event: { _, _ in }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
            let failure = try #require(result.inputFailure)
            #expect(result.issue == .input && failure.reason == reason)
            #expect(failure.stage == (first ? .inputA : .inputB))
            #expect(failure.role == (first ? .aInput : .bInput))
            #expect((failure.aInput != nil) == first)
            #expect(failure.bInput.frames == 0)
            #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
            #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
        }
    }
}

@Test func t40MicCaptureInvalidCountersAndFormatChanges() throws {
    for formatChange in [false, true] {
        let fixture = BridgeFixture()
        var pairStart: Double?
        fixture.inputReport = { uid, report in
            guard uid == SimulatedAdapter.firstUID, let pairStart, fixture.now() - pairStart > 2 else {
                return report
            }
            return alteredInputReport(report, formatChange: formatChange)
        }
        let result = try fixture.transport().runRecovery(
            event: { kind, detail in
                if kind == "voiceStage" && detail == "inputA" { pairStart = fixture.now() }
            }, cancelled: { false }, body: { _ in Issue.record("Unexpected handoff") })
        let failure = try #require(result.inputFailure)
        #expect(result.issue == (formatChange ? .format : .input))
        #expect(failure.stage == .inputA && failure.role == .aInput)
        #expect(failure.reason == (formatChange ? .formatChanged : .invalidCounters))
        #expect((failure.aInput?.frames ?? 0) > 0 && failure.bInput.frames > 0)
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
    }
}

private func alteredInputReport(_ report: IndependentCaptureReport, formatChange: Bool) -> IndependentCaptureReport {
    IndependentCaptureReport(
        requestedUID: report.requestedUID, resolvedUniqueID: report.resolvedUniqueID,
        resolvedName: report.resolvedName, backend: report.backend,
        sampleBuffers: formatChange ? report.sampleBuffers : 0,
        frames: formatChange ? report.frames : 0, zeroSamples: formatChange ? report.zeroSamples : 0,
        nonzeroSamples: formatChange ? report.nonzeroSamples : 0, rms: report.rms, peak: report.peak,
        observedFormat: formatChange ? "changed" : report.observedFormat,
        completedSeconds: report.completedSeconds, disposition: report.disposition, limitations: report.limitations)
}

@Test func t40MicCaptureHealthyAndLaterDisconnectHaveNoWarmupFailure() throws {
    for disconnect in [false, true] {
        let fixture = BridgeFixture()
        let result = try fixture.transport().runRecovery(
            event: { _, _ in }, cancelled: { false },
            body: { transport in
                if disconnect {
                    fixture.silent.routeAlive = false
                    transport.sleep(0.1)
                    try transport.poll()
                }
            })
        #expect(result.inputFailure == nil)
        #expect(result.issue == (disconnect ? .route : nil))
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops == 1 })
        #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
    }
}
