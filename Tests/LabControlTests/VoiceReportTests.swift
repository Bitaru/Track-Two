import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func voiceStore(_ command: String, outcome: RunOutcome) throws -> RunStore {
    let selection = Data(
        """
        {"schemaVersion":1,"a":{"inputUID":"00-11-22-33-44-55:input","outputUID":"00-11-22-33-44-55:output"},
         "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
        """.utf8)
    let devices = [
        "00-11-22-33-44-55:input", "00-11-22-33-44-55:output",
        "AA-BB-CC-DD-EE-FF:input", "AA-BB-CC-DD-EE-FF:output"
    ].enumerated().map {
        Endpoint(uid: $1, deviceID: UInt32($0 + 1), name: $1, transport: 0, inputChannels: 1, outputChannels: 2)
    }
    let store = try RunStore.create(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        command: command, selectionJSON: selection, inventory: devices, build: Data("build".utf8),
        durationSeconds: command == "bridge" ? 5 : 60)
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: outcome))
    return store
}

func voicePreflight(_ order: StagedOrder, synthetic: Bool = false) throws -> SilentMeasurement {
    var policy = SilentPlayback(order: order)
    var windows: [SilentPlayback.Window] = []
    var transitions: [SilentTransition] = []
    let input = StagedPair.Input(frames: 4000, nonzeroSamples: 4000, rms: 0.1)
    let output = SilentPlayback.Output(callbacks: 4, frames: 4000)
    let mono = SilentRoutes.Format(rate: 48000, channels: 1)
    let stereo = SilentRoutes.Format(rate: 48000, channels: 2)
    let routes = SilentRoutes.Snapshot(aInput: mono, bInput: mono, aOutput: stereo, bOutput: stereo)
    while policy.stage != .second {
        if transitions.last?.stage != policy.stage { transitions.append(.init(stage: policy.stage, routes: routes)) }
        let window = SilentPlayback.Window(
            stage: policy.stage, seconds: 0.25, aInput: input,
            bInput: policy.stage == .anchor ? nil : input,
            aOutput: policy.wantsAOutput ? output : nil, bOutput: policy.wantsBOutput ? output : nil)
        try policy.observe(window)
        windows.append(window)
    }
    return .init(
        synthetic: synthetic, order: order, windows: windows, transitions: transitions,
        finding: nil, stage: .second, issue: nil, recovered: true)
}

func voicePhases(_ directions: [VoiceDirection], bridge: Bool = false) -> [VoicePhase] {
    var countA: UInt64 = 0
    var countB: UInt64 = 0
    func stats(_ count: UInt64, rendered: UInt64) -> VoiceStats {
        .init(
            inputRate: 48000, outputRate: 48000, correctionPPM: 0, peak: count == 0 ? 0 : 0.05,
            acceptedFrames: count, renderedFrames: rendered, nonzeroFrames: count,
            underflows: 0, overflows: 0, droppedFrames: 0, discontinuities: 0,
            queuedFrames: 0, highWaterFrames: count == 0 ? 0 : 10, capacityFrames: 5762, invalidated: false)
    }
    return directions.enumerated().map { index, direction in
        if direction.sendsA { countA += 100 }
        if direction.sendsB { countB += 100 }
        return VoicePhase(
            direction: direction, seconds: bridge ? (index == 2 ? 5 : 2) : 1,
            aToB: stats(countA, rendered: UInt64(index + 1) * 100),
            bToA: stats(countB, rendered: UInt64(index + 1) * 100))
    }
}

private func voiceSave(_ measurement: VoiceMeasurement, store: RunStore, runID: String? = nil) throws {
    try VoiceEvidence(
        runID: runID ?? store.request.runID, requestHash: store.manifest.requestHash,
        measurement: measurement
    ).save(store: store)
}

