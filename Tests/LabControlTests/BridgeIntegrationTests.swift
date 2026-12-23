import ConversationCore
import Foundation
import Testing

@testable import LabControl

private final class BridgeIntegrationPrompts: VoicePrompts {
    let fixture: BridgeFixture
    var approved = true
    var stopped = false
    var closeCount = 0
    var cues: [VoiceCue] = []
    var audio: [([Float], [Float])] = []
    var stopAtBoth = false

    init(_ fixture: BridgeFixture) { self.fixture = fixture }
    func ready() -> Bool { approved }
    func cancelled() -> Bool { stopped }
    func show(_ cue: VoiceCue) throws {
        if case .route = cue {
            if cues.contains(where: {
                if case .route = $0 { return true }
                return false
            }) {
                audio.append((fixture.renderedA, fixture.renderedB))
            }
            fixture.clearRendered()
        }
        cues.append(cue)
        if cue == .route(.both) && stopAtBoth { stopped = true }
    }
    func response() -> VoiceAnswer? { nil }
    func close() { closeCount += 1 }
}

private func bridgeIntegrationRun(
    _ fixture: BridgeFixture, _ prompts: BridgeIntegrationPrompts, duration: Double = 1,
    sleep: ((Double) -> Void)? = nil
) throws -> VoiceMeasurement {
    try VoiceTrial.runBridge(
        duration: duration, prompts: prompts, event: { _, _ in }, cancelled: { false },
        dependencies: VoiceTrial.BridgeDependencies(
            now: fixture.now, sleep: sleep ?? fixture.sleep,
            outputs: { event, cancelled, body in
                try fixture.transport().runBridge(event: event, cancelled: cancelled, body: body)
            }))
}

private func t50TimingBridgeMeasurements() throws -> (VoiceMeasurement, VoiceMeasurement) {
    let fixture = BridgeFixture()
    let observed = try bridgeIntegrationRun(fixture, BridgeIntegrationPrompts(fixture))
    let proof = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    var phases = observed.phases
    let schedule = try T50Schedule.run(blocks: 8) { _ in (-4_083, 15_917) }
    try #require(schedule.timing.matched > schedule.timing.missingUnit)
    phases[0].timingAToB = schedule.timing
    let measurement = VoiceMeasurement(
        preflight: nil, phases: phases, rounds: [], issue: nil, outputPreflight: proof)
    try #require(measurement.phases.count == 3)
    return (measurement, observed)
}

@Test func t50TimingBridgeRoundtripAndReports() throws {
    let (measurement, _) = try t50TimingBridgeMeasurements()
    #expect(measurement.outcome(command: "bridge") == .passed)
    #expect(measurement.phases[0].timingAToB != nil && measurement.phases[0].timingBToA == nil)
    #expect(measurement.phases[1].timingAToB == nil && measurement.phases[1].timingBToA != nil)
    #expect(measurement.phases[2].timingAToB != nil && measurement.phases[2].timingBToA != nil)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try RunStore.create(
        directory: directory, command: "bridge", selectionJSON: voiceSelection, inventory: [],
        build: Data("build".utf8), durationSeconds: 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    try VoiceEvidence(
        runID: store.request.runID, requestHash: store.manifest.requestHash, measurement: measurement
    ).save(store: store)
    let result = RunResult(
        request: store.request, requestHash: store.manifest.requestHash, complete: true, outcome: .passed)
    try store.writeResult(result)
    #expect(GateName.allCases.allSatisfy { result.gates[$0]?.status == .notTested })
    let report = try #require(
        JSONSerialization.jsonObject(with: ReportRenderer.json(directory: directory)) as? [String: Any])
    let voice = try #require(report["voice"] as? [String: Any])
    let decoded = try JSONDecoder().decode(VoiceEvidence.self, from: JSONSerialization.data(withJSONObject: voice))
    try #require(decoded.measurement.phases.count == 3)
    let firstTiming = try #require(decoded.measurement.phases[0].timingAToB)
    #expect(firstTiming == measurement.phases[0].timingAToB)
    let schedule = try #require(firstTiming.outputSchedule)
    #expect(schedule.commitToFrame.count == firstTiming.matched - firstTiming.missingUnit)
    #expect(schedule.commitToBufferStart.count == schedule.commitToFrame.count)
    #expect(schedule.frameOffset.count == schedule.commitToFrame.count)
    #expect(decoded.measurement.phases[1].timingAToB == nil)
    #expect(decoded.measurement.phases[2].timingBToA == measurement.phases[2].timingBToA)
    let markdown = try ReportRenderer.markdown(directory: directory)
    #expect(markdown.contains("p95"))
    #expect(markdown.contains("matched \(firstTiming.matched)"))
    #expect(markdown.contains("commit to output buffer start (signed): \(schedule.commitToBufferStart.count) samples"))
    #expect(markdown.contains("output buffer start to frame (offset): \(schedule.frameOffset.count) samples"))
    #expect(markdown.contains("commit to output frame (signed, paired): \(schedule.commitToFrame.count) samples"))
    #expect(markdown.contains("timeline timestamp precedes the app's decision"))
    #expect(markdown.contains("not that a playback deadline was missed"))
    #expect(markdown.contains("unavailable"))
    let promoted = RunResult(
        request: store.request, requestHash: store.manifest.requestHash, complete: true, outcome: .passed,
        gates: [
            .latency: GateEvidence(status: .pass, reason: "Claimed", kind: .operatorAttestation, reference: "test")
        ])
    #expect(throws: (any Error).self) { try VoiceEvidence.read(store: store, result: promoted) }
}

