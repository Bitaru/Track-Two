import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func voiceBlindAnswersFollowDestination() {
    for direction in VoiceDirection.allCases {
        for answer in [VoiceAnswer.left, .right, .both, .neither] {
            let expected: VoiceAnswer =
                switch direction {
                case .aToB: .right
                case .bToA: .left
                case .both: .both
                case .silent: .neither
                }
            #expect(SoloRound(direction: direction, answer: answer).matches == (answer == expected))
        }
    }
    #expect(VoiceDirection.aToB.sendsA && !VoiceDirection.aToB.sendsB)
    #expect(!VoiceDirection.bToA.sendsA && VoiceDirection.bToA.sendsB)
    #expect(VoiceDirection.both.sendsA && VoiceDirection.both.sendsB)
    #expect(!VoiceDirection.silent.sendsA && !VoiceDirection.silent.sendsB)
}

@Test func voiceSoloProgramRequiresCompleteUniqueTargets() throws {
    #expect(throws: SoloProgram.Problem.self) { try SoloProgram(order: [.aToB, .aToB, .both, .silent]) }
    #expect(throws: SoloProgram.Problem.self) { try SoloProgram(order: [.aToB, .bToA, .both]) }
    var program = try SoloProgram(order: [.both, .silent, .bToA, .aToB])
    #expect(program.current == .both)
    try program.record(.both)
    #expect(program.current == .silent)
    #expect(throws: SoloProgram.Problem.self) { try SoloProgram.validate(program.rounds) }
    try program.record(.neither)
    try program.record(.left)
    #expect(program.current == .aToB)
    #expect(throws: SoloProgram.Problem.self) { try SoloProgram.validate(program.rounds) }
    try program.record(.right)
    #expect(program.current == nil)
    #expect(try SoloProgram.validate(program.rounds))
    #expect(throws: SoloProgram.Problem.self) { try program.record(.neither) }
    var wrong = program.rounds
    wrong[1].answer = .left
    #expect(try !SoloProgram.validate(wrong))
    wrong[1].direction = .both
    #expect(throws: SoloProgram.Problem.self) { try SoloProgram.validate(wrong) }
}

@Test func voiceBridgeScheduleHasBoundedPhases() throws {
    for duration in [1.0, 300.0] {
        let program = try VoiceProgram(seconds: duration)
        #expect(program.direction(at: -0.01) == nil)
        #expect(program.direction(at: .nan) == nil)
        #expect(program.direction(at: .infinity) == nil)
        #expect(program.direction(at: 0) == .aToB)
        #expect(program.direction(at: 1.999) == .aToB)
        #expect(program.direction(at: 2) == .bToA)
        #expect(program.direction(at: 3.999) == .bToA)
        #expect(program.direction(at: 4) == .both)
        #expect(program.direction(at: 4 + duration - 0.001) == .both)
        #expect(program.direction(at: 4 + duration) == nil)
    }
    for duration in [0.0, 301.0, 1.5, .nan, .infinity, -.infinity] {
        #expect(throws: VoiceProgram.Problem.self) { try VoiceProgram(seconds: duration) }
    }
}

private func voiceSamples(
    sourceA: Bool, cue: Bool, count: Int, startFrame: Int = 0,
    rate: Double = 8_000, tone: VoiceTone? = nil
) -> [Float] {
    var samples = [Float](repeating: 0, count: count)
    samples.withUnsafeMutableBufferPointer {
        VirtualSpeaker.fill($0, startFrame: startFrame, rate: rate, sourceA: sourceA, cue: cue, tone: tone)
    }
    return samples
}

