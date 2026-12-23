import Foundation
import Testing

@testable import LabControl

private func t40MicEvidencePreflight(
    stage: InputFailure.Stage, reason: InputFailure.Reason,
    role: InputFailure.Role, aInput: InputFailure.Counts? = nil, bInput: InputFailure.Counts = .init()
) throws -> OutputPreflight {
    let routes = try #require(voicePreflight(.ba).transitions.last?.routes)
    let first = OutputStart(destinationA: false, routes: routes, seconds: 3, frames: 100, callbacks: 2)
    let firstStage = OutputInputStage(
        withA: false, routes: routes, seconds: 3, bFrames: 100, bNonzeroSamples: 50,
        aFrames: nil, aNonzeroSamples: nil, outputFrames: 100, outputCallbacks: 2)
    let secondStage = OutputInputStage(
        withA: true, routes: routes, seconds: 10, bFrames: 100, bNonzeroSamples: 50,
        aFrames: 100, aNonzeroSamples: 50, outputFrames: 100, outputCallbacks: 2)
    let stages: [OutputInputStage] =
        switch stage {
        case .inputB, .outputB: []
        case .inputA: [firstStage]
        case .outputA: [firstStage, secondStage]
        }
    return .init(
        synthetic: false, starts: stages.isEmpty ? [] : [first],
        issue: reason == .formatChanged ? .format : .input, recovered: true,
        inputStages: stages,
        inputFailure: .init(stage: stage, role: role, reason: reason, aInput: aInput, bInput: bInput))
}

private func t40ExpectAccepted(
    _ mode: OutputMode, stage: InputFailure.Stage, reason: InputFailure.Reason,
    role: InputFailure.Role, aInput: InputFailure.Counts? = nil, bInput: InputFailure.Counts = .init()
) throws {
    let preflight = try t40MicEvidencePreflight(
        stage: stage, reason: reason, role: role, aInput: aInput, bInput: bInput)
    #expect(try !preflight.validate(mode: mode, issue: .preflight).ready)
}

@Test func t40MicEvidenceAcceptsObservedFailures() throws {
    let signal = InputFailure.Counts(sampleBuffers: 2, frames: 100, nonzeroSamples: 30)
    let silent = InputFailure.Counts(sampleBuffers: 2, frames: 100, nonzeroSamples: 0)
    try t40ExpectAccepted(.bDuplex, stage: .inputB, reason: .prepare, role: .bInput)
    try t40ExpectAccepted(.bDuplex, stage: .inputB, reason: .noProgress, role: .bInput, bInput: signal)
    try t40ExpectAccepted(.bDuplex, stage: .outputB, reason: .noSignal, role: .bInput, bInput: silent)
    try t40ExpectAccepted(.bAddMicA, stage: .inputA, reason: .start, role: .aInput, aInput: .init(), bInput: signal)
    try t40ExpectAccepted(.bAddMicA, stage: .inputA, reason: .noSignal, role: .aInput, aInput: silent, bInput: signal)
    try t40ExpectAccepted(
        .bAddOutputA, stage: .outputA, reason: .noSignal, role: .both, aInput: silent, bInput: silent)
    try t40ExpectAccepted(
        .pitchPairs, stage: .outputA, reason: .formatChanged, role: .bInput, aInput: signal, bInput: signal)
    try t40ExpectAccepted(
        .bAddOutputA, stage: .outputA, reason: .read, role: .aInput, aInput: signal, bInput: signal)
}

private func t40ExpectForgedFailureRejected(
    _ base: OutputPreflight, change: (inout InputFailure) -> Void
) throws {
    var failure = try #require(base.inputFailure)
    change(&failure)
    var preflight = base
    preflight.inputFailure = failure
    #expect(throws: (any Error).self) { try preflight.validate(mode: .bAddOutputA, issue: .preflight) }
}

private func t40ForgedFailureBase() throws -> OutputPreflight {
    let signal = InputFailure.Counts(sampleBuffers: 1, frames: 10, nonzeroSamples: 5)
    let silent = InputFailure.Counts(sampleBuffers: 1, frames: 10, nonzeroSamples: 0)
    return try t40MicEvidencePreflight(
        stage: .inputA, reason: .noSignal, role: .aInput, aInput: silent, bInput: signal)
}

