import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func outputControlReportsEveryMode() throws {
    for mode in [OutputMode.bOnly, .baMics, .abNoMics, .bDuplex, .bAddMicA, .bAddOutputA] {
        let store = try outputControlStore(mode, outcome: .passed)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try outputControlSave(outputControlMeasurement(mode), store: store)
        let first = try ReportRenderer.json(directory: store.directory)
        #expect(first == (try ReportRenderer.json(directory: store.directory)))
        let report = try #require(JSONSerialization.jsonObject(with: first) as? [String: Any])
        let output = try #require(report["outputControl"] as? [String: Any])
        let trials = try #require(output["trials"] as? [[String: Any]])
        #expect(trials.count == 4)
        #expect(trials.allSatisfy { $0["matches"] as? Bool == true })
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        #expect(markdown.contains("Mode: \(mode.rawValue)"))
        #expect(markdown.contains("target right"))
        #expect(markdown.contains("Response: right; match: true"))
        if mode.requiredInputStages > 0 {
            #expect(markdown.contains("Input stage 1: 3.0 seconds"))
            #expect(markdown.contains("B microphone 100 frames, 50 nonzero samples"))
            #expect(markdown.contains("B output 100 frames, 2 callbacks"))
            #expect(!markdown.contains("00-11-22-33-44-55"))
            if mode.requiredInputStages >= 2 {
                #expect(markdown.contains("A microphone 150 frames, 60 nonzero samples"))
            }
        }
        if mode == .bAddOutputA {
            let detail =
                "Simultaneous four-path stage; A output 330 frames, 7 callbacks; "
                + "B output 220 frames, 5 callbacks"
            #expect(markdown.contains(detail))
            #expect(!markdown.contains("AA-BB-CC-DD-EE-FF"))
        }
    }
}

