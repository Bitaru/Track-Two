import ConversationCore
import Foundation
import Testing

@testable import LabControl

func outputControlStore(_ mode: OutputMode, outcome: RunOutcome) throws -> RunStore {
    let selection = Data(
        """
        {"schemaVersion":1,"a":{"inputUID":"00-11-22-33-44-55:input","outputUID":"00-11-22-33-44-55:output"},
         "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
        """.utf8)
    let store = try RunStore.create(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        command: mode.command, selectionJSON: selection, inventory: [], build: Data("build".utf8),
        durationSeconds: mode.duration)
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: outcome))
    return store
}

private func outputControlStages(_ mode: OutputMode, routes: SilentRoutes.Snapshot) -> [OutputInputStage]? {
    guard mode.requiredInputStages > 0 else { return nil }
    var stages: [OutputInputStage] = [
        .init(
            withA: false, routes: routes, seconds: 3, bFrames: 100, bNonzeroSamples: 50,
            aFrames: nil, aNonzeroSamples: nil, outputFrames: 100, outputCallbacks: 2)
    ]
    if mode.requiredInputStages >= 2 {
        stages.append(
            .init(
                withA: true, routes: routes, seconds: 10, bFrames: 200, bNonzeroSamples: 80,
                aFrames: 150, aNonzeroSamples: 60, outputFrames: 200, outputCallbacks: 4))
    }
    if mode == .bAddOutputA {
        stages.append(
            .init(
                withA: true, routes: routes, seconds: 10, bFrames: 210, bNonzeroSamples: 90,
                aFrames: 160, aNonzeroSamples: 70, outputFrames: 220, outputCallbacks: 5))
    }
    return stages
}

func outputControlMeasurement(_ mode: OutputMode) throws -> OutputMeasurement {
    let preflight = try voicePreflight(.ba)
    let routes = try #require(preflight.transitions.last?.routes)
    let starts: [OutputStart] =
        mode.onlyOutputB
        ? [.init(destinationA: false, routes: routes, seconds: 3, frames: 100, callbacks: 2)]
        : mode == .bAddOutputA
            ? [
                .init(destinationA: false, routes: routes, seconds: 3, frames: 100, callbacks: 2),
                .init(destinationA: true, routes: routes, seconds: 10, frames: 330, callbacks: 7)
            ]
            : [
                .init(destinationA: true, routes: routes, seconds: 3, frames: 100, callbacks: 2),
                .init(destinationA: false, routes: routes, seconds: 10, frames: 200, callbacks: 4)
            ]
    let rounds: [SoloRound] =
        mode.onlyOutputB
        ? [
            .init(direction: .aToB, answer: .right), .init(direction: .silent, answer: .neither),
            .init(direction: .aToB, answer: .right), .init(direction: .silent, answer: .neither)
        ]
        : [
            .init(direction: .aToB, answer: .right), .init(direction: .bToA, answer: .left),
            .init(direction: .both, answer: .both), .init(direction: .silent, answer: .neither)
        ]
    var phases = voicePhases(rounds.map(\.direction))
    if mode.onlyOutputB {
        phases = phases.map { phase in
            let source = phase.bToA
            let idle = VoiceStats(
                inputRate: source.inputRate, outputRate: source.outputRate, correctionPPM: 0,
                peak: 0, acceptedFrames: 0, renderedFrames: 0, nonzeroFrames: 0, underflows: 0,
                overflows: 0, droppedFrames: 0, discontinuities: 0, queuedFrames: 0, highWaterFrames: 0,
                capacityFrames: source.capacityFrames, invalidated: false)
            return VoicePhase(direction: phase.direction, seconds: phase.seconds, aToB: phase.aToB, bToA: idle)
        }
    }
    let stages = outputControlStages(mode, routes: routes)
    return .init(
        mode: mode, microphonePreflight: mode == .baMics ? preflight : nil,
        outputPreflight: mode == .baMics
            ? nil
            : .init(
                synthetic: false, starts: starts,
                issue: nil, recovered: true, inputStages: stages),
        phases: phases, rounds: rounds, issue: nil)
}