@Test func voiceBridgeRoundtripAndMalformedClaims() throws {
    let store = try voiceStore("bridge", outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let proof = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    let phases = voicePhases([.aToB, .bToA, .both], bridge: true)
    let valid = VoiceMeasurement(preflight: nil, phases: phases, rounds: [], issue: nil, outputPreflight: proof)
    try voiceSave(valid, store: store)
    let json = try ReportRenderer.json(directory: store.directory)
    let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
    #expect(object["voice"] != nil)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("microphone B"))
    #expect(markdown.contains("accepted"))
    #expect(markdown.contains("No audio samples are stored."))
    let mixed = VoiceMeasurement(
        preflight: try voicePreflight(.ab), phases: phases, rounds: [], issue: nil, outputPreflight: proof)
    let missing = VoiceMeasurement(preflight: nil, phases: phases, rounds: [], issue: nil)
    #expect(mixed.outcome(command: "bridge") == .failed)
    #expect(missing.outcome(command: "bridge") == .failed)
    #expect(valid.outcome(command: "solo-ab") == .failed)
    let partial = OutputPreflight(
        synthetic: false, starts: Array(proof.starts.prefix(1)), issue: .route, recovered: true,
        inputStages: Array((proof.inputStages ?? []).prefix(1)))
    let activeAfterPartial = VoiceMeasurement(
        preflight: nil, phases: phases, rounds: [], issue: .transport, outputPreflight: partial)
    let synthetic = OutputPreflight(
        synthetic: true, starts: proof.starts, issue: nil, recovered: true, inputStages: proof.inputStages)
    let fake = VoiceMeasurement(preflight: nil, phases: phases, rounds: [], issue: nil, outputPreflight: synthetic)
    for invalid in [mixed, missing, activeAfterPartial, fake] {
        #expect(throws: (any Error).self) {
            try VoiceEvidence.validate(invalid, command: "bridge", duration: 5)
        }
        try voiceSave(invalid, store: store)
        #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    }
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(valid, command: "solo-ab", duration: 60)
    }
}

@Test func voiceBridgeRejectsMismatchedRatesAndProgress() throws {
    let proof = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    let phases = voicePhases([.aToB, .bToA, .both], bridge: true)
    let source = phases[0].aToB
    let wrong = VoiceStats(
        inputRate: 24000, outputRate: source.outputRate, correctionPPM: source.correctionPPM,
        peak: source.peak, acceptedFrames: source.acceptedFrames, renderedFrames: source.renderedFrames,
        nonzeroFrames: source.nonzeroFrames, underflows: source.underflows, overflows: source.overflows,
        droppedFrames: source.droppedFrames, discontinuities: source.discontinuities,
        queuedFrames: source.queuedFrames, highWaterFrames: source.highWaterFrames,
        capacityFrames: source.capacityFrames, invalidated: source.invalidated)
    var altered = phases
    altered[0] = .init(direction: .aToB, seconds: 2, aToB: wrong, bToA: phases[0].bToA)
    for invalid in [
        VoiceMeasurement(preflight: nil, phases: altered, rounds: [], issue: nil, outputPreflight: proof),
        VoiceMeasurement(
            preflight: nil, phases: Array(phases.prefix(2)), rounds: [], issue: nil,
            outputPreflight: proof),
        VoiceMeasurement(
            preflight: nil, phases: phases, rounds: [], issue: .responseTimeout,
            outputPreflight: proof)
    ] {
        #expect(throws: (any Error).self) {
            try VoiceEvidence.validate(invalid, command: "bridge", duration: 5)
        }
    }
}

