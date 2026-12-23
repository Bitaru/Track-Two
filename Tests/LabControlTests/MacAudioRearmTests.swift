import CoreAudio
import RealtimeCore
import Testing

private func t60RearmSend(_ capture: OpaquePointer, left: Float, right: Float) {
    let buffers = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(buffers.unsafeMutablePointer) }
    var samples = [Float](repeating: 0, count: 4_000)
    for index in 0..<2_000 {
        samples[index * 2] = left
        samples[index * 2 + 1] = right
    }
    samples.withUnsafeMutableBytes { bytes in
        buffers[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        _ = lab_mac_audio_io(0, nil, buffers.unsafeMutablePointer, nil, nil, nil,
                             UnsafeMutableRawPointer(capture))
    }
}

private func t60RearmRender(_ voice: OpaquePointer) -> [Float] {
    var samples = [Float](repeating: 0, count: 256)
    samples.withUnsafeMutableBufferPointer {
        _ = lab_voice_render(voice, $0.baseAddress, 128, 2)
    }
    return samples
}

@Test func t60RearmRetiresOldPairAndRoutesOnlyNewBlocks() throws {
    let capture = try #require(lab_mac_audio_create())
    let oldA = try #require(lab_voice_create(24_000, 24_000, 3))
    let oldB = try #require(lab_voice_create(24_000, 24_000, 3))
    let newA = try #require(lab_voice_create(24_000, 24_000, 3))
    let newB = try #require(lab_voice_create(24_000, 24_000, 3))
    defer {
        lab_mac_audio_destroy(capture)
        for voice in [oldA, oldB, newA, newB] { lab_voice_release(voice) }
    }

    #expect(lab_mac_audio_rearm(capture) == 0)
    #expect(lab_mac_audio_bind(capture, oldA, oldB, 48_000) == 1)
    #expect(lab_mac_audio_rearm(capture) == 0)
    for voice in [oldA, oldB] {
        lab_voice_set_mix(voice, 1, 0, 0, 0)
        lab_voice_enable(voice, 1)
    }
    t60RearmSend(capture, left: 0.5, right: -0.25)
    #expect(t60RearmRender(oldA).contains { $0 != 0 })
    #expect(t60RearmRender(oldB).contains { $0 != 0 })

    lab_mac_audio_stop(capture)
    t60RearmSend(capture, left: 1, right: 1)
    #expect(t60RearmRender(oldA).allSatisfy { $0 == 0 })
    #expect(t60RearmRender(oldB).allSatisfy { $0 == 0 })
    #expect(lab_mac_audio_rearm(capture) == 1)
    #expect(lab_mac_audio_rearm(capture) == 0)
    t60RearmSend(capture, left: 1, right: 1)
    #expect(lab_mac_audio_bind(capture, newA, newB, 48_000) == 1)
    for voice in [newA, newB] {
        lab_voice_set_mix(voice, 1, 0, 0, 0)
        lab_voice_enable(voice, 1)
    }
    #expect(t60RearmRender(newA).allSatisfy { $0 == 0 })
    #expect(t60RearmRender(newB).allSatisfy { $0 == 0 })
    t60RearmSend(capture, left: -0.5, right: 0.25)
    for voice in [newA, newB] {
        let output = t60RearmRender(voice)
        #expect(output[0] < 0 && output[1] > 0)
    }
    #expect(t60RearmRender(oldA).allSatisfy { $0 == 0 })
    #expect(t60RearmRender(oldB).allSatisfy { $0 == 0 })
    #expect(lab_mac_audio_stats(capture).frames == 4_000)
}

@Test func t60RearmPreservesInvalidBlockFailure() throws {
    let capture = try #require(lab_mac_audio_create())
    let first = try #require(lab_voice_create(24_000, 24_000, 3))
    let second = try #require(lab_voice_create(24_000, 24_000, 3))
    defer { lab_mac_audio_destroy(capture); lab_voice_release(first); lab_voice_release(second) }
    #expect(lab_mac_audio_bind(capture, first, second, 48_000) == 1)
    _ = lab_mac_audio_io(0, nil, nil, nil, nil, nil, UnsafeMutableRawPointer(capture))
    lab_mac_audio_stop(capture)
    #expect(lab_mac_audio_rearm(capture) == 1)
    #expect(lab_mac_audio_stats(capture).invalid_blocks == 1)
}
