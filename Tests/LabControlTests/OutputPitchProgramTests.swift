import ConversationCore
import Testing

@Test func outputControlPitchCueMapping() {
    func expectCue(
        _ cue: ToneCue, left: VoiceTone?, right: VoiceTone?,
        direction: VoiceDirection, answer: VoiceAnswer?
    ) {
        #expect(cue.left == left)
        #expect(cue.right == right)
        #expect(cue.direction == direction)
        #expect(cue.expectedAnswer == answer)
    }
    #expect(VoiceTone.low.rawValue == 520)
    #expect(VoiceTone.high.rawValue == 1180)
    #expect(ToneCue.references == [.referenceLow, .referenceHigh])
    expectCue(.referenceLow, left: .low, right: .low, direction: .both, answer: nil)
    expectCue(.referenceHigh, left: .high, right: .high, direction: .both, answer: nil)
    expectCue(.leftLow, left: .low, right: nil, direction: .bToA, answer: .low)
    expectCue(.leftHigh, left: .high, right: nil, direction: .bToA, answer: .high)
    expectCue(.rightLow, left: nil, right: .low, direction: .aToB, answer: .low)
    expectCue(.rightHigh, left: nil, right: .high, direction: .aToB, answer: .high)
    expectCue(.lowLeftHighRight, left: .low, right: .high, direction: .both, answer: .both)
    expectCue(.highLeftLowRight, left: .high, right: .low, direction: .both, answer: .both)
    expectCue(.silent, left: nil, right: nil, direction: .silent, answer: .neither)
}

@Test func outputControlPitchDeckAndDirectionAlignment() throws {
    let cues: [ToneCue] = [
        .leftLow, .leftHigh, .rightLow, .rightHigh,
        .lowLeftHighRight, .highLeftLowRight
    ]
    #expect(ToneCue.deck.count == 16)
    for cue in cues { #expect(ToneCue.deck.filter { $0 == cue }.count == 2) }
    #expect(ToneCue.deck.filter { $0 == .silent }.count == 4)
    #expect(ToneCue.acceptsPrefix([]))
    #expect(ToneCue.acceptsPrefix(ToneCue.deck))
    #expect(!ToneCue.acceptsPrefix(ToneCue.deck + [.silent]))
    #expect(!ToneCue.acceptsPrefix([.referenceLow]))
    #expect(!ToneCue.acceptsPrefix([.leftLow, .leftLow, .leftLow]))
    let directions: [VoiceDirection] = [
        .silent, .both, .aToB, .bToA, .both, .silent, .bToA, .aToB,
        .aToB, .bToA, .silent, .both, .bToA, .aToB, .both, .silent
    ]
    let shuffled = try ToneCue.shuffled(for: directions)
    #expect(shuffled.map(\.direction) == directions)
    #expect(ToneCue.acceptsPrefix(shuffled))
    #expect(throws: SoloProgram.Problem.self) { try ToneCue.shuffled(for: []) }
    #expect(throws: SoloProgram.Problem.self) {
        try ToneCue.shuffled(for: Array(repeating: .both, count: 16))
    }
}

@Test func outputControlPitchAnswersDoNotEnterSoloProgram() throws {
    let directions: [VoiceDirection] = [.aToB, .bToA, .both, .silent]
    var program = try SoloProgram(order: directions)
    #expect(throws: SoloProgram.Problem.self) { try program.record(.low) }
    #expect(throws: SoloProgram.Problem.self) { try program.record(.high) }
    #expect(program.rounds.isEmpty)
    #expect(program.current == .aToB)
    let rounds: [SoloRound] = [
        .init(direction: .aToB, answer: .low), .init(direction: .bToA, answer: .left),
        .init(direction: .both, answer: .both), .init(direction: .silent, answer: .neither)
    ]
    #expect(!rounds[0].matches)
    #expect(throws: SoloProgram.Problem.self) { try SoloProgram.validate(rounds) }
}