func outputControlSave(_ measurement: OutputMeasurement, store: RunStore) throws {
    try OutputEvidence(
        runID: store.request.runID, requestHash: store.manifest.requestHash,
        measurement: measurement
    ).save(store: store)
}

@Test func outputControlRejectsTamperedEvidence() throws {
    let store = try outputControlStore(.bOnly, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try outputControlMeasurement(.bOnly)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
    #expect(throws: (any Error).self) {
        try OutputEvidence(
            runID: "foreign", requestHash: store.manifest.requestHash,
            measurement: valid
        ).save(store: store)
    }
    let preflight = try #require(valid.outputPreflight)
    let start = try #require(preflight.starts.first)
    let badStart = OutputPreflight(
        synthetic: false,
        starts: [.init(destinationA: true, routes: start.routes, seconds: 3, frames: 100, callbacks: 2)],
        issue: nil, recovered: true)
    #expect(throws: (any Error).self) {
        try outputControlSave(
            .init(
                mode: .bOnly, microphonePreflight: nil, outputPreflight: badStart,
                phases: valid.phases, rounds: valid.rounds, issue: nil), store: store)
    }
    let falseRender = voicePhases(valid.phases.map(\.direction))
    #expect(throws: (any Error).self) {
        try outputControlSave(
            .init(
                mode: .bOnly, microphonePreflight: nil, outputPreflight: preflight,
                phases: falseRender, rounds: valid.rounds, issue: nil), store: store)
    }
    try outputControlSave(valid, store: store)
    let gate = GateEvidence(
        status: .pass, reason: "claimed", kind: .automaticMeasurement,
        reference: "output-control.json")
    try store.writeResult(
        .init(
            request: store.request, requestHash: store.manifest.requestHash,
            complete: true, outcome: .passed, gates: [.outputAddressing: gate]))
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}

@Test func outputControlRejectsTamperedTrials() throws {
    let store = try outputControlStore(.abNoMics, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try outputControlSave(outputControlMeasurement(.abNoMics), store: store)
    let file = store.directory.appendingPathComponent("output-control.json")
    let data = try Data(contentsOf: file)
    var document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    var trials = try #require(document["trials"] as? [[String: Any]])
    trials[0]["targetEar"] = "left"
    document["trials"] = trials
    try JSONSerialization.data(withJSONObject: document).write(to: file)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}

@Test func outputControlWrongAnswerRemainsFailed() throws {
    let store = try outputControlStore(.abNoMics, outcome: .failed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try outputControlMeasurement(.abNoMics)
    var rounds = valid.rounds
    rounds[0] = .init(direction: .aToB, answer: .left)
    try outputControlSave(
        .init(
            mode: .abNoMics, microphonePreflight: nil,
            outputPreflight: valid.outputPreflight, phases: valid.phases,
            rounds: rounds, issue: nil), store: store)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("Response: left; match: false"))
}

@Test func outputControlRejectsSyntheticAndInventedPreflight() throws {
    let store = try outputControlStore(.abNoMics, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try outputControlMeasurement(.abNoMics)
    let preflight = try #require(valid.outputPreflight)
    let start = preflight.starts[0]
    for altered in [
        OutputPreflight(synthetic: true, starts: preflight.starts, issue: nil, recovered: true),
        OutputPreflight(
            synthetic: false,
            starts: [
                .init(destinationA: true, routes: start.routes, seconds: 2, frames: 100, callbacks: 2),
                preflight.starts[1]
            ], issue: nil, recovered: true),
        OutputPreflight(
            synthetic: false,
            starts: [
                .init(destinationA: true, routes: start.routes, seconds: 3, frames: 0, callbacks: 2),
                preflight.starts[1]
            ], issue: nil, recovered: true)
    ] {
        #expect(throws: (any Error).self) {
            try outputControlSave(
                .init(
                    mode: .abNoMics, microphonePreflight: nil, outputPreflight: altered,
                    phases: valid.phases, rounds: valid.rounds, issue: nil), store: store)
        }
    }
    let spurious = OutputPreflight(
        synthetic: false, starts: preflight.starts, issue: nil, recovered: true, inputStages: [])
    #expect(throws: (any Error).self) {
        try outputControlSave(
            .init(
                mode: .abNoMics, microphonePreflight: nil, outputPreflight: spurious,
                phases: valid.phases, rounds: valid.rounds, issue: nil), store: store)
    }
    let microphones = try voicePreflight(.ba, synthetic: true)
    #expect(throws: (any Error).self) {
        try outputControlSave(
            .init(
                mode: .abNoMics, microphonePreflight: microphones,
                outputPreflight: preflight, phases: valid.phases,
                rounds: valid.rounds, issue: nil), store: store)
    }
}