private func outputControlLastDocument() throws -> [String: Any] {
    let data = try JSONEncoder().encode(outputControlMeasurement(.bAddOutputA))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func outputControlLastDecode(_ document: [String: Any]) throws -> OutputMeasurement {
    try JSONDecoder().decode(OutputMeasurement.self, from: JSONSerialization.data(withJSONObject: document))
}

@Test func outputControlLastPartialProof() throws {
    let valid = try outputControlMeasurement(.bAddOutputA)
    let preflight = try #require(valid.outputPreflight)
    let stages = try #require(preflight.inputStages)
    for count in 0...2 {
        let store = try outputControlStore(.bAddOutputA, outcome: .failed)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let partial = OutputPreflight(
            synthetic: false, starts: Array(preflight.starts.prefix(count == 0 ? 0 : 1)),
            issue: .output, recovered: true, inputStages: Array(stages.prefix(count)))
        try outputControlSave(
            .init(
                mode: .bAddOutputA, microphonePreflight: nil, outputPreflight: partial,
                phases: [], rounds: [], issue: .preflight), store: store)
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        #expect(markdown.contains("Input stage 2") == (count == 2))
        #expect(!markdown.contains("Simultaneous four-path stage"))
        _ = try ReportRenderer.json(directory: store.directory)
    }
}

@Test func voiceBridgeOutputPreflightValidatesPrefixesAndFinalRoutes() throws {
    let proof = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    let stages = try #require(proof.inputStages)
    for count in 0...3 {
        let partial = OutputPreflight(
            synthetic: false, starts: Array(proof.starts.prefix(count == 0 ? 0 : (count == 3 ? 2 : 1))),
            issue: count == 3 ? nil : .output, recovered: true, inputStages: Array(stages.prefix(count)))
        let result = try partial.validate(mode: .bAddOutputA, issue: count == 3 ? nil : .preflight)
        #expect(result.ready == (count == 3))
        #expect(result.routes == (count == 0 ? nil : stages[count - 1].routes))
    }
}

@Test func voiceBridgeOutputPreflightRejectsMissingPrefixAndLostProgress() throws {
    let proof = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    let stages = try #require(proof.inputStages)
    let missingStages = OutputPreflight(
        synthetic: false, starts: [], issue: .output, recovered: true, inputStages: nil)
    let missingStart = OutputPreflight(
        synthetic: false, starts: [], issue: .output, recovered: true, inputStages: [stages[0]])
    let lostProgress = OutputPreflight(
        synthetic: false, starts: proof.starts, issue: .output,
        recovered: true, inputStages: [stages[0], stages[2]])
    for partial in [missingStages, missingStart, lostProgress] {
        #expect(throws: (any Error).self) { try partial.validate(mode: .bAddOutputA, issue: .preflight) }
    }
}

private func outputControlLastMalformedCases(_ proof: [String: Any]) throws -> [[String: Any]] {
    let stages = try #require(proof["inputStages"] as? [[String: Any]])
    let starts = try #require(proof["starts"] as? [[String: Any]])
    var cases: [[String: Any]] = []
    let mutations: [(String, Any)] = [
        ("withA", false), ("aNonzeroSamples", 0), ("bNonzeroSamples", 0),
        ("outputFrames", 0), ("seconds", 10.1)
    ]
    for (key, value) in mutations {
        var changed = stages
        changed[2][key] = value
        var candidate = proof
        candidate["inputStages"] = changed
        cases.append(candidate)
    }
    for key in ["aInput", "bInput", "bOutput", "aOutput"] {
        var changed = stages
        var routes = try #require(changed[2]["routes"] as? [String: Any])
        var format = try #require(routes[key] as? [String: Any])
        format["rate"] = 12345
        routes[key] = format
        changed[2]["routes"] = routes
        var candidate = proof
        candidate["inputStages"] = changed
        cases.append(candidate)
        if key != "aOutput" {
            var matchedStarts = starts
            matchedStarts[1]["routes"] = routes
            candidate["starts"] = matchedStarts
            cases.append(candidate)
        }
    }
    for count in 0...2 {
        var candidate = proof
        candidate["inputStages"] = Array(stages.prefix(count))
        candidate["starts"] = starts
        cases.append(candidate)
    }
    var wrongOrder = proof
    wrongOrder["starts"] = starts.reversed().map { $0 }
    cases.append(wrongOrder)
    return cases
}

@Test func outputControlLastRejectsMalformedProof() throws {
    let store = try outputControlStore(.bAddOutputA, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let original = try outputControlLastDocument()
    let proof = try #require(original["outputPreflight"] as? [String: Any])
    let cases = try outputControlLastMalformedCases(proof)
    for candidate in cases {
        var document = original
        document["outputPreflight"] = candidate
        let altered = try outputControlLastDecode(document)
        #expect(throws: (any Error).self) { try outputControlSave(altered, store: store) }
    }
    try outputControlSave(outputControlMeasurement(.bAddOutputA), store: store)
    let file = store.directory.appendingPathComponent("output-control.json")
    var evidence = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    var measurement = try #require(evidence["measurement"] as? [String: Any])
    measurement["outputPreflight"] = cases[0]
    evidence["measurement"] = measurement
    try JSONSerialization.data(withJSONObject: evidence).write(to: file)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}

@Test func outputControlOldTwoOutputFormatRemainsFixed() throws {
    let store = try outputControlStore(.abNoMics, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var document = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(outputControlMeasurement(.abNoMics))) as? [String: Any])
    var proof = try #require(document["outputPreflight"] as? [String: Any])
    var starts = try #require(proof["starts"] as? [[String: Any]])
    var routes = try #require(starts[1]["routes"] as? [String: Any])
    var format = try #require(routes["aOutput"] as? [String: Any])
    format["rate"] = 44100
    routes["aOutput"] = format
    starts[1]["routes"] = routes
    proof["starts"] = starts
    document["outputPreflight"] = proof
    let changed = try outputControlLastDecode(document)
    #expect(throws: (any Error).self) { try outputControlSave(changed, store: store) }
}

@Test func outputControlLastUsesFinalActiveRoutes() throws {
    let store = try outputControlStore(.bAddOutputA, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var document = try outputControlLastDocument()
    var proof = try #require(document["outputPreflight"] as? [String: Any])
    var stages = try #require(proof["inputStages"] as? [[String: Any]])
    var starts = try #require(proof["starts"] as? [[String: Any]])
    var routes = try #require(stages[2]["routes"] as? [String: Any])
    var format = try #require(routes["aOutput"] as? [String: Any])
    format["rate"] = 44100
    routes["aOutput"] = format
    stages[2]["routes"] = routes
    starts[1]["routes"] = routes
    proof["inputStages"] = stages
    proof["starts"] = starts
    document["outputPreflight"] = proof
    var phases = try #require(document["phases"] as? [[String: Any]])
    for index in phases.indices {
        var stats = try #require(phases[index]["bToA"] as? [String: Any])
        stats["outputRate"] = 44100
        phases[index]["bToA"] = stats
    }
    document["phases"] = phases
    try outputControlSave(outputControlLastDecode(document), store: store)
    _ = try ReportRenderer.json(directory: store.directory)
}
