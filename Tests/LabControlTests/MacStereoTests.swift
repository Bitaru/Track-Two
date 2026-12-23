import CoreAudio
import RealtimeCore
import Testing

private func t60StreamSend(_ capture: OpaquePointer, frames: Int, left: Float, right: Float) {
    let buffers = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(buffers.unsafeMutablePointer) }
    var samples = [Float](repeating: 0, count: frames * 2)
    for index in 0..<frames {
        samples[index * 2] = left
        samples[index * 2 + 1] = right
    }
    samples.withUnsafeMutableBytes { bytes in
        buffers[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        _ = lab_mac_audio_io(0, nil, buffers.unsafeMutablePointer, nil, nil, nil,
                             UnsafeMutableRawPointer(capture))
    }
}

private func t60PushVoice(_ lane: OpaquePointer, sample: Float) {
    let samples = [Float](repeating: sample, count: 2_000)
    samples.withUnsafeBufferPointer {
        _ = lab_voice_push(lane, $0.baseAddress, UInt32($0.count), 1)
    }
}

private func t60StreamRender(_ lane: OpaquePointer, frames: Int, channels: Int = 2) -> [Float] {
    var samples = [Float](repeating: 0, count: frames * channels)
    samples.withUnsafeMutableBufferPointer {
        _ = lab_voice_render(lane, $0.baseAddress, UInt32(frames), UInt32(channels))
    }
    return samples
}

@Test func t60DuckThresholdIncludesExactBoundary() throws {
    let capture = try #require(lab_mac_audio_create())
    let quiet = try #require(lab_voice_create(24_000, 24_000, 3))
    let boundary = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(quiet); lab_voice_release(boundary) }
    #expect(lab_mac_audio_bind(capture, quiet, boundary, 48_000) == 1)
    lab_voice_set_mix(quiet, 1, 1, 1, 0)
    lab_voice_set_mix(boundary, 1, 1, 1, 0)
    lab_voice_enable(quiet, 1)
    lab_voice_enable(boundary, 1)
    t60StreamSend(capture, frames: 2_000, left: 0.5, right: -0.5)
    t60PushVoice(quiet, sample: 0.023)
    t60PushVoice(boundary, sample: 0.024)
    _ = t60StreamRender(quiet, frames: 128)
    _ = t60StreamRender(boundary, frames: 128)
    let below = lab_voice_stream_stats(quiet)
    let exact = lab_voice_stream_stats(boundary)
    #expect(below.duck_observed_frames == 128 && below.duck_enabled_frames == 128)
    #expect(below.partner_threshold_frames == 0 && below.duck_trigger_frames == 0)
    #expect(below.ducked_frames == 0)
    #expect(exact.duck_observed_frames == 128 && exact.duck_enabled_frames == 128)
    #expect(exact.partner_threshold_frames == 128 && exact.duck_trigger_frames == 128)
    #expect(exact.ducked_frames == 128)
}

@Test func t60DuckSwitchMidrunTracksThresholdIndependently() throws {
    let capture = try #require(lab_mac_audio_create())
    let first = try #require(lab_voice_create(24_000, 24_000, 3))
    let second = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(first); lab_voice_release(second) }
    #expect(lab_mac_audio_bind(capture, first, second, 48_000) == 1)
    lab_voice_set_mix(first, 1, 1, 0, 0)
    lab_voice_enable(first, 1)
    lab_voice_enable(second, 1)
    t60StreamSend(capture, frames: 2_000, left: 0.5, right: -0.5)
    t60PushVoice(first, sample: 0.08)
    let off = t60StreamRender(first, frames: 128)
    let before = lab_voice_stream_stats(first)
    #expect(before.duck_observed_frames == 128 && before.duck_enabled_frames == 0)
    #expect(before.partner_threshold_frames == 128 && before.duck_trigger_frames == 0)
    #expect(before.ducked_frames == 0)
    lab_voice_set_mix(first, 1, 1, 1, 0)
    let enabledOutput = t60StreamRender(first, frames: 128)
    let after = lab_voice_stream_stats(first)
    #expect(after.duck_observed_frames == 256 && after.duck_enabled_frames == 128)
    #expect(after.partner_threshold_frames == 256 && after.duck_trigger_frames == 128)
    #expect(after.ducked_frames == 128)
    #expect(enabledOutput[255] > off[255])
    #expect(lab_voice_stream_stats(second).duck_observed_frames == 0)
}