@Test func t50TimingBridgeRejectsMalformedReplay() throws {
    let (measurement, observed) = try t50TimingBridgeMeasurements()
    var invalid = measurement.phases
    invalid[1].timingAToB = invalid[0].timingAToB
    let forged = VoiceMeasurement(
        preflight: nil, phases: invalid, rounds: [], issue: nil, outputPreflight: measurement.outputPreflight)
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(forged, command: "bridge", duration: 1)
    }
    var withdrawn = measurement.phases
    withdrawn[2].timingBToA = nil
    let incomplete = VoiceMeasurement(
        preflight: nil, phases: withdrawn, rounds: [], issue: nil, outputPreflight: measurement.outputPreflight)
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(incomplete, command: "bridge", duration: 1)
    }
    var historical = measurement.phases
    for index in historical.indices {
        historical[index].timingAToB = nil
        historical[index].timingBToA = nil
    }
    let legacy = VoiceMeasurement(
        preflight: nil, phases: historical, rounds: [], issue: nil, outputPreflight: measurement.outputPreflight)
    try VoiceEvidence.validate(legacy, command: "bridge", duration: 1)

    let synthetic = try #require(observed.outputPreflight)
    let fake = VoiceMeasurement(
        preflight: nil, phases: measurement.phases, rounds: [], issue: nil, outputPreflight: synthetic)
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(fake, command: "bridge", duration: 1)
    }

    var object = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(measurement)) as? [String: Any])
    var phases = try #require(object["phases"] as? [[String: Any]])
    try #require(phases.count == 3)
    var timing = try #require(phases[0]["timingAToB"] as? [String: Any])
    let tracked = try #require(timing["tracked"] as? Int)
    timing["matched"] = tracked + 1
    phases[0]["timingAToB"] = timing
    object["phases"] = phases
    let malformed = try JSONDecoder().decode(
        VoiceMeasurement.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(malformed, command: "bridge", duration: 1)
    }
}

@Test func t50TimingScheduleHistoricalAndMalformedReplay() throws {
    let (measurement, _) = try t50TimingBridgeMeasurements()
    let encoded = try JSONEncoder().encode(measurement)
    let original = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    var historical = original
    var historicalPhases = try #require(historical["phases"] as? [[String: Any]])
    for index in historicalPhases.indices {
        for key in ["timingAToB", "timingBToA"] {
            if var timing = historicalPhases[index][key] as? [String: Any] {
                timing.removeValue(forKey: "outputSchedule")
                historicalPhases[index][key] = timing
            }
        }
    }
    historical["phases"] = historicalPhases
    let legacy = try JSONDecoder().decode(
        VoiceMeasurement.self, from: JSONSerialization.data(withJSONObject: historical))
    try VoiceEvidence.validate(legacy, command: "bridge", duration: 1)
    let legacyTiming = try #require(legacy.phases[0].timingAToB)
    #expect(legacyTiming.matched > 0)
    #expect(legacyTiming.outputSchedule == nil)

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try RunStore.create(
        directory: directory, command: "bridge", selectionJSON: voiceSelection, inventory: [],
        build: Data("build".utf8), durationSeconds: 1)
    defer { try? FileManager.default.removeItem(at: directory) }
    try VoiceEvidence(
        runID: store.request.runID, requestHash: store.manifest.requestHash, measurement: legacy
    ).save(store: store)
    try store.writeResult(
        RunResult(
            request: store.request, requestHash: store.manifest.requestHash, complete: true, outcome: .passed))
    let markdown = try ReportRenderer.markdown(directory: directory)
    #expect(markdown.contains("capture to delivery"))
    #expect(!markdown.contains("commit to output buffer start"))

    var mixedPhases = historicalPhases
    let originalPhases = try #require(original["phases"] as? [[String: Any]])
    mixedPhases[0]["timingAToB"] = originalPhases[0]["timingAToB"]
    var mixed = historical
    mixed["phases"] = mixedPhases
    let mixedMeasurement = try JSONDecoder().decode(
        VoiceMeasurement.self, from: JSONSerialization.data(withJSONObject: mixed))
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(mixedMeasurement, command: "bridge", duration: 1)
    }
}

