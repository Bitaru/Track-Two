import ConversationCore
import Foundation
import Testing

// Independent, deterministic band-limited noise with a changing syllable envelope;
// neither the detector nor the fixture has a fixed pulse template.
private func acousticBurst(seed: UInt64, rate: Int) -> [Float] {
    var state = seed
    var filtered = 0.0
    return (0..<(rate * 12 / 100)).map { index in
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let noise = Double(Int((state >> 32) & 0xffff)) / 32_768 - 1
        filtered = 0.55 * filtered + 0.45 * noise
        let time = Double(index) / Double(rate)
        let envelope =
            min(1, time / 0.01) * min(1, (0.12 - time) / 0.025)
            * (0.7 + 0.3 * sin(time * 90))
        return Float(filtered * envelope * 0.8)
    }
}

private func acousticAdd(
    _ burst: [Float], to samples: inout [Float], at start: Int,
    gain: Float, color: Float = 0
) {
    for index in burst.indices where start + index < samples.count {
        let previous = index == 0 ? 0 : burst[index - 1]
        samples[start + index] += gain * (burst[index] + color * previous)
    }
}

@Test func t50AcousticDetectsSpeechLikeReturnsAcrossDelays() throws {
    let rate = 8_000
    for (number, delay) in [45, 93, 310, 750, 1_400].enumerated() {
        var state = UInt64(900 + number)
        var samples = (0..<(rate * 4)).map { _ -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Float(Double(Int((state >> 32) & 0xffff)) / 32_768 - 1) * 0.0003
        }
        let onset = rate + number * 137
        let burst = acousticBurst(seed: UInt64(100 + number), rate: rate)
        acousticAdd(burst, to: &samples, at: onset, gain: 1)
        acousticAdd(
            burst, to: &samples, at: onset + rate * delay / 1_000,
            gain: number.isMultiple(of: 2) ? -0.42 : 0.35, color: 0.12)
        let match = AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: rate)
        #expect(match.exclusion == nil)
        let source = try #require(match.sourceFrame)
        let received = try #require(match.receivedFrame)
        #expect(abs(source - onset) <= rate * 2 / 100)
        #expect(abs((received - source) - rate * delay / 1_000) <= rate / 500)
        #expect((match.score ?? 0) >= (delay < 120 ? 0.26 : 0.5))
    }
}

@Test func t50AcousticFractionalDelayWithVoicedTail() throws {
    for rate in [44_100, 48_000] {
        let onset = rate / 5
        var samples = [Float](repeating: 0, count: rate * 4)
        var burst = acousticBurst(seed: UInt64(rate), rate: rate)
        for index in burst.indices {
            let time = Double(index) / Double(rate)
            let voicedEnvelope = max(0, min(1, (time - 0.012) / 0.012)) * max(0, 1 - time / 0.12)
            let phase = 2 * Double.pi * (180 * time + 120 * time * time)
            burst[index] *= Float(1 - 0.45 * min(1, max(0, (time - 0.012) / 0.012)))
            burst[index] += Float(0.13 * voicedEnvelope * (sin(phase) + 0.35 * sin(phase * 2)))
        }
        acousticAdd(burst, to: &samples, at: onset, gain: 1)
        let exactDelay = Double(rate) * 0.1784
        let whole = Int(exactDelay)
        let fraction = Float(exactDelay - Double(whole))
        acousticAdd(burst, to: &samples, at: onset + whole, gain: -0.4 * (1 - fraction), color: 0.08)
        acousticAdd(burst, to: &samples, at: onset + whole + 1, gain: -0.4 * fraction, color: 0.08)
        samples[onset + rate * 3] = 1
        let match = AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: onset)
        #expect(match.exclusion == nil)
        let source = try #require(match.sourceFrame)
        let received = try #require(match.receivedFrame)
        #expect(abs(Double(received - source) - exactDelay) < Double(rate) * 0.001)
    }
}

