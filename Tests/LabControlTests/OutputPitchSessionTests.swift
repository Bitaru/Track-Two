import ConversationCore
import Testing

@testable import LabControl

private struct PitchSamples {
    var left: [Float] = []
    var right: [Float] = []
}

private final class PitchSessionPrompts: VoicePrompts {
    var cues: [VoiceCue] = []
    var samples = [PitchSamples](repeating: PitchSamples(), count: 18)
    var answerSamples = [PitchSamples](repeating: PitchSamples(), count: 16)
    private var responseCalls = 0

    func ready() -> Bool { false }
    func cancelled() -> Bool { false }
    func close() {}

    func show(_ cue: VoiceCue) throws {
        cues.append(cue)
        responseCalls = 0
    }

    func capture(destinationA: Bool, output: [Float]) {
        guard let cue = cues.last else { return }
        switch cue {
        case .reference(let tone):
            append(output, destinationA: destinationA, to: &samples[tone == .low ? 0 : 1])
        case .listen(let index):
            append(output, destinationA: destinationA, to: &samples[index + 1])
        case .answer(let index):
            append(output, destinationA: destinationA, to: &answerSamples[index - 1])
        default: break
        }
    }

    func response() -> VoiceAnswer? {
        guard let cue = cues.last, case .answer(let index) = cue else { return nil }
        responseCalls += 1
        guard responseCalls > 1 else { return nil }
        let observation = samples[index + 1]
        let left = pitch(observation.left)
        let right = pitch(observation.right)
        if left == .low && right == .high || left == .high && right == .low { return .both }
        if left == .low || right == .low { return .low }
        if left == .high || right == .high { return .high }
        return .neither
    }
}

private func append(_ output: [Float], destinationA: Bool, to samples: inout PitchSamples) {
    if destinationA { samples.left.append(contentsOf: output) } else { samples.right.append(contentsOf: output) }
}

private func pitch(_ samples: [Float]) -> VoiceTone? {
    guard let first = samples.firstIndex(where: { abs($0) > 0.005 }),
        let last = samples.lastIndex(where: { abs($0) > 0.005 }), last > first
    else { return nil }
    var crossings = 0
    for index in (first + 1)...last {
        if samples[index - 1] <= 0 && samples[index] > 0 { crossings += 1 }
    }
    let frequency = Double(crossings) * 24_000 / Double(last - first)
    if abs(frequency - 520) < 15 { return .low }
    if abs(frequency - 1180) < 15 { return .high }
    return nil
}

private func expectPitchSamples(_ samples: PitchSamples, cue: ToneCue) {
    #expect(!samples.left.isEmpty && !samples.right.isEmpty)
    #expect(pitch(samples.left) == cue.left)
    #expect(pitch(samples.right) == cue.right)
    if cue.left == nil { #expect(samples.left.allSatisfy { $0 == 0 }) }
    if cue.right == nil { #expect(samples.right.allSatisfy { $0 == 0 }) }
    if cue.direction == .both {
        #expect(zip(samples.left, samples.right).contains { abs($0.0) > 0.005 && abs($0.1) > 0.005 })
    }
}

@Test func outputControlPitchSessionRendersAndAnswersEveryRound() throws {
    let prompts = PitchSessionPrompts()
    let transport = VoiceTestTransport()
    transport.captureOutput = { destinationA, output in
        prompts.capture(destinationA: destinationA, output: output)
    }
    let session = VoiceSession(prompts: prompts, cancelled: { false })
    let mode = OutputMode.pitchPairs
    try session.run(transport: transport, command: mode.command, duration: 180, targets: mode.targets)

    #expect(transport.patch != nil && !transport.microphones)
    #expect(session.issue == nil)
    #expect(session.phases.count == 18 && session.rounds.count == 16)
    #expect(Array(prompts.cues.prefix(2)) == [.reference(.low), .reference(.high)])
    #expect(prompts.cues.count == 34)
    guard session.phases.count == 18, session.rounds.count == 16 else { return }
    #expect(session.phases.prefix(2).map(\.toneCue) == [.referenceLow, .referenceHigh])
    for index in 0..<18 {
        guard let cue = session.phases[index].toneCue else {
            Issue.record("Missing pitch cue")
            continue
        }
        expectPitchSamples(prompts.samples[index], cue: cue)
        #expect(session.phases[index].direction == cue.direction)
        if index >= 2 {
            let round = session.rounds[index - 2]
            #expect(prompts.cues[2 + (index - 2) * 2] == .listen(index - 1))
            #expect(prompts.cues[3 + (index - 2) * 2] == .answer(index - 1))
            #expect(round.direction == cue.direction && round.answer == cue.expectedAnswer)
        }
    }
    let blind = session.phases.dropFirst(2).compactMap(\.toneCue)
    #expect(ToneCue.acceptsPrefix(blind) && blind.count == 16)
    #expect(blind.filter { $0 == .lowLeftHighRight }.count == 2)
    #expect(blind.filter { $0 == .highLeftLowRight }.count == 2)
    for answer in prompts.answerSamples {
        #expect(!answer.left.isEmpty && !answer.right.isEmpty)
        #expect(answer.left.allSatisfy { $0 == 0 } && answer.right.allSatisfy { $0 == 0 })
    }
}

@Test func outputControlPitchRejectsInvalidRequestsBeforeActivation() {
    let mode = OutputMode.pitchPairs
    for (duration, targets) in [
        (60.0, mode.targets), (180.0, Array(mode.targets.dropLast())),
        (180.0, Array(repeating: VoiceDirection.both, count: 16))
    ] {
        let transport = VoiceTestTransport()
        let session = VoiceSession(prompts: PitchSessionPrompts(), cancelled: { false })
        #expect(throws: SoloProgram.Problem.self) {
            try session.run(transport: transport, command: mode.command, duration: duration, targets: targets)
        }
        #expect(transport.patch == nil)
    }
}
