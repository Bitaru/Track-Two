import CoreAudio
import RealtimeCore
import Testing

private func t60SendStereo(_ capture: OpaquePointer, planar: Bool) {
    let buffers = AudioBufferList.allocate(maximumBuffers: planar ? 2 : 1)
    defer { free(buffers.unsafeMutablePointer) }
    var first: [Float] = planar ? [0.5, 0, 0] : [0.5, 0, 0, -0.25, 0, 0]
    var second: [Float] = [0, -0.25, 0]
    first.withUnsafeMutableBytes { firstBytes in
        second.withUnsafeMutableBytes { secondBytes in
            buffers[0] = AudioBuffer(mNumberChannels: planar ? 1 : 2,
                                     mDataByteSize: UInt32(firstBytes.count), mData: firstBytes.baseAddress)
            if planar {
                buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(secondBytes.count),
                                         mData: secondBytes.baseAddress)
            }
            let status = lab_mac_audio_io(0, nil, buffers.unsafeMutablePointer, nil, nil, nil,
                                          UnsafeMutableRawPointer(capture))
            #expect(status == 0)
        }
    }
}

@Test func t60FanoutCountsOnlyBoundActiveStereo() throws {
    for planar in [false, true] {
        let capture = try #require(lab_mac_audio_create())
        let first = try #require(lab_voice_create(16_000, 16_000, 1))
        let second = try #require(lab_voice_create(16_000, 16_000, 1))
        defer { lab_mac_audio_destroy(capture); lab_voice_release(first); lab_voice_release(second) }
        t60SendStereo(capture, planar: planar)
        #expect(lab_mac_audio_bind(capture, first, second, 16_000) == 1)
        t60SendStereo(capture, planar: planar)
        lab_voice_enable(first, 1)
        t60SendStereo(capture, planar: planar)
        lab_voice_enable(second, 1)
        t60SendStereo(capture, planar: planar)
        let stats = lab_mac_audio_stats(capture)
        #expect(stats.callbacks == 4)
        #expect(stats.frames == 3 && stats.signal_frames == 2 && stats.invalid_blocks == 0)
        lab_mac_audio_stop(capture)
        t60SendStereo(capture, planar: planar)
        #expect(lab_mac_audio_stats(capture).frames == 3)
    }
}

@Test func t60FanoutRejectsMalformedPrebindBlocks() throws {
    let capture = try #require(lab_mac_audio_create())
    defer { lab_mac_audio_destroy(capture) }
    let buffers = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(buffers.unsafeMutablePointer) }
    var first: [Float] = [1, .nan]
    var second: [Float] = [0, 0]
    first.withUnsafeMutableBytes { firstBytes in
        second.withUnsafeMutableBytes { secondBytes in
            buffers[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(firstBytes.count),
                                     mData: firstBytes.baseAddress)
            buffers[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(secondBytes.count),
                                     mData: secondBytes.baseAddress)
            _ = lab_mac_audio_io(0, nil, buffers.unsafeMutablePointer, nil, nil, nil,
                                 UnsafeMutableRawPointer(capture))
            buffers[1].mDataByteSize -= 4
            _ = lab_mac_audio_io(0, nil, buffers.unsafeMutablePointer, nil, nil, nil,
                                 UnsafeMutableRawPointer(capture))
            buffers[1].mDataByteSize = buffers[0].mDataByteSize
            buffers[0].mData = firstBytes.baseAddress!.advanced(by: 1)
            _ = lab_mac_audio_io(0, nil, buffers.unsafeMutablePointer, nil, nil, nil,
                                 UnsafeMutableRawPointer(capture))
            buffers[0].mData = firstBytes.baseAddress
            buffers[0].mDataByteSize = 65537 * 4
            buffers[1].mDataByteSize = 65537 * 4
            _ = lab_mac_audio_io(0, nil, buffers.unsafeMutablePointer, nil, nil, nil,
                                 UnsafeMutableRawPointer(capture))
            buffers[0].mDataByteSize = 0
            buffers[1].mDataByteSize = 0
            buffers[0].mData = nil
            buffers[1].mData = nil
            _ = lab_mac_audio_io(0, nil, buffers.unsafeMutablePointer, nil, nil, nil,
                                 UnsafeMutableRawPointer(capture))
        }
    }
    let stats = lab_mac_audio_stats(capture)
    #expect(stats.callbacks == 5 && stats.invalid_blocks == 4 && stats.frames == 0)
}

@Test func t60FanoutRetainsBoundLanesAndStopIsTerminal() throws {
    let capture = try #require(lab_mac_audio_create())
    let first = try #require(lab_voice_create(16_000, 16_000, 1))
    let second = try #require(lab_voice_create(16_000, 16_000, 1))
    #expect(lab_mac_audio_bind(capture, first, first, 16_000) == 0)
    #expect(lab_mac_audio_bind(capture, first, second, .nan) == 0)
    #expect(lab_mac_audio_bind(capture, first, second, 16_000) == 1)
    #expect(lab_mac_audio_bind(capture, first, second, 16_000) == 0)
    lab_voice_enable(first, 1)
    lab_voice_enable(second, 1)
    lab_voice_release(first)
    lab_voice_release(second)
    t60SendStereo(capture, planar: false)
    #expect(lab_mac_audio_stats(capture).frames == 3)
    lab_mac_audio_stop(capture)
    lab_mac_audio_stop(capture)
    t60SendStereo(capture, planar: true)
    #expect(lab_mac_audio_stats(capture).frames == 3)
    lab_mac_audio_destroy(capture)

    let stopped = try #require(lab_mac_audio_create())
    let laneA = try #require(lab_voice_create(16_000, 16_000, 1))
    let laneB = try #require(lab_voice_create(16_000, 16_000, 1))
    defer { lab_mac_audio_destroy(stopped); lab_voice_release(laneA); lab_voice_release(laneB) }
    lab_mac_audio_stop(stopped)
    #expect(lab_mac_audio_bind(stopped, laneA, laneB, 16_000) == 0)
}

@Test func t60FanoutNeverWritesOutput() throws {
    let capture = try #require(lab_mac_audio_create())
    defer { lab_mac_audio_destroy(capture) }
    let input = AudioBufferList.allocate(maximumBuffers: 1)
    let output = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(input.unsafeMutablePointer); free(output.unsafeMutablePointer) }
    var samples: [Float] = [0.5, -0.5]
    var sentinel: [Float] = [0.25, 0.75]
    samples.withUnsafeMutableBytes { sampleBytes in
        sentinel.withUnsafeMutableBytes { outputBytes in
            input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(sampleBytes.count),
                                   mData: sampleBytes.baseAddress)
            output[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(outputBytes.count),
                                    mData: outputBytes.baseAddress)
            _ = lab_mac_audio_io(0, nil, input.unsafeMutablePointer, nil, output.unsafeMutablePointer, nil,
                                 UnsafeMutableRawPointer(capture))
        }
    }
    #expect(sentinel == [0.25, 0.75])
}
