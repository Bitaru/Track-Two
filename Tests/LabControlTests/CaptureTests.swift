import CoreAudio
import RealtimeCore
import Testing

@Test func captureListenerOutlivesTeardown() {
    #expect(lab_capture_test_listener_teardown() == 1)
}

@Test func captureTelemetryHandlesInterleavedAndInvalidBuffers() throws {
    let capture = try #require(lab_capture_test_create(2, 4, 0))
    defer { lab_capture_destroy(capture) }
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    var samples: [Float] = [1, -1, 0.5, -0.5]
    let bytes = UInt32(MemoryLayout<AudioBufferList>.size)
    samples.withUnsafeMutableBytes { data in
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(data.count), mData: data.baseAddress)
        #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes, 2, 100, 10) == 0)
        #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes, 0, 120, 12) == 0)
        #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes, 5, 130, 13) != 0)
        #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes - 1, 2, 140, 14) != 0)
        list[0].mDataByteSize = 1
        #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes, 2, 150, 15) != 0)
    }
    let snapshot = lab_capture_snapshot(capture)
    #expect(snapshot.callbacks == 5)
    #expect(snapshot.render_successes == 2)
    #expect(snapshot.frames == 2)
    #expect(snapshot.zero_frames == 1)
    #expect(snapshot.oversized_buffers == 1)
    #expect(snapshot.malformed_buffers == 2)
    #expect(snapshot.render_errors == 3)
    #expect(snapshot.peak == 1)
    #expect(abs(snapshot.rms - 0.790569415) < 0.000001)
    #expect(snapshot.last_host_time == 150)
    #expect(snapshot.max_callback_gap == 20)
    #expect(snapshot.last_sample_time == 15)
    #expect(snapshot.has_host_time == 1 && snapshot.has_sample_time == 1)
    let pair = lab_capture_pair_snapshot(capture)
    #expect(pair.valid == 1 && pair.frames == 2 && pair.buffers == 2)
    #expect(pair.first_nonzero == 2 && pair.second_nonzero == 2)
    #expect(pair.first_sum_squares == 1.25 && pair.second_sum_squares == 1.25)
    #expect(lab_capture_stop(capture) == 0)
    #expect(lab_capture_stop(capture) == 0)
}

@Test func captureTelemetryHandlesPlanarChannels() throws {
    let capture = try #require(lab_capture_test_create(2, 2, 1))
    defer { lab_capture_destroy(capture) }
    let list = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(list.unsafeMutablePointer) }
    var left: [Float] = [1, 0]
    var right: [Float] = [0, -1]
    left.withUnsafeMutableBytes { leftBytes in
        right.withUnsafeMutableBytes { rightBytes in
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(leftBytes.count),
                                  mData: leftBytes.baseAddress)
            list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rightBytes.count),
                                  mData: rightBytes.baseAddress)
            let bytes = UInt32(MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.stride)
            #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes, 2, 1, 0) == 0)
        }
    }
    let snapshot = lab_capture_snapshot(capture)
    #expect(snapshot.frames == 2)
    #expect(snapshot.peak == 1)
    #expect(abs(snapshot.rms - 0.707106781) < 0.000001)
    let pair = lab_capture_pair_snapshot(capture)
    #expect(pair.valid == 1 && pair.frames == 2 && pair.buffers == 1)
    #expect(pair.first_nonzero == 1 && pair.second_nonzero == 1)
    #expect(pair.first_sum_squares == 1 && pair.second_sum_squares == 1)
    #expect(lab_capture_test_create(0, 2, 1) == nil)
    #expect(lab_capture_test_create(2, 0, 1) == nil)
    #expect(lab_capture_start(capture) != 0)
    var status: Int32 = 0
    #expect(lab_capture_create(0, &status) == nil)
    #expect(status != 0)
    #expect(String(cString: lab_capture_last_create_operation()) == "validate device")
}

@Test func capturePairTotalsRejectPartialBlocksAndSeparateChannels() throws {
    for planar in [false, true] {
        let capture = try #require(lab_capture_test_create(2, 2, planar ? 1 : 0))
        defer { lab_capture_destroy(capture) }
        let list = AudioBufferList.allocate(maximumBuffers: planar ? 2 : 1)
        defer { free(list.unsafeMutablePointer) }
        let bytes = UInt32(MemoryLayout<AudioBufferList>.size +
                           (planar ? MemoryLayout<AudioBuffer>.stride : 0))
        var first: [Float] = planar ? [1, 0] : [1, 0, 0, 0]
        var second: [Float] = [0, 0]
        first.withUnsafeMutableBytes { firstBytes in
            second.withUnsafeMutableBytes { secondBytes in
                list[0] = AudioBuffer(mNumberChannels: planar ? 1 : 2,
                                      mDataByteSize: UInt32(firstBytes.count), mData: firstBytes.baseAddress)
                if planar {
                    list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(secondBytes.count),
                                          mData: secondBytes.baseAddress)
                }
                #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes, 2, 1, 0) == 0)
            }
        }
        first = planar ? [0, 0] : [0, 2, 0, -3]
        second = [2, -3]
        first.withUnsafeMutableBytes { firstBytes in
            second.withUnsafeMutableBytes { secondBytes in
                list[0].mData = firstBytes.baseAddress
                if planar { list[1].mData = secondBytes.baseAddress }
                #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes, 2, 2, 0) == 0)
                if planar {
                    secondBytes.storeBytes(of: Float.nan, as: Float.self)
                } else {
                    firstBytes.storeBytes(of: Float.nan, toByteOffset: MemoryLayout<Float>.stride, as: Float.self)
                }
                #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes, 2, 3, 0) != 0)
                list[0].mDataByteSize = 1
                #expect(lab_capture_test_ingest(capture, list.unsafeMutablePointer, bytes, 2, 4, 0) != 0)
            }
        }
        let pair = lab_capture_pair_snapshot(capture)
        #expect(pair.valid == 1 && pair.frames == 4 && pair.buffers == 2)
        #expect(pair.first_nonzero == 1 && pair.second_nonzero == 2)
        #expect(pair.first_sum_squares == 1 && pair.second_sum_squares == 13)
    }
    let mono = try #require(lab_capture_test_create(1, 2, 0))
    defer { lab_capture_destroy(mono) }
    #expect(lab_capture_pair_snapshot(mono).valid == 0)
    #expect(lab_capture_pair_snapshot(nil).valid == 0)
}