@Test func t60DuckZeroGainAndMuteDoNotTrigger() throws {
    let capture = try #require(lab_mac_audio_create())
    let zero = try #require(lab_voice_create(24_000, 24_000, 3))
    let muted = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(zero); lab_voice_release(muted) }
    #expect(lab_mac_audio_bind(capture, zero, muted, 48_000) == 1)
    lab_voice_set_mix(zero, 1, 0, 1, 0)
    lab_voice_set_mix(muted, 1, 1, 1, 1)
    lab_voice_enable(zero, 1)
    lab_voice_enable(muted, 1)
    t60StreamSend(capture, frames: 2_000, left: 0.5, right: -0.5)
    t60PushVoice(zero, sample: 0.08)
    t60PushVoice(muted, sample: 0.08)
    _ = t60StreamRender(zero, frames: 128)
    _ = t60StreamRender(muted, frames: 128)
    let zeroStats = lab_voice_stream_stats(zero)
    #expect(zeroStats.duck_observed_frames == 128 && zeroStats.duck_enabled_frames == 128)
    #expect(zeroStats.partner_threshold_frames == 128 && zeroStats.duck_trigger_frames == 0)
    #expect(zeroStats.ducked_frames == 0)
    let mutedStats = lab_voice_stream_stats(muted)
    #expect(mutedStats.duck_observed_frames == 128 && mutedStats.duck_enabled_frames == 128)
    #expect(mutedStats.partner_threshold_frames == 0 && mutedStats.duck_trigger_frames == 0)
    #expect(mutedStats.ducked_frames == 0)
}

@Test func t60DuckObservesUnprimedAndSilentMedia() throws {
    let capture = try #require(lab_mac_audio_create())
    let first = try #require(lab_voice_create(24_000, 24_000, 3))
    let second = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(first); lab_voice_release(second) }
    #expect(lab_mac_audio_bind(capture, first, second, 48_000) == 1)
    lab_voice_set_mix(first, 1, 1, 1, 0)
    lab_voice_enable(first, 1)
    lab_voice_enable(second, 1)
    t60PushVoice(first, sample: 0.08)
    _ = t60StreamRender(first, frames: 128)
    let unprimed = lab_voice_stream_stats(first)
    #expect(unprimed.duck_observed_frames == 128 && unprimed.duck_enabled_frames == 128)
    #expect(unprimed.partner_threshold_frames == 128 && unprimed.duck_trigger_frames == 128)
    #expect(unprimed.ducked_frames == 0 && unprimed.signal_frames == 0)
    t60StreamSend(capture, frames: 2_000, left: 0, right: 0)
    _ = t60StreamRender(first, frames: 128)
    let silent = lab_voice_stream_stats(first)
    #expect(silent.duck_observed_frames == 256 && silent.duck_trigger_frames == 256)
    #expect(silent.consumed_frames > 0 && silent.ducked_frames == 0 && silent.signal_frames == 0)
    lab_mac_audio_stop(capture)
    _ = t60StreamRender(first, frames: 128)
    #expect(lab_voice_stream_stats(first).duck_observed_frames == 256)
}

@Test func t60LiveStereoResamplesIndependentlyAndStops() throws {
    let capture = try #require(lab_mac_audio_create())
    let first = try #require(lab_voice_create(24_000, 24_000, 3))
    let second = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(first); lab_voice_release(second) }
    #expect(lab_mac_audio_bind(capture, first, second, 48_000) == 1)
    lab_voice_set_mix(first, 1, 0, 0, 0)
    lab_voice_set_mix(second, 0.5, 0, 0, 1)
    lab_voice_enable(first, 1)
    lab_voice_enable(second, 1)
    t60StreamSend(capture, frames: 2_000, left: 0.5, right: -0.25)
    let stereo = t60StreamRender(first, frames: 128)
    let mono = t60StreamRender(second, frames: 128, channels: 1)
    #expect(abs(stereo[0] - 0.04) < 0.0001)
    #expect(abs(stereo[1] + 0.02) < 0.0001)
    #expect(abs(mono[0] - 0.005) < 0.0001)
    #expect(lab_voice_stream_stats(first).consumed_frames > 128)
    #expect(lab_voice_stream_stats(second).signal_frames == 128)
    lab_mac_audio_stop(capture)
    t60StreamSend(capture, frames: 2_000, left: 1, right: 1)
    #expect(t60StreamRender(first, frames: 128).allSatisfy { $0 == 0 })
}

@Test func t60LiveMediaDucksForPartnerSpeechAndRecovers() throws {
    let capture = try #require(lab_mac_audio_create())
    let first = try #require(lab_voice_create(24_000, 24_000, 3))
    let second = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(first); lab_voice_release(second) }
    #expect(lab_mac_audio_bind(capture, first, second, 48_000) == 1)
    lab_voice_set_mix(first, 1, 1, 1, 0)
    lab_voice_enable(first, 1)
    lab_voice_enable(second, 1)
    t60StreamSend(capture, frames: 4_000, left: 0.5, right: -0.5)
    let speech = [Float](repeating: 0.08, count: 2_000)
    speech.withUnsafeBufferPointer {
        _ = lab_voice_push(first, $0.baseAddress, UInt32($0.count), 1)
    }
    let output = t60StreamRender(first, frames: 500)
    #expect(output[1] < -0.01)
    #expect(output[999] > output[1])
    #expect(lab_voice_stream_stats(first).ducked_frames > 0)
    var recovered: [Float] = []
    for _ in 0..<24 {
        t60StreamSend(capture, frames: 1_000, left: 0.5, right: -0.5)
        recovered = t60StreamRender(first, frames: 500)
    }
    #expect(abs(recovered[999] + 0.04) < 0.0001)
}