@Test func t40MicEvidenceRejectsForgedIdentityAndCounters() throws {
    let base = try t40ForgedFailureBase()
    try t40ExpectForgedFailureRejected(base) { $0.stage = .outputA }
    try t40ExpectForgedFailureRejected(base) { $0.role = .bInput }
    try t40ExpectForgedFailureRejected(base) { $0.aInput = nil }
    try t40ExpectForgedFailureRejected(base) { $0.bInput.nonzeroSamples = 11 }
    try t40ExpectForgedFailureRejected(base) { $0.bInput.sampleBuffers = 0 }
    try t40ExpectForgedFailureRejected(base) { $0.reason = .formatChanged }
    #expect(throws: (any Error).self) { try base.validate(mode: .bDuplex, issue: .preflight) }
    let wrongIssue = OutputPreflight(
        synthetic: false, starts: base.starts, issue: .format, recovered: true,
        inputStages: base.inputStages, inputFailure: base.inputFailure)
    #expect(throws: (any Error).self) { try wrongIssue.validate(mode: .bAddOutputA, issue: .preflight) }
    let noMics = OutputPreflight(
        synthetic: false, starts: [], issue: .input, recovered: true,
        inputFailure: .init(stage: .inputB, role: .bInput, reason: .read, aInput: nil, bInput: .init()))
    #expect(throws: (any Error).self) { try noMics.validate(mode: .bOnly, issue: .preflight) }
}

@Test func t40MicEvidenceRejectsForgedReasons() throws {
    let base = try t40ForgedFailureBase()
    let signal = InputFailure.Counts(sampleBuffers: 1, frames: 10, nonzeroSamples: 5)
    let silent = InputFailure.Counts(sampleBuffers: 1, frames: 10, nonzeroSamples: 0)
    try t40ExpectForgedFailureRejected(base) { $0.reason = .prepare }
    try t40ExpectForgedFailureRejected(base) { $0.aInput = signal }
    try t40ExpectForgedFailureRejected(base) { $0.aInput = .init() }
    let nonSilentReasons: [InputFailure.Reason] = [
        .prepare, .start, .read, .invalidCounters, .formatChanged, .noProgress
    ]
    for reason in nonSilentReasons {
        try t40ExpectForgedFailureRejected(base) {
            $0.reason = reason
            $0.role = .both
        }
    }
    try t40ExpectForgedFailureRejected(base) {
        $0.reason = .prepare
        $0.aInput = .init()
    }
    try t40ExpectForgedFailureRejected(base) { $0.reason = .start }
    let early = try t40MicEvidencePreflight(stage: .inputB, reason: .noSignal, role: .bInput, bInput: silent)
    #expect(try !early.validate(mode: .bAddOutputA, issue: .preflight).ready)
    try t40ExpectForgedFailureRejected(early) { $0.bInput = .init() }
    try t40ExpectForgedFailureRejected(early) { $0.bInput = signal }
    try t40ExpectForgedFailureRejected(early) { $0.aInput = silent }
}

@Test func t40FormatEvidenceRoundTripsAndClassifies() throws {
    let descriptions: [(CaptureFormatIssue, String)] = [
        (.changed, "changed its input format"),
        (.unsupportedLayout, "used an unsupported audio layout"),
        (.malformedBuffer, "provided malformed audio data"),
        (.nonFiniteSample, "provided a non-finite audio sample"),
        (.missingDescription, "provided no audio format description"),
        (.bufferSizing, "could not determine the audio buffer size"),
        (.bufferRead, "could not read the audio buffer"),
        (.capture, "could not capture audio"),
        (.noFormat, "provided no audio format"),
        (.unstable, "did not reach a stable input format during startup")
    ]
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    for (issue, description) in descriptions {
        var preflight = try t40MicEvidencePreflight(stage: .inputB, reason: .formatChanged, role: .bInput)
        preflight.inputFailure?.formatIssue = issue
        let decoded = try decoder.decode(OutputPreflight.self, from: encoder.encode(preflight))
        #expect(decoded.inputFailure?.formatIssue == issue)
        #expect(decoded.inputFailure?.diagnostic.contains(description) == true)
        #expect(try !decoded.validate(mode: .bAddOutputA, issue: .preflight).ready)
    }
    let legacy = try t40MicEvidencePreflight(stage: .inputB, reason: .formatChanged, role: .bInput)
    let data = try encoder.encode(legacy)
    let decoded = try decoder.decode(OutputPreflight.self, from: data)
    #expect(decoded.inputFailure?.formatIssue == nil)
    #expect(decoded.inputFailure?.diagnostic.contains("had an unsupported or changed input format") == true)
    #expect(try !decoded.validate(mode: .bAddOutputA, issue: .preflight).ready)
}