@Test func outputControlPitchCuesAreBoundedAndBlockIndependent() {
    for rate in [8_000.0, 16_000.0, 24_000.0, 48_000.0] {
        let count = Int(rate)
        let start = Int(rate * 0.1)
        let end = Int(rate * 0.42)
        let split = Int(rate * 0.23) + 1
        for (tone, expectedHz) in [(VoiceTone.low, 520.0), (.high, 1_180.0)] {
            let whole = voiceSamples(sourceA: true, cue: true, count: count, rate: rate, tone: tone)
            let otherSource = voiceSamples(sourceA: false, cue: true, count: count, rate: rate, tone: tone)
            let first = voiceSamples(sourceA: true, cue: true, count: split, rate: rate, tone: tone)
            let second = voiceSamples(
                sourceA: true, cue: true, count: count - split, startFrame: split, rate: rate, tone: tone
            )
            #expect(whole == first + second)
            #expect(whole == otherSource)
            #expect(whole[...start].allSatisfy { $0 == 0 })
            #expect(whole[end...].allSatisfy { $0 == 0 })
            #expect(whole.allSatisfy { $0.isFinite && abs($0) <= 0.16 })
            #expect(whole.contains { abs($0) > 0.155 })

            let frequencyStart = Int(rate * 0.15)
            let frequencyEnd = Int(rate * 0.35)
            let crossings = (frequencyStart + 1..<frequencyEnd).filter {
                whole[$0 - 1] <= 0 && whole[$0] > 0
            }.count
            let measuredHz = Double(crossings) / 0.2
            #expect(abs(measuredHz - expectedHz) <= 5)
        }

        let low = voiceSamples(sourceA: true, cue: true, count: count, rate: rate, tone: .low)
        let high = voiceSamples(sourceA: false, cue: true, count: count, rate: rate, tone: .high)
        #expect(low != high)
        #expect(zip(low[start..<end], high[start..<end]).contains { abs($0.0) > 0.01 && abs($0.1) > 0.01 })
        for sourceA in [false, true] {
            let speech = voiceSamples(sourceA: sourceA, cue: false, count: count, rate: rate)
            let speechWithTone = voiceSamples(sourceA: sourceA, cue: false, count: count, rate: rate, tone: .high)
            #expect(speech == speechWithTone)
        }
    }

    for rate in [0.0, -1.0, .nan, .infinity] {
        let samples = voiceSamples(sourceA: false, cue: true, count: 16, rate: rate, tone: .high)
        #expect(samples.allSatisfy { $0 == 0 })
    }
    let negative = voiceSamples(sourceA: false, cue: true, count: 16, startFrame: -16, tone: .low)
    #expect(negative.allSatisfy { $0 == 0 })
}

@Test func voiceCueIsBoundedAndHasDistinctPulseCounts() {
    let sourceA = voiceSamples(sourceA: true, cue: true, count: 8_000)
    let sourceB = voiceSamples(sourceA: false, cue: true, count: 8_000)
    for samples in [sourceA, sourceB] {
        #expect(samples[..<800].allSatisfy { $0 == 0 })
        #expect(samples[6_400...].allSatisfy { $0 == 0 })
        #expect(samples.allSatisfy { abs($0) <= 0.16 })
        #expect(samples[800..<2_080].contains { abs($0) > 0.01 })
    }
    #expect(sourceA[3_520..<6_400].allSatisfy { $0 == 0 })
    #expect(sourceB[2_080..<3_200].allSatisfy { $0 == 0 })
    #expect(sourceB[3_200..<4_480].contains { abs($0) > 0.01 })
    #expect(abs(sourceA[801]) < 0.001)
    #expect(abs(sourceB[3_201]) < 0.001)
}

@Test func voiceSyntheticSourcesAreDistinctAndBlockIndependent() {
    for cue in [false, true] {
        for sourceA in [false, true] {
            let whole = voiceSamples(sourceA: sourceA, cue: cue, count: 8_000)
            let first = voiceSamples(sourceA: sourceA, cue: cue, count: 2_713)
            let second = voiceSamples(sourceA: sourceA, cue: cue, count: 5_287, startFrame: 2_713)
            #expect(whole == first + second)
            #expect(whole.allSatisfy { $0.isFinite && abs($0) <= 0.16 })
        }
    }
    let sourceA = voiceSamples(sourceA: true, cue: false, count: 8_000)
    let sourceB = voiceSamples(sourceA: false, cue: false, count: 8_000)
    #expect(sourceA != sourceB)
    #expect(sourceA.contains { abs($0) > 0.01 })
    #expect(sourceB.contains { abs($0) > 0.01 })
    #expect(sourceA[2_500..<3_040].allSatisfy { $0 == 0 })
    #expect(sourceB[2_000..<2_480].allSatisfy { $0 == 0 })
}
