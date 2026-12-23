import RealtimeCore
import Testing

private func t60Prepare(_ lane: OpaquePointer, _ samples: [Float], rate: Double = 16_000) -> Int32 {
    samples.withUnsafeBufferPointer {
        lab_voice_prepare_media(lane, $0.baseAddress, UInt32($0.count / 2), rate)
    }
}

private func t60Render(_ lane: OpaquePointer, frames: Int, channels: Int = 2) -> [Float] {
    var output = [Float](repeating: -1, count: frames * channels)
    output.withUnsafeMutableBufferPointer {
        _ = lab_voice_render(lane, $0.baseAddress, UInt32(frames), UInt32(channels))
    }
    return output
}

@Test func t60StereoMonoResamplingAndEOF() throws {
    let stereo = try #require(lab_voice_create(16_000, 16_000, 1))
    let mono = try #require(lab_voice_create(16_000, 16_000, 1))
    defer { lab_voice_release(stereo); lab_voice_release(mono) }
    let clip: [Float] = [1, -0.5, 0.5, 0, 0, 1, -1, 0.5]
    #expect(t60Prepare(stereo, clip, rate: 8_000) == 1)
    #expect(t60Prepare(mono, clip, rate: 8_000) == 1)
    lab_voice_set_mix(stereo, 1, 0, 0, 0)
    lab_voice_set_mix(mono, 1, 0, 0, 0)
    #expect(t60Render(stereo, frames: 2).allSatisfy { $0 == 0 })
    #expect(lab_voice_media_frames(stereo) == 0)
    lab_voice_enable(stereo, 1)
    lab_voice_enable(mono, 1)
    let stereoOutput = t60Render(stereo, frames: 10)
    let monoOutput = t60Render(mono, frames: 10, channels: 1)
    #expect(abs(stereoOutput[0] - 0.08) < 0.00001 && abs(stereoOutput[1] + 0.04) < 0.00001)
    #expect(abs(stereoOutput[2] - 0.06) < 0.00001 && abs(stereoOutput[3] + 0.02) < 0.00001)
    #expect(abs(monoOutput[0] - 0.02) < 0.00001)
    #expect(stereoOutput[16...].allSatisfy { $0 == 0 } && monoOutput[8...].allSatisfy { $0 == 0 })
    #expect(lab_voice_media_frames(stereo) == 4 && lab_voice_media_frames(mono) == 4)
}

@Test func t60IndependentMixMuteDropsQueuedSpeechAndClips() throws {
    let laneA = try #require(lab_voice_create(16_000, 16_000, 1))
    let laneB = try #require(lab_voice_create(16_000, 16_000, 1))
    defer { lab_voice_release(laneA); lab_voice_release(laneB) }
    let clip = [Float](repeating: 3, count: 8_000)
    #expect(t60Prepare(laneA, clip) == 1 && t60Prepare(laneB, clip) == 1)
    lab_voice_set_mix(laneA, 1, 1, 0, 0)
    lab_voice_set_mix(laneB, 0, 1, 0, 0)
    lab_voice_enable(laneA, 1); lab_voice_enable(laneB, 1)
    let speech = [Float](repeating: 1, count: 800)
    #expect(speech.withUnsafeBytes { lab_voice_push(laneA, $0.baseAddress, 800, 1) } == 1)
    #expect(speech.withUnsafeBytes { lab_voice_push(laneB, $0.baseAddress, 800, 1) } == 1)
    let first = t60Render(laneA, frames: 10)
    #expect(first.allSatisfy { abs($0) <= 0.080001 && $0 > 0.079 })
    #expect(t60Render(laneB, frames: 10).allSatisfy { $0 > 0.079 })
    lab_voice_set_mix(laneA, 1, 1, 0, 1)
    #expect(speech.withUnsafeBytes { lab_voice_push(laneA, $0.baseAddress, 800, 1) } == 0)
    let position = lab_voice_media_frames(laneA)
    #expect(t60Render(laneA, frames: 20).allSatisfy { $0 > 0.079 })
    #expect(lab_voice_media_frames(laneA) == position + 20)
    lab_voice_set_mix(laneA, 0, 1, 0, 0)
    #expect(t60Render(laneA, frames: 100).allSatisfy { $0 == 0 })
    #expect(t60Render(laneB, frames: 10).allSatisfy { $0 > 0.079 })
    lab_voice_enable(laneA, 0)
    #expect(t60Render(laneA, frames: 10).allSatisfy { $0 == 0 })
    lab_voice_invalidate(laneB)
    #expect(t60Render(laneB, frames: 10).allSatisfy { $0 == 0 })
}

