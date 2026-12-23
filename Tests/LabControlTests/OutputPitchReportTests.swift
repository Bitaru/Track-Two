import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func pitchMeasurement(
    cues: [ToneCue] = ToneCue.references + ToneCue.deck,
    answers: [VoiceAnswer]? = nil, issue: VoiceIssue? = nil
) throws -> OutputMeasurement {
    let preflight = try outputControlMeasurement(.bAddOutputA).outputPreflight
    var phases = voicePhases(cues.map(\.direction))
    for index in phases.indices { phases[index].toneCue = cues[index] }
    let blind = cues.dropFirst(min(cues.count, 2))
    let responses = answers ?? blind.compactMap(\.expectedAnswer)
    let rounds = zip(blind, responses).map { SoloRound(direction: $0.0.direction, answer: $0.1) }
    return .init(
        mode: .pitchPairs, microphonePreflight: nil, outputPreflight: preflight,
        phases: phases, rounds: rounds, issue: issue)
}

@Test func outputControlPitchRejectsLegacyPitchData() throws {
    let store = try outputControlStore(.bAddOutputA, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try outputControlMeasurement(.bAddOutputA)
    let data = try JSONEncoder().encode(valid)
    let original = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    var document = original
    var phases = try #require(document["phases"] as? [[String: Any]])
    phases[0]["toneCue"] = "rightLow"
    document["phases"] = phases
    let withCue = try JSONDecoder().decode(
        OutputMeasurement.self, from: JSONSerialization.data(withJSONObject: document))
    #expect(throws: (any Error).self) { try outputControlSave(withCue, store: store) }
    document = original
    var rounds = try #require(document["rounds"] as? [[String: Any]])
    rounds[0]["answer"] = "low"
    document["rounds"] = rounds
    let withAnswer = try JSONDecoder().decode(
        OutputMeasurement.self, from: JSONSerialization.data(withJSONObject: document))
    #expect(throws: (any Error).self) { try outputControlSave(withAnswer, store: store) }
}

@Test func outputControlPitchSaveAndReplay() throws {
    let store = try outputControlStore(.pitchPairs, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let measurement = try pitchMeasurement()
    try outputControlSave(measurement, store: store)
    let data = try ReportRenderer.json(directory: store.directory)
    let document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let evidence = try #require(document["outputControl"] as? [String: Any])
    let trials = try #require(evidence["trials"] as? [[String: Any]])
    #expect(trials.count == 16)
    #expect(trials[0]["targetEar"] as? String == "left")
    #expect(trials[0]["leftHz"] as? Int == 520)
    #expect(trials[0]["rightHz"] == nil)
    #expect(trials[0]["targetPitch"] as? String == "low")
    #expect(trials[8]["leftHz"] as? Int == 520)
    #expect(trials[8]["rightHz"] as? Int == 1180)
    #expect(trials[12]["targetPitch"] as? String == "neither")
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("Example 1: low"))
    #expect(markdown.contains("Example 2: high"))
    #expect(markdown.contains("Trial 1: target left"))
    #expect(markdown.contains("Pitch score: 16 / 16"))
}

@Test func outputControlPitchPartialAndFailedAnswers() throws {
    let cues = Array((ToneCue.references + ToneCue.deck).prefix(4))
    for (answers, issue, outcome) in [
        ([VoiceAnswer.low], VoiceIssue.responseTimeout, RunOutcome.pending),
        ([VoiceAnswer.high], VoiceIssue.responseTimeout, RunOutcome.failed),
        ([], VoiceIssue.transport, RunOutcome.failed)
    ] {
        let store = try outputControlStore(.pitchPairs, outcome: outcome)
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let selected = issue == .transport ? Array(cues.prefix(1)) : cues
        let measurement = try pitchMeasurement(cues: selected, answers: answers, issue: issue)
        try outputControlSave(measurement, store: store)
        let markdown = try ReportRenderer.markdown(directory: store.directory)
        #expect(markdown.contains("Example 1: low"))
        #expect(markdown.contains("Example 2: high") == (issue != .transport))
        #expect(markdown.contains("Response: no answer") == (issue == .responseTimeout))
        _ = try ReportRenderer.json(directory: store.directory)
    }
}

@Test func outputControlPitchWrongCompletedAnswerAndTamperedTrial() throws {
    let store = try outputControlStore(.pitchPairs, outcome: .failed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var answers = ToneCue.deck.compactMap(\.expectedAnswer)
    answers[0] = .high
    let measurement = try pitchMeasurement(answers: answers)
    try outputControlSave(measurement, store: store)
    let markdown = try ReportRenderer.markdown(directory: store.directory)
    #expect(markdown.contains("Pitch score: 15 / 16"))
    let file = store.directory.appendingPathComponent("output-control.json")
    var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    var trials = try #require(document["trials"] as? [[String: Any]])
    trials[0]["matches"] = true
    document["trials"] = trials
    try JSONSerialization.data(withJSONObject: document).write(to: file)
    #expect(throws: (any Error).self) { try ReportRenderer.json(directory: store.directory) }
}

@Test func outputControlPitchRejectsMalformedEvidence() throws {
    let store = try outputControlStore(.pitchPairs, outcome: .passed)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let valid = try pitchMeasurement()
    let data = try JSONEncoder().encode(valid)
    let original = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let originalPhases = try #require(original["phases"] as? [[String: Any]])
    let originalRounds = try #require(original["rounds"] as? [[String: Any]])
    var variants: [[String: Any]] = []
    var phases = originalPhases
    phases[0]["toneCue"] = "referenceHigh"
    var changed = original
    changed["phases"] = phases
    variants.append(changed)
    phases = originalPhases
    phases[2]["direction"] = "aToB"
    changed["phases"] = phases
    variants.append(changed)
    phases = originalPhases
    phases[2].removeValue(forKey: "toneCue")
    changed["phases"] = phases
    variants.append(changed)
    phases = originalPhases
    phases[4]["toneCue"] = "leftLow"
    changed["phases"] = phases
    variants.append(changed)
    changed = original
    var rounds = originalRounds
    rounds[0]["answer"] = "left"
    changed["rounds"] = rounds
    variants.append(changed)
    changed["rounds"] = Array(originalRounds.dropFirst())
    variants.append(changed)
    changed = original
    changed["issue"] = "responseTimeout"
    variants.append(changed)
    changed["phases"] = Array(originalPhases.prefix(1))
    changed["rounds"] = []
    variants.append(changed)
    for variant in variants {
        let malformed = try JSONDecoder().decode(
            OutputMeasurement.self, from: JSONSerialization.data(withJSONObject: variant))
        #expect(throws: (any Error).self) { try outputControlSave(malformed, store: store) }
        let evidence = OutputEvidence(
            runID: store.request.runID, requestHash: store.manifest.requestHash,
            measurement: malformed)
        let encoded = try JSONEncoder().encode(evidence)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(OutputEvidence.self, from: encoded) }
    }
}