@Test func voiceBridgePreservesPartialPreflight() throws {
    let store = try voiceStore("bridge", outcome: .failed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let proof = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    let partial = OutputPreflight(
        synthetic: false, starts: Array(proof.starts.prefix(1)), issue: .route, recovered: true,
        inputStages: Array((proof.inputStages ?? []).prefix(1)))
    try voiceSave(
        .init(preflight: nil, phases: [], rounds: [], issue: .preflight, outputPreflight: partial), store: store)
    #expect(try ReportRenderer.markdown(directory: store.directory).contains("preflight"))
}

@Test func voiceReportsBridgeAndBlindAnswers() throws {
    let bridge = try voiceStore("bridge", outcome: .passed)
    defer { try? FileManager.default.removeItem(at: bridge.directory) }
    let measurement = VoiceMeasurement(
        preflight: try voicePreflight(.ab),
        phases: voicePhases([.aToB, .bToA, .both], bridge: true), rounds: [], issue: nil)
    try voiceSave(measurement, store: bridge)
    let first = try ReportRenderer.json(directory: bridge.directory)
    #expect(first == (try ReportRenderer.json(directory: bridge.directory)))
    let root = try #require(JSONSerialization.jsonObject(with: first) as? [String: Any])
    #expect(root["voice"] != nil)
    let markdown = try ReportRenderer.markdown(directory: bridge.directory)
    #expect(markdown.contains("Automatic progress only"))
    #expect(markdown.contains("correction"))
    #expect(!markdown.contains("00-11-22-33-44-55:input"))
    let solo = try voiceStore("solo-ba", outcome: .passed)
    defer { try? FileManager.default.removeItem(at: solo.directory) }
    let rounds: [SoloRound] = [
        .init(direction: .silent, answer: .neither),
        .init(direction: .bToA, answer: .left), .init(direction: .both, answer: .both),
        .init(direction: .aToB, answer: .right)
    ]
    try voiceSave(
        .init(
            preflight: try voicePreflight(.ba), phases: voicePhases(rounds.map(\.direction)),
            rounds: rounds, issue: nil), store: solo)
    #expect(try ReportRenderer.markdown(directory: solo.directory).contains("Answer: left"))
}

@Test func voiceRejectsMissingIdentityAndReplayFalsification() throws {
    let store = try voiceStore("bridge", outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let preflight = try voicePreflight(.ab)
    let phases = voicePhases([.aToB, .bToA, .both], bridge: true)
    let valid = VoiceMeasurement(preflight: preflight, phases: phases, rounds: [], issue: nil)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    try voiceSave(valid, store: store, runID: "foreign")
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    let truncated = SilentMeasurement(
        synthetic: false, order: .ab, windows: Array(preflight.windows.dropLast()),
        transitions: preflight.transitions, finding: nil, stage: .second, issue: nil, recovered: true)
    try voiceSave(.init(preflight: truncated, phases: phases, rounds: [], issue: nil), store: store)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    var altered = phases
    altered[2] = .init(direction: .both, seconds: 4, aToB: phases[2].aToB, bToA: phases[2].bToA)
    try voiceSave(.init(preflight: preflight, phases: altered, rounds: [], issue: nil), store: store)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    altered = phases
    altered[0] = .init(direction: .aToB, seconds: 2, aToB: phases[0].aToB, bToA: phases[2].bToA)
    try voiceSave(.init(preflight: preflight, phases: altered, rounds: [], issue: nil), store: store)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    let muted = phases[0].bToA
    let stalled = VoiceStats(
        inputRate: muted.inputRate, outputRate: muted.outputRate, correctionPPM: muted.correctionPPM,
        peak: muted.peak, acceptedFrames: muted.acceptedFrames, renderedFrames: 0,
        nonzeroFrames: muted.nonzeroFrames, underflows: muted.underflows, overflows: muted.overflows,
        droppedFrames: muted.droppedFrames, discontinuities: muted.discontinuities,
        queuedFrames: muted.queuedFrames, highWaterFrames: muted.highWaterFrames,
        capacityFrames: muted.capacityFrames, invalidated: muted.invalidated)
    altered = phases
    altered[0] = .init(direction: .aToB, seconds: 2, aToB: phases[0].aToB, bToA: stalled)
    try voiceSave(.init(preflight: preflight, phases: altered, rounds: [], issue: nil), store: store)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    try voiceSave(valid, store: store)
    let gate = GateEvidence(status: .pass, reason: "claimed", kind: .automaticMeasurement, reference: "voice.json")
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: .passed, gates: [.outputAddressing: gate]))
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}