@Test func t60LiveMutePreservesPrimedMediaAndRouteChangeFlushesIt() throws {
    let capture = try #require(lab_mac_audio_create())
    let first = try #require(lab_voice_create(24_000, 24_000, 3))
    let second = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(first); lab_voice_release(second) }
    #expect(lab_mac_audio_bind(capture, first, second, 48_000) == 1)
    lab_voice_set_mix(first, 1, 0, 0, 0)
    lab_voice_enable(first, 1)
    lab_voice_enable(second, 1)
    t60StreamSend(capture, frames: 3_000, left: 0.5, right: -0.5)
    #expect(t60StreamRender(first, frames: 128)[0] > 0.039)
    lab_voice_set_mix(first, 1, 0, 0, 1)
    #expect(t60StreamRender(first, frames: 128)[0] > 0.039)
    lab_voice_set_mix(first, 1, 0, 0, 0)
    #expect(t60StreamRender(first, frames: 128)[0] > 0.039)

    lab_voice_enable(first, 0)
    lab_voice_enable(first, 1)
    #expect(t60StreamRender(first, frames: 128).allSatisfy { $0 == 0 })
    t60StreamSend(capture, frames: 2_000, left: -0.5, right: 0.5)
    let fresh = t60StreamRender(first, frames: 128)
    #expect(fresh[0] < -0.039)
    #expect(fresh[1] > 0.039)
}

@Test func t60LiveCircularWrapKeepsReadersIndependent() throws {
    let capture = try #require(lab_mac_audio_create())
    let first = try #require(lab_voice_create(24_000, 24_000, 3))
    let second = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(first); lab_voice_release(second) }
    #expect(lab_mac_audio_bind(capture, first, second, 48_000) == 1)
    lab_voice_set_mix(first, 1, 0, 0, 0)
    lab_voice_set_mix(second, 1, 0, 0, 0)
    lab_voice_enable(first, 1)
    lab_voice_enable(second, 1)
    t60StreamSend(capture, frames: 2_000, left: 0.5, right: -0.5)
    for _ in 0..<30 {
        let block = t60StreamRender(first, frames: 500)
        #expect(block.allSatisfy { abs(abs($0) - 0.04) < 0.0001 })
        t60StreamSend(capture, frames: 1_000, left: 0.5, right: -0.5)
    }
    let stats = lab_voice_stream_stats(first)
    #expect(stats.signal_frames == 15_000)
    #expect(stats.consumed_frames > 29_000)
    #expect(stats.overflows == 0)
    #expect(lab_voice_stream_stats(second).overflows > 0)
    #expect(t60StreamRender(second, frames: 128).allSatisfy { $0 == 0 })
    t60StreamSend(capture, frames: 2_000, left: -0.5, right: 0.5)
    let fresh = t60StreamRender(second, frames: 128)
    #expect(fresh[0] < -0.039)
    #expect(fresh[1] > 0.039)
}

@Test func t60LiveOverflowFlushesPausedReaderAndReprimes() throws {
    let capture = try #require(lab_mac_audio_create())
    let first = try #require(lab_voice_create(24_000, 24_000, 3))
    let second = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(first); lab_voice_release(second) }
    #expect(lab_mac_audio_bind(capture, first, second, 48_000) == 1)
    lab_voice_set_mix(first, 1, 0, 0, 0)
    lab_voice_set_mix(second, 1, 0, 0, 0)
    lab_voice_enable(first, 1)
    lab_voice_enable(second, 1)
    t60StreamSend(capture, frames: 2_000, left: 1, right: 1)
    _ = t60StreamRender(first, frames: 500)
    t60StreamSend(capture, frames: 9_000, left: 1, right: 1)
    #expect(t60StreamRender(second, frames: 128).allSatisfy { $0 == 0 })
    #expect(lab_voice_stream_stats(second).overflows > 0)
    t60StreamSend(capture, frames: 2_000, left: -1, right: -1)
    let fresh = t60StreamRender(second, frames: 128)
    #expect(fresh.allSatisfy { $0 < -0.079 })
    _ = t60StreamRender(second, frames: 2_000)
    #expect(lab_voice_stream_stats(second).underflows > 0)
    #expect(t60StreamRender(second, frames: 128).allSatisfy { $0 == 0 })
}