@Test func t50TimingScheduleRejectsMalformedDistributions() throws {
    let (measurement, _) = try t50TimingBridgeMeasurements()
    let original = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(measurement)) as? [String: Any])
    var phases = try #require(original["phases"] as? [[String: Any]])
    var timing = try #require(phases[0]["timingAToB"] as? [String: Any])
    let schedule = try #require(timing["outputSchedule"] as? [String: Any])
    for field in ["commitToBufferStart", "frameOffset", "commitToFrame"] {
        var malformedSchedule = schedule
        malformedSchedule.removeValue(forKey: field)
        timing["outputSchedule"] = malformedSchedule
        phases[0]["timingAToB"] = timing
        var malformed = original
        malformed["phases"] = phases
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(VoiceMeasurement.self, from: JSONSerialization.data(withJSONObject: malformed))
        }
    }
    for field in ["commitToBufferStart", "frameOffset", "commitToFrame"] {
        var malformedSchedule = schedule
        var distribution = try #require(malformedSchedule[field] as? [String: Any])
        distribution["count"] = 0
        malformedSchedule[field] = distribution
        timing["outputSchedule"] = malformedSchedule
        phases[0]["timingAToB"] = timing
        var malformed = original
        malformed["phases"] = phases
        let decoded = try JSONDecoder().decode(
            VoiceMeasurement.self, from: JSONSerialization.data(withJSONObject: malformed))
        #expect(throws: (any Error).self) {
            try VoiceEvidence.validate(decoded, command: "bridge", duration: 1)
        }
    }
}

@Test func t50TimingScheduleRejectsNegativeOffset() throws {
    let (measurement, _) = try t50TimingBridgeMeasurements()
    let original = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(measurement)) as? [String: Any])
    var phases = try #require(original["phases"] as? [[String: Any]])
    var timing = try #require(phases[0]["timingAToB"] as? [String: Any])
    var negativeSchedule = try #require(timing["outputSchedule"] as? [String: Any])
    var offset = try #require(negativeSchedule["frameOffset"] as? [String: Any])
    offset["medianMS"] = -1.0
    offset["p95MS"] = -1.0
    negativeSchedule["frameOffset"] = offset
    timing["outputSchedule"] = negativeSchedule
    phases[0]["timingAToB"] = timing
    var negative = original
    negative["phases"] = phases
    let decoded = try JSONDecoder().decode(
        VoiceMeasurement.self, from: JSONSerialization.data(withJSONObject: negative))
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(decoded, command: "bridge", duration: 1)
    }
}

@Test func t50TimingOutputControlRejectsBridgeSummary() throws {
    let (measurement, _) = try t50TimingBridgeMeasurements()
    let output = try outputControlMeasurement(.abNoMics)
    var phases = output.phases
    try #require(!phases.isEmpty)
    try #require(measurement.phases.count == 3)
    let timing: VoiceTiming = try #require(measurement.phases[0].timingAToB)
    phases[0].timingAToB = timing
    let invalid = OutputMeasurement(
        mode: output.mode, microphonePreflight: output.microphonePreflight,
        outputPreflight: output.outputPreflight, phases: phases, rounds: output.rounds, issue: output.issue)
    #expect(throws: (any Error).self) { try invalid.validateOutputStructure() }
}

@Test func voiceBridgeIntegrationRoutesLiveSamplesAndCleansUp() throws {
    let fixture = BridgeFixture()
    let prompts = BridgeIntegrationPrompts(fixture)
    let result = try bridgeIntegrationRun(fixture, prompts)
    prompts.audio.append((fixture.renderedA, fixture.renderedB))
    #expect(result.preflight == nil && result.outputPreflight?.issue == nil && result.issue == nil)
    #expect(result.outputPreflight?.starts.map(\.destinationA) == [false, true])
    #expect(result.phases.map(\.direction) == [.aToB, .bToA, .both])
    #expect(result.rounds.isEmpty && prompts.closeCount == 1)
    #expect(
        prompts.cues.filter {
            if case .route = $0 { return true }
            return false
        }
            == [.route(.aToB), .route(.bToA), .route(.both)])
    #expect(prompts.audio.count == 3)
    if prompts.audio.count == 3 {
        #expect(prompts.audio[0].0.isEmpty)
        #expect(!prompts.audio[0].1.isEmpty && prompts.audio[0].1.allSatisfy { $0 > 0 })
        #expect(!prompts.audio[1].0.isEmpty && prompts.audio[1].0.allSatisfy { $0 < 0 })
        #expect(prompts.audio[1].1.isEmpty)
        #expect(!prompts.audio[2].0.isEmpty && prompts.audio[2].0.allSatisfy { $0 < 0 })
        #expect(!prompts.audio[2].1.isEmpty && prompts.audio[2].1.allSatisfy { $0 > 0 })
    }
    #expect(fixture.silent.adapter.sessions.allSatisfy { !$0.running && $0.starts == 1 })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.starts == 1 && $0.stops == 1 })
    #expect(fixture.sessions.allSatisfy { $0.lane?.snapshot().invalidated == true && !$0.running })
}