@Test func t40FormatEvidenceRejectsForgedIssues() throws {
    let base = try t40ForgedFailureBase()
    try t40ExpectForgedFailureRejected(base) { $0.formatIssue = .changed }
    let signal = InputFailure.Counts(sampleBuffers: 1, frames: 10, nonzeroSamples: 5)
    var startup = try t40MicEvidencePreflight(
        stage: .inputA, reason: .formatChanged, role: .aInput, aInput: signal, bInput: signal)
    startup.inputFailure?.formatIssue = .unstable
    #expect(try !startup.validate(mode: .bAddOutputA, issue: .preflight).ready)
    try t40ExpectForgedFailureRejected(startup) { $0.role = .bInput }
    var output = try t40MicEvidencePreflight(
        stage: .outputA, reason: .formatChanged, role: .aInput, aInput: signal, bInput: signal)
    output.inputFailure?.formatIssue = .unstable
    #expect(throws: (any Error).self) { try output.validate(mode: .bAddOutputA, issue: .preflight) }

    let encoded = try JSONEncoder().encode(startup)
    var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    var failure = try #require(object["inputFailure"] as? [String: Any])
    failure["formatIssue"] = "unknown"
    object["inputFailure"] = failure
    let invalid = try JSONSerialization.data(withJSONObject: object)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(OutputPreflight.self, from: invalid) }
}

@Test func t40MicEvidenceClassifiesSilence() {
    let signal = InputFailure.Counts(sampleBuffers: 1, frames: 10, nonzeroSamples: 5)
    let silent = InputFailure.Counts(sampleBuffers: 1, frames: 10, nonzeroSamples: 0)
    let empty = InputFailure.Counts()
    #expect(InputFailure.silentRole(aInput: nil, bInput: silent) == .bInput)
    #expect(InputFailure.silentRole(aInput: silent, bInput: signal) == .aInput)
    #expect(InputFailure.silentRole(aInput: signal, bInput: silent) == .bInput)
    #expect(InputFailure.silentRole(aInput: silent, bInput: silent) == .both)
    #expect(InputFailure.silentRole(aInput: signal, bInput: signal) == nil)
    #expect(InputFailure.silentRole(aInput: empty, bInput: silent) == nil)
    #expect(InputFailure.silentRole(aInput: silent, bInput: empty) == nil)
}

@Test func t40MicEvidenceDecodesOldPayload() throws {
    var preflight = try t40MicEvidencePreflight(stage: .inputB, reason: .read, role: .bInput)
    preflight.inputFailure = nil
    let data = try JSONEncoder().encode(preflight)
    let decoded = try JSONDecoder().decode(OutputPreflight.self, from: data)
    #expect(decoded.inputFailure == nil)
    #expect(try !decoded.validate(mode: .bAddOutputA, issue: .preflight).ready)
}

@Test func t40MicEvidenceRejectsMalformedPersistedObservations() throws {
    let base = try t40ForgedFailureBase()
    let encoded = try JSONEncoder().encode(base)
    let decoder = JSONDecoder()
    let good = try decoder.decode(OutputPreflight.self, from: encoded)
    #expect(try !good.validate(mode: .bAddOutputA, issue: .preflight).ready)

    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let originalFailure = try #require(object["inputFailure"] as? [String: Any])

    func persisted(_ change: (inout [String: Any]) -> Void) throws -> Data {
        var failure = originalFailure
        change(&failure)
        var observation = object
        observation["inputFailure"] = failure
        return try JSONSerialization.data(withJSONObject: observation)
    }

    for role in ["both", "bInput"] {
        let data = try persisted { $0["role"] = role }
        let decoded = try decoder.decode(OutputPreflight.self, from: data)
        #expect(throws: RunContractError.invalidIdentity) {
            _ = try decoded.validate(mode: .bAddOutputA, issue: .preflight)
        }
    }
    let emptyCounters = try persisted {
        $0["aInput"] = ["sampleBuffers": 0, "frames": 0, "nonzeroSamples": 0]
    }
    let decoded = try decoder.decode(OutputPreflight.self, from: emptyCounters)
    #expect(throws: RunContractError.invalidIdentity) {
        _ = try decoded.validate(mode: .bAddOutputA, issue: .preflight)
    }
    let missingB = try persisted { $0.removeValue(forKey: "bInput") }
    #expect(throws: (any Error).self) {
        try decoder.decode(OutputPreflight.self, from: missingB)
    }
}