private func outputControlMalformedStages(_ originalStages: [[String: Any]]) throws -> [[[String: Any]]] {
    let mutations: [((Int, String), Any)] = [
        ((0, "withA"), true), ((0, "aFrames"), 1), ((0, "outputFrames"), 99),
        ((0, "bNonzeroSamples"), 101), ((1, "aNonzeroSamples"), 0),
        ((1, "bFrames"), 0), ((1, "seconds"), 10.36)
    ]
    var cases = mutations.map { location, value in
        var stages = originalStages
        stages[location.0][location.1] = value
        return stages
    }
    var stages = originalStages
    var routes = try #require(stages[1]["routes"] as? [String: Any])
    var format = try #require(routes["bOutput"] as? [String: Any])
    format["rate"] = 12345
    routes["bOutput"] = format
    stages[1]["routes"] = routes
    cases.append(stages)
    cases.append(Array(originalStages.prefix(1)))
    cases.append(originalStages + [originalStages[1]])
    return cases
}

@Test func outputControlDuplexRejectsMalformedProof() throws {
    let store = try outputControlStore(.bAddMicA, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try outputControlMeasurement(.bAddMicA)
    let preflight = try #require(valid.outputPreflight)
    let encoded = try JSONEncoder().encode(preflight)
    let original = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let originalStages = try #require(original["inputStages"] as? [[String: Any]])
    let cases = try outputControlMalformedStages(originalStages)

    for badStages in cases {
        var document = original
        document["inputStages"] = badStages
        let altered = try JSONDecoder().decode(
            OutputPreflight.self, from: JSONSerialization.data(withJSONObject: document))
        #expect(throws: (any Error).self) {
            try outputControlSave(
                .init(
                    mode: .bAddMicA, microphonePreflight: nil, outputPreflight: altered,
                    phases: valid.phases, rounds: valid.rounds, issue: nil), store: store)
        }
    }

    var missing = original
    missing.removeValue(forKey: "inputStages")
    let altered = try JSONDecoder().decode(
        OutputPreflight.self, from: JSONSerialization.data(withJSONObject: missing))
    #expect(throws: (any Error).self) {
        try outputControlSave(
            .init(
                mode: .bAddMicA, microphonePreflight: nil, outputPreflight: altered,
                phases: valid.phases, rounds: valid.rounds, issue: nil), store: store)
    }

    try outputControlSave(valid, store: store)
    let file = store.directory.appendingPathComponent("output-control.json")
    var evidence = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    var measurement = try #require(evidence["measurement"] as? [String: Any])
    var proof = try #require(measurement["outputPreflight"] as? [String: Any])
    proof["inputStages"] = cases[0]
    measurement["outputPreflight"] = proof
    evidence["measurement"] = measurement
    try JSONSerialization.data(withJSONObject: evidence).write(to: file)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}