@Test func voiceBridgeIntegrationWaitsForApprovalBeforeOpening() throws {
    let fixture = BridgeFixture()
    let prompts = BridgeIntegrationPrompts(fixture)
    prompts.approved = false
    var waited = false
    let result = try bridgeIntegrationRun(
        fixture, prompts,
        sleep: { seconds in
            #expect(fixture.sessions.isEmpty && fixture.silent.sinks.isEmpty)
            waited = true
            fixture.sleep(seconds)
            prompts.approved = true
        })
    #expect(waited && result.issue == nil && prompts.closeCount == 1)
}

@Test func voiceBridgeIntegrationReadinessTimeoutAndStopNeverOpenStreams() {
    for stop in [false, true] {
        let fixture = BridgeFixture()
        let prompts = BridgeIntegrationPrompts(fixture)
        prompts.approved = false
        var heartbeats = 0
        #expect(throws: (any Error).self) {
            try VoiceTrial.runBridge(
                duration: 1, prompts: prompts, event: { _, _ in heartbeats += 1 }, cancelled: { false },
                dependencies: VoiceTrial.BridgeDependencies(
                    now: fixture.now,
                    sleep: { seconds in
                        fixture.sleep(seconds)
                        if stop { prompts.stopped = true }
                    },
                    outputs: { event, cancelled, body in
                        try fixture.transport().runBridge(event: event, cancelled: cancelled, body: body)
                    }))
        }
        #expect(stop || heartbeats > 0)
        #expect(fixture.sessions.isEmpty && fixture.silent.sinks.isEmpty && prompts.closeCount == 1)
    }
}

@Test func voiceBridgeIntegrationRejectsInvalidRequestsBeforeOpening() {
    for duration in [0.0, -1, 0.5, 301, Double.infinity, Double.nan] {
        let fixture = BridgeFixture()
        let prompts = BridgeIntegrationPrompts(fixture)
        #expect(throws: RunContractError.self) { try bridgeIntegrationRun(fixture, prompts, duration: duration) }
        #expect(fixture.sessions.isEmpty && fixture.silent.sinks.isEmpty && prompts.closeCount == 1)
    }
    let fixture = BridgeFixture()
    let prompts = BridgeIntegrationPrompts(fixture)
    let transport = VoiceTestTransport()
    let session = VoiceSession(prompts: prompts, cancelled: { false })
    #expect(throws: RunContractError.self) {
        try session.run(transport: transport, command: "bridge", duration: 1, targets: [.both])
    }
    #expect(transport.patch == nil && fixture.sessions.isEmpty && fixture.silent.sinks.isEmpty)
}

@Test func voiceBridgeIntegrationStopClosesActiveStreams() {
    let fixture = BridgeFixture()
    let prompts = BridgeIntegrationPrompts(fixture)
    prompts.stopAtBoth = true
    #expect(throws: IndependentCapture.Problem.self) { try bridgeIntegrationRun(fixture, prompts) }
    #expect(prompts.closeCount == 1)
    #expect(fixture.sessions.allSatisfy { !$0.running && $0.lane?.snapshot().invalidated == true })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running && $0.stops == 1 })
}

@Test func voiceBridgeIntegrationPreflightAndAttachmentFailuresRecover() throws {
    for attachment in [false, true] {
        let fixture = BridgeFixture()
        let prompts = BridgeIntegrationPrompts(fixture)
        if attachment { fixture.failInputUID = SimulatedAdapter.secondUID } else { fixture.silent.stale = true }
        let result = try bridgeIntegrationRun(fixture, prompts)
        #expect(result.issue == (attachment ? .attachment : .preflight))
        #expect(result.outputPreflight?.recovered == true && result.phases.isEmpty)
        #expect(prompts.closeCount == 1)
        #expect(fixture.sessions.allSatisfy { !$0.running })
        #expect(fixture.sessions.allSatisfy { $0.lane == nil || $0.lane?.snapshot().invalidated == true })
        #expect(fixture.silent.sinks.allSatisfy { !$0.running })
        fixture.failInputUID = nil
        fixture.silent.stale = false
        let recovered = try bridgeIntegrationRun(fixture, BridgeIntegrationPrompts(fixture))
        #expect(recovered.issue == nil && recovered.phases.map(\.direction) == [.aToB, .bToA, .both])
        #expect(fixture.sessions.allSatisfy { !$0.running })
        #expect(fixture.silent.sinks.allSatisfy { !$0.running })
    }
}