@Test func t50AcousticVoicedSyllableKeepsIrregularAttack() throws {
    let rate = 48_000
    let onset = rate
    var burst = acousticBurst(seed: 719, rate: rate)
    for index in burst.indices {
        let time = Double(index) / Double(rate)
        let attackWeight = max(0.05, 1.4 * (1 - time / 0.027))
        let vowelWeight = min(1, max(0, (time - 0.008) / 0.018)) * min(1, (0.12 - time) / 0.02)
        let phase = 2 * Double.pi * (165 * time + 55 * time * time)
        burst[index] =
            burst[index] * Float(attackWeight)
            + Float(0.3 * vowelWeight * (sin(phase) + 0.2 * sin(phase * 2)))
    }
    var samples = [Float](repeating: 0, count: rate * 4)
    acousticAdd(burst, to: &samples, at: onset, gain: 1)
    let muted = AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: onset)
    #expect(muted.exclusion == "missingReturn")
    let mutedSource = try #require(muted.sourceFrame)
    #expect(abs(mutedSource - onset) <= rate / 100)
    let delay = rate * 3 / 10
    acousticAdd(burst, to: &samples, at: onset + delay, gain: 0.35, color: 0.12)
    let returned = AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: onset)
    #expect(returned.exclusion == nil)
    let source = try #require(returned.sourceFrame)
    let received = try #require(returned.receivedFrame)
    #expect(abs(received - source - delay) < rate / 1_000)
}

@Test func t50AcousticRejectsMissingAndMultipleReturns() {
    let rate = 8_000
    let burst = acousticBurst(seed: 123, rate: rate)
    var samples = [Float](repeating: 0, count: rate * 4)
    acousticAdd(burst, to: &samples, at: rate, gain: 1)
    let missing = AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: rate)
    #expect(missing.sourceFrame != nil && missing.exclusion == "missingReturn")
    acousticAdd(burst, to: &samples, at: rate + rate / 4, gain: 0.4)
    acousticAdd(burst, to: &samples, at: rate + rate / 2, gain: 0.35)
    let result = AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: rate)
    #expect(result.exclusion == "ambiguous")
}

@Test func t50AcousticRejectsNoiseDecoysAndPeriodicSources() {
    let rate = 8_000
    var samples = [Float](repeating: 0, count: rate * 4)
    acousticAdd(acousticBurst(seed: 13, rate: rate), to: &samples, at: rate, gain: 1)
    acousticAdd(acousticBurst(seed: 73, rate: rate), to: &samples, at: rate + rate / 4, gain: 0.4)
    let decoy = AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: rate)
    #expect(decoy.exclusion == "ambiguous")
    for index in 0..<(rate / 10) {
        samples[rate + index] = Float(0.3 * sin(Double(index) * 2 * .pi * 200 / Double(rate)))
    }
    let result = AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: rate)
    #expect(result.exclusion == "ambiguous")
}

@Test func t50AcousticRejectsUnsafeAndCensoredInput() {
    let rate = 8_000
    let silence = [Float](repeating: 0, count: rate * 4)
    let silent = AcousticMatcher.match(samples: silence, sampleRateHz: rate, expectedFrame: rate)
    #expect(silent.exclusion == "missingSource")
    #expect(AcousticMatcher.match(samples: silence, sampleRateHz: 0, expectedFrame: rate).exclusion == "invalid")
    #expect(AcousticMatcher.match(samples: silence, sampleRateHz: rate, expectedFrame: Int.max).exclusion == "invalid")
    var samples = silence
    acousticAdd(acousticBurst(seed: 42, rate: rate), to: &samples, at: rate * 3, gain: 1)
    #expect(
        AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: rate * 3).exclusion == "truncated")
    samples[rate] = .nan
    #expect(AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: rate).exclusion == "invalid")
    samples[rate] = 1
    #expect(AcousticMatcher.match(samples: samples, sampleRateHz: rate, expectedFrame: rate).exclusion == "clipped")
}