@Test func t60DuckingHoldsAndRecoversAfterVoice() throws {
    let lane = try #require(lab_voice_create(16_000, 16_000, 2))
    defer { lab_voice_release(lane) }
    #expect(t60Prepare(lane, [Float](repeating: 0.5, count: 24_000)) == 1)
    lab_voice_set_mix(lane, 1, 1, 1, 0)
    lab_voice_enable(lane, 1)
    let speech = [Float](repeating: 0.08, count: 800)
    #expect(speech.withUnsafeBytes { lab_voice_push(lane, $0.baseAddress, 800, 1) } == 1)
    let speaking = t60Render(lane, frames: 700, channels: 1)
    #expect(speaking.last! < speaking.first!)
    let hold = t60Render(lane, frames: 1000, channels: 1)
    let recovery = t60Render(lane, frames: 6000, channels: 1)
    #expect(hold.last! < recovery.last!)
    #expect(recovery.last! > 0.039)
}

@Test func t60PrimedVoiceStopsAtMediaEOF() throws {
    let lane = try #require(lab_voice_create(16_000, 16_000, 1))
    defer { lab_voice_release(lane) }
    #expect(t60Prepare(lane, [Float](repeating: 0, count: 20)) == 1)
    lab_voice_set_mix(lane, 0, 1, 0, 0)
    lab_voice_enable(lane, 1)
    let speech = [Float](repeating: 0.2, count: 800)
    #expect(speech.withUnsafeBytes { lab_voice_push(lane, $0.baseAddress, 800, 1) } == 1)
    let output = t60Render(lane, frames: 20)
    #expect(output[..<20].allSatisfy { $0 > 0.049 })
    #expect(output[20...].allSatisfy { $0 == 0 })
    #expect(lab_voice_media_frames(lane) == 10)
    #expect(t60Render(lane, frames: 20).allSatisfy { $0 == 0 })
    #expect(lab_voice_media_frames(lane) == 10)
}

@Test func t60MixGainsAreIndependent() throws {
    let movie = try #require(lab_voice_create(16_000, 16_000, 1))
    let partner = try #require(lab_voice_create(16_000, 16_000, 1))
    defer { lab_voice_release(movie); lab_voice_release(partner) }
    #expect(t60Prepare(movie, [Float](repeating: 0.5, count: 200)) == 1)
    #expect(t60Prepare(partner, [Float](repeating: 0, count: 200)) == 1)
    lab_voice_set_mix(movie, 1, 0, 0, 0)
    lab_voice_set_mix(partner, 0, 1, 0, 0)
    lab_voice_enable(movie, 1)
    lab_voice_enable(partner, 1)
    let speech = [Float](repeating: 0.2, count: 800)
    #expect(speech.withUnsafeBytes { lab_voice_push(partner, $0.baseAddress, 800, 1) } == 1)
    let movieBefore = t60Render(movie, frames: 10)
    let partnerBefore = t60Render(partner, frames: 10)
    lab_voice_set_mix(movie, 1, 1, 0, 0)
    lab_voice_set_mix(partner, 1, 1, 0, 0)
    let movieAfter = t60Render(movie, frames: 10)
    let partnerAfter = t60Render(partner, frames: 10)
    #expect(movieBefore.allSatisfy { abs($0 - 0.04) < 0.00001 })
    #expect(movieAfter.allSatisfy { abs($0 - 0.04) < 0.00001 })
    #expect(partnerBefore.allSatisfy { abs($0 - 0.05) < 0.00001 })
    #expect(partnerAfter.allSatisfy { abs($0 - 0.05) < 0.00001 })
    lab_voice_set_mix(movie, 1, 1, 0, 1)
    #expect(t60Render(movie, frames: 10).allSatisfy { abs($0 - 0.04) < 0.00001 })
}

@Test func t60RejectsInvalidAndLateMediaAndHonorsBudget() throws {
    let lane = try #require(lab_voice_create(16_000, 16_000, 0.001))
    defer { lab_voice_release(lane) }
    let valid: [Float] = [1, 0]
    #expect(lab_voice_prepare_media(lane, nil, 1, 16_000) == 0)
    #expect(t60Prepare(lane, [.nan, 0]) == 0)
    #expect(t60Prepare(lane, valid, rate: .infinity) == 0)
    #expect(t60Prepare(lane, valid, rate: 7_999) == 0)
    let oversized = [Float](repeating: 0, count: 960_002)
    #expect(t60Prepare(lane, oversized) == 0)
    #expect(t60Prepare(lane, [Float](repeating: 1, count: 100)) == 1)
    #expect(t60Prepare(lane, valid) == 0)
    lab_voice_set_mix(lane, 1, 0, 0, 0)
    lab_voice_enable(lane, 1)
    let output = t60Render(lane, frames: 20, channels: 1)
    #expect(output[..<16].allSatisfy { $0 > 0 })
    #expect(output[16...].allSatisfy { $0 == 0 })
    #expect(lab_voice_media_frames(lane) == 16)
    let used = try #require(lab_voice_create(16_000, 16_000, 1))
    defer { lab_voice_release(used) }
    _ = t60Render(used, frames: 1)
    #expect(t60Prepare(used, valid) == 0)
}