@Test func voicePreservesPostPreflightTransportFailure() throws {
    let store = try voiceStore("bridge", outcome: .failed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let complete = try voicePreflight(.ab)
    let interrupted = SilentMeasurement(
        synthetic: false, order: .ab, windows: complete.windows,
        transitions: complete.transitions, finding: nil, stage: .second,
        issue: .route, recovered: true)
    let phases = voicePhases([.aToB, .bToA], bridge: true)
    let measurement = VoiceMeasurement(preflight: interrupted, phases: phases, rounds: [], issue: .transport)
    try voiceSave(measurement, store: store)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("preflight issue: route"))
    #expect(markdown.contains("Issue: transport"))
    #expect(markdown.contains("bToA"))
    #expect(measurement.outcome(command: "bridge") == .failed)

    let timeout = VoiceMeasurement(
        preflight: interrupted, phases: voicePhases([.aToB]),
        rounds: [], issue: .responseTimeout)
    #expect(timeout.outcome(command: "solo-ab") == .failed)
    let pending = try voiceStore("solo-ab", outcome: .pending)
    defer { try? FileManager.default.removeItem(at: pending.directory) }
    try voiceSave(timeout, store: pending)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: pending.directory) }
}

@Test func voicePreservesInterruptedPreflight() throws {
    let store = try voiceStore("bridge", outcome: .failed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let complete = try voicePreflight(.ab)
    let windows = Array(complete.windows.prefix(4))
    let interrupted = SilentMeasurement(
        synthetic: false, order: .ab, windows: windows,
        transitions: Array(complete.transitions.prefix(1)), finding: nil, stage: .anchor,
        issue: .route, recovered: true)
    try voiceSave(.init(preflight: interrupted, phases: [], rounds: [], issue: .preflight), store: store)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("preflight issue: route"))
    #expect(markdown.contains("Issue: preflight"))
}

@Test func outputControlPitchCannotContaminateHistoricalEvidence() throws {
    let store = try voiceStore("solo-ab", outcome: .failed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let preflight = try voicePreflight(.ab)
    let rounds: [SoloRound] = [
        .init(direction: .aToB, answer: .low), .init(direction: .bToA, answer: .left),
        .init(direction: .both, answer: .both), .init(direction: .silent, answer: .neither)
    ]
    let phases = voicePhases(rounds.map(\.direction))
    try voiceSave(.init(preflight: preflight, phases: phases, rounds: rounds, issue: nil), store: store)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }

    var altered = phases
    altered[0].toneCue = .rightLow
    let mismatched = [
        SoloRound(direction: .aToB, answer: .left), rounds[1], rounds[2], rounds[3]
    ]
    try voiceSave(.init(preflight: preflight, phases: altered, rounds: mismatched, issue: nil), store: store)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }

    let encoded = try JSONEncoder().encode(phases[0])
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(object["toneCue"] == nil)
    #expect(try JSONDecoder().decode(VoicePhase.self, from: encoded).toneCue == nil)
}

@Test func voiceMismatchAndTimeoutRemainScoped() throws {
    let rounds: [SoloRound] = [
        .init(direction: .aToB, answer: .left),
        .init(direction: .bToA, answer: .left), .init(direction: .both, answer: .both),
        .init(direction: .silent, answer: .neither)
    ]
    let store = try voiceStore("solo-ab", outcome: .failed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let preflight = try voicePreflight(.ab)
    try voiceSave(
        .init(
            preflight: preflight, phases: voicePhases(rounds.map(\.direction)),
            rounds: rounds, issue: nil), store: store)
    #expect(try ReportRenderer.markdown(directory: store.directory).contains("match: false"))
    let pending = try voiceStore("solo-ab", outcome: .pending)
    defer { try? FileManager.default.removeItem(at: pending.directory) }
    try voiceSave(
        .init(
            preflight: preflight, phases: voicePhases([.aToB]), rounds: [],
            issue: .responseTimeout), store: pending)
    #expect(try ReportRenderer.markdown(directory: pending.directory).contains("responseTimeout"))
}