@Test func outputControlDuplexUsesLastStageRoutes() throws {
    let store = try outputControlStore(.bAddMicA, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try outputControlMeasurement(.bAddMicA)
    var document = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
    var preflight = try #require(document["outputPreflight"] as? [String: Any])
    var stages = try #require(preflight["inputStages"] as? [[String: Any]])
    var routes = try #require(stages[1]["routes"] as? [String: Any])
    var format = try #require(routes["aOutput"] as? [String: Any])
    format["rate"] = 44100
    routes["aOutput"] = format
    stages[1]["routes"] = routes
    preflight["inputStages"] = stages
    document["outputPreflight"] = preflight
    var phases = try #require(document["phases"] as? [[String: Any]])
    for index in phases.indices {
        var stats = try #require(phases[index]["bToA"] as? [String: Any])
        stats["outputRate"] = 44100
        phases[index]["bToA"] = stats
    }
    document["phases"] = phases
    let changed = try JSONDecoder().decode(
        OutputMeasurement.self, from: JSONSerialization.data(withJSONObject: document))
    try outputControlSave(changed, store: store)
    _ = try ReportRenderer.json(directory: store.directory)
}

@Test func outputControlDuplexPartialProof() throws {
    for mode in [OutputMode.bDuplex, .bAddMicA] {
        let valid = try outputControlMeasurement(mode)
        let preflight = try #require(valid.outputPreflight)
        let stages = try #require(preflight.inputStages)
        let counts = mode == .bAddMicA ? [0, 1] : [0]
        for count in counts {
            let store = try outputControlStore(mode, outcome: .failed)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            let partial = OutputPreflight(
                synthetic: false, starts: Array(preflight.starts.prefix(count)),
                issue: .input, recovered: true, inputStages: Array(stages.prefix(count)))
            try outputControlSave(
                .init(
                    mode: mode, microphonePreflight: nil, outputPreflight: partial,
                    phases: [], rounds: [], issue: .preflight), store: store)
            let markdown = try ReportRenderer.markdown(directory: store.directory)
            #expect(markdown.contains("preflight issue: input"))
            #expect(markdown.contains("Input stage 1") == (count == 1))
            _ = try ReportRenderer.json(directory: store.directory)
            let inconsistent = OutputPreflight(
                synthetic: false, starts: count == 0 ? preflight.starts : [],
                issue: .input, recovered: true, inputStages: Array(stages.prefix(count)))
            #expect(throws: (any Error).self) {
                try outputControlSave(
                    .init(
                        mode: mode, microphonePreflight: nil, outputPreflight: inconsistent,
                        phases: [], rounds: [], issue: .preflight), store: store)
            }
        }
    }
}

@Test func outputControlPreservesPartialAndTimeout() throws {
    let valid = try outputControlMeasurement(.abNoMics)
    let preflight = try #require(valid.outputPreflight)
    let failed = try outputControlStore(.abNoMics, outcome: .failed)
    defer { try? FileManager.default.removeItem(at: failed.directory) }
    let partial = OutputPreflight(
        synthetic: false, starts: Array(preflight.starts.prefix(1)),
        issue: .output, recovered: true)
    try outputControlSave(
        .init(
            mode: .abNoMics, microphonePreflight: nil, outputPreflight: partial,
            phases: [], rounds: [], issue: .preflight), store: failed)
    #expect(try ReportRenderer.markdown(directory: failed.directory).contains("preflight issue: output"))
    let pending = try outputControlStore(.abNoMics, outcome: .pending)
    defer { try? FileManager.default.removeItem(at: pending.directory) }
    try outputControlSave(
        .init(
            mode: .abNoMics, microphonePreflight: nil, outputPreflight: preflight,
            phases: Array(valid.phases.prefix(1)), rounds: [], issue: .responseTimeout),
        store: pending)
    #expect(try ReportRenderer.markdown(directory: pending.directory).contains("Response: no answer"))

    let noSignal = try outputControlStore(.abNoMics, outcome: .failed)
    defer { try? FileManager.default.removeItem(at: noSignal.directory) }
    try outputControlSave(
        .init(
            mode: .abNoMics, microphonePreflight: nil, outputPreflight: preflight,
            phases: Array(valid.phases.prefix(1)), rounds: [], issue: .noSignal),
        store: noSignal)
    #expect(try ReportRenderer.markdown(directory: noSignal.directory).contains("Issue: noSignal"))
}
