import AudioToolbox
import CoreAudio
import RealtimeCore
import Testing

@testable import LabControl

@Test func silentInterleavedRenderClearsOnlyRequestedFrames() throws {
    let sink = try #require(lab_silence_test_create(2, 4, 0))
    defer { lab_silence_destroy(sink) }
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    var samples: [Float] = [1, 2, 3, 4, 5, 6, 7, 8]
    var flags: UInt32 = 0
    samples.withUnsafeMutableBytes { data in
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(data.count), mData: data.baseAddress)
        #expect(
            lab_silence_test_render(sink, list.unsafeMutablePointer, MemoryLayout<AudioBufferList>.size, 2, &flags) == 0
        )
    }
    #expect(samples == [0, 0, 0, 0, 5, 6, 7, 8])
    #expect(flags & AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue != 0)
    var snapshot = LabSilenceSnapshot()
    #expect(lab_silence_snapshot(sink, &snapshot) == 0)
    #expect(snapshot.callbacks == 1 && snapshot.frames == 2)
    #expect(snapshot.channels == 2 && snapshot.rate == 48_000)
    #expect(lab_silence_stop(sink) == 0)
    #expect(lab_silence_stop(sink) == 0)
}

@Test func silentZeroFramesDoNotPublishProgress() throws {
    let sink = try #require(lab_silence_test_create(2, 2, 0))
    defer { lab_silence_destroy(sink) }
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    var samples: [Float] = [1, 2]
    var flags: UInt32 = 0
    samples.withUnsafeMutableBytes { data in
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(data.count), mData: data.baseAddress)
        #expect(
            lab_silence_test_render(sink, list.unsafeMutablePointer, MemoryLayout<AudioBufferList>.size, 0, &flags) == 0
        )
    }
    var snapshot = LabSilenceSnapshot()
    #expect(lab_silence_snapshot(sink, &snapshot) == 0)
    #expect(snapshot.callbacks == 0 && snapshot.frames == 0)
    #expect(samples == [1, 2])
    #expect(flags & AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue != 0)
    #expect(lab_silence_stop(sink) == 0)
}

@Test func silentPlanarRenderClearsEveryChannel() throws {
    let sink = try #require(lab_silence_test_create(2, 2, 1))
    defer { lab_silence_destroy(sink) }
    let list = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(list.unsafeMutablePointer) }
    var left: [Float] = [1, 2]
    var right: [Float] = [3, 4]
    var flags: UInt32 = 0
    left.withUnsafeMutableBytes { leftBytes in
        right.withUnsafeMutableBytes { rightBytes in
            list[0] = AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(leftBytes.count),
                mData: leftBytes.baseAddress)
            list[1] = AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(rightBytes.count),
                mData: rightBytes.baseAddress)
            let bytes = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)! + 2 * MemoryLayout<AudioBuffer>.stride
            #expect(lab_silence_test_render(sink, list.unsafeMutablePointer, bytes, 2, &flags) == 0)
        }
    }
    #expect(left == [0, 0] && right == [0, 0])
    var snapshot = LabSilenceSnapshot()
    #expect(lab_silence_snapshot(sink, &snapshot) == 0)
    #expect(snapshot.callbacks == 1 && snapshot.frames == 2)
}

@Test func silentDeviceChangeReportsRouteFailureButNotStopFailure() throws {
    let sink = try #require(lab_silence_test_create(2, 2, 0))
    defer { lab_silence_destroy(sink) }
    lab_silence_test_device_changed(sink)
    var snapshot = LabSilenceSnapshot()
    #expect(lab_silence_snapshot(sink, &snapshot) != 0)
    #expect(lab_silence_stop(sink) == 0)
    lab_silence_test_device_changed(sink)
    #expect(lab_silence_stop(sink) == 0)
}

@Test func silentRejectsMalformedAndOversizedStorage() throws {
    #expect(lab_silence_test_create(0, 2, 0) == nil)
    #expect(lab_silence_test_create(UInt32.max, 2, 0) == nil)
    for variant in 0..<5 {
        let sink = try #require(lab_silence_test_create(2, 2, 0))
        let list = AudioBufferList.allocate(maximumBuffers: 1)
        var samples: [Float] = [1, 2, 3, 4]
        var flags: UInt32 = 0
        samples.withUnsafeMutableBytes { data in
            list[0] = AudioBuffer(
                mNumberChannels: variant == 2 ? 1 : 2,
                mDataByteSize: variant == 3 ? 1 : UInt32(data.count),
                mData: variant == 4 ? nil : data.baseAddress)
            let bytes = variant == 1 ? 0 : MemoryLayout<AudioBufferList>.size
            #expect(lab_silence_test_render(sink, list.unsafeMutablePointer, bytes, variant == 0 ? 3 : 2, &flags) != 0)
        }
        #expect(samples == [1, 2, 3, 4])
        var snapshot = LabSilenceSnapshot()
        #expect(lab_silence_snapshot(sink, &snapshot) != 0)
        #expect(lab_silence_stop(sink) == 0)
        free(list.unsafeMutablePointer)
        lab_silence_destroy(sink)
    }
}
