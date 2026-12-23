import ConversationCore
import CryptoKit
import Foundation
import Testing

@testable import LabControl

func t50AcousticMeasurement(_ program: AcousticProgram) throws -> VoiceMeasurement {
    let preflight = try #require(outputControlMeasurement(.bAddOutputA).outputPreflight)
    let directions: [VoiceDirection] = [.silent, program.direction, program.direction]
    let phases = zip(voicePhases(directions), AcousticProgram.Block.allCases).map { phase, block in
        VoicePhase(
            direction: phase.direction, seconds: program.seconds(block), aToB: phase.aToB, bToA: phase.bToA,
            acousticBlock: block, delayFrames: block == .shifted ? 4800 : 0)
    }
    return VoiceMeasurement(preflight: nil, phases: phases, rounds: [], issue: nil, outputPreflight: preflight)
}

@Test func t50AcousticEvidenceAcceptsOnlyCompleteCanonicalTransport() throws {
    for direction in ["ab", "ba"] {
        for series in ["pilot", "measure"] {
            let program = try #require(AcousticProgram(direction: direction, series: series))
            let measurement = try t50AcousticMeasurement(program)
            #expect(VoiceEvidence.supports(program.command))
            #expect(VoiceEvidence.validDuration(program.duration, command: program.command))
            #expect(measurement.outcome(command: program.command) == .passed)
            try VoiceEvidence.validate(measurement, command: program.command, duration: program.duration)
            try VoiceEvidence.validate(
                measurement, command: program.command, duration: program.duration, fresh: true)
        }
    }
    #expect(!VoiceEvidence.supports("bridge-acoustic-ab-pilot-extra"))
}

@Test func t50AcousticEvidenceRejectsForgedAndPartialPhases() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "pilot"))
    let valid = try t50AcousticMeasurement(program)
    var wrong = valid.phases
    wrong[2].delayFrames = 0
    var reordered = valid.phases
    reordered.swapAt(0, 1)
    let variants = [wrong, reordered, Array(valid.phases.dropLast())]
    for phases in variants {
        let measurement = VoiceMeasurement(
            preflight: nil, phases: phases, rounds: [], issue: nil, outputPreflight: valid.outputPreflight)
        #expect(measurement.outcome(command: program.command) == .failed)
        #expect(throws: (any Error).self) {
            try VoiceEvidence.validate(measurement, command: program.command, duration: program.duration)
        }
    }
    let proof = try #require(valid.outputPreflight)
    let synthetic = OutputPreflight(
        synthetic: true, starts: proof.starts, issue: nil, recovered: true, inputStages: proof.inputStages)
    let fabricated = VoiceMeasurement(
        preflight: nil, phases: valid.phases, rounds: [], issue: nil, outputPreflight: synthetic)
    #expect(fabricated.outcome(command: program.command) == .failed)
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(fabricated, command: program.command, duration: program.duration, fresh: true)
    }
    let interrupted = VoiceMeasurement(
        preflight: nil, phases: Array(valid.phases.prefix(2)), rounds: [],
        issue: .transport, outputPreflight: proof)
    try VoiceEvidence.validate(interrupted, command: program.command, duration: program.duration)
    #expect(interrupted.outcome(command: program.command) == .failed)
    let legacy = VoiceMeasurement(
        preflight: try voicePreflight(.ab), phases: [], rounds: [], issue: .preflight)
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(legacy, command: program.command, duration: program.duration, fresh: true)
    }
    #expect(throws: (any Error).self) {
        try VoiceEvidence.validate(valid, command: "bridge", duration: 5)
    }
}

@Test func t50AcousticUnderflowCannotPassButInterruptedEvidenceRemainsReadable() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "pilot"))
    let valid = try t50AcousticMeasurement(program)
    let phase = valid.phases[0]
    let source = phase.aToB
    let gap = VoiceStats(
        inputRate: source.inputRate, outputRate: source.outputRate, correctionPPM: source.correctionPPM,
        peak: source.peak, acceptedFrames: source.acceptedFrames, renderedFrames: source.renderedFrames,
        nonzeroFrames: source.nonzeroFrames, underflows: 1, overflows: source.overflows,
        droppedFrames: source.droppedFrames, discontinuities: source.discontinuities,
        queuedFrames: source.queuedFrames, highWaterFrames: source.highWaterFrames,
        capacityFrames: source.capacityFrames, invalidated: source.invalidated)
    let interruptedPhase = VoicePhase(
        direction: phase.direction, seconds: phase.seconds, aToB: gap, bToA: phase.bToA,
        acousticBlock: phase.acousticBlock, delayFrames: phase.delayFrames)
    let complete = VoiceMeasurement(
        preflight: nil, phases: [interruptedPhase] + valid.phases.dropFirst(), rounds: [],
        issue: nil, outputPreflight: valid.outputPreflight)
    #expect(complete.outcome(command: program.command) == .failed)
    let interrupted = VoiceMeasurement(
        preflight: nil, phases: [interruptedPhase], rounds: [], issue: .transport,
        outputPreflight: valid.outputPreflight)
    try VoiceEvidence.validate(interrupted, command: program.command, duration: program.duration, fresh: true)
    #expect(interrupted.outcome(command: program.command) == .failed)
}

@Test func t50AcousticStoreRejectsResumeBeforeCreatingDirectory() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    #expect(throws: (any Error).self) {
        try RunStore.create(
            directory: directory, command: "bridge-acoustic-ab-pilot", selectionJSON: voiceSelection,
            inventory: nil, build: Data(), durationSeconds: 36, resumingFrom: parent)
    }
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@Test func t50AcousticStoreRejectsHandcraftedResume() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try RunStore.create(
        directory: directory, command: "bridge-acoustic-ab-pilot", selectionJSON: voiceSelection,
        inventory: nil, build: Data(), durationSeconds: 36)
    defer { try? FileManager.default.removeItem(at: directory) }
    let requestURL = directory.appendingPathComponent("request.json")
    let manifestURL = directory.appendingPathComponent("manifest.json")
    var request = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: requestURL)) as? [String: Any])
    request["resumedFrom"] = ["runID": UUID().uuidString, "requestHash": String(repeating: "a", count: 64)]
    let requestData = try JSONSerialization.data(withJSONObject: request)
    let hash = SHA256.hash(data: requestData).map { String(format: "%02x", $0) }.joined()
    var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
    manifest["requestHash"] = hash
    try requestData.write(to: requestURL)
    try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
    #expect(throws: (any Error).self) {
        try RunStore.open(
            directory: directory, runID: store.request.runID, token: store.request.token,
            requestHash: hash, configHash: store.request.configHash, buildHash: store.request.buildHash)
    }
}
