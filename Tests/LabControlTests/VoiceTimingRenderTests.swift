import AudioToolbox
import CoreAudio
import RealtimeCore
import Testing

private func timingPush(_ voice: OpaquePointer, _ frames: Int, capture: UInt64 = 10,
                        delivery: UInt64 = 20, enqueue: UInt64 = 30) -> Int32 {
    let samples = [Float](repeating: 0.2, count: frames)
    return samples.withUnsafeBytes {
        lab_voice_push_timed(voice, $0.baseAddress, UInt32(frames), 1, capture, delivery, enqueue)
    }
}

private func timingRender(_ sink: OpaquePointer, _ frames: Int, unit: UInt64 = 40,
                          scalar: Double = 1, commit: UInt64 = 50, close: Bool = false) -> [Float] {
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    var samples = [Float](repeating: -1, count: frames)
    var flags: UInt32 = 0
    var time = AudioTimeStamp()
    time.mHostTime = unit
    time.mRateScalar = scalar
    time.mFlags = [.hostTimeValid, .rateScalarValid]
    let status = samples.withUnsafeMutableBytes { bytes in
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        return lab_silence_test_render_timed(sink, list.unsafeMutablePointer, MemoryLayout<AudioBufferList>.size,
                                             UInt32(frames), &flags, &time, commit, close ? 1 : 0)
    }
    #expect(status == 0)
    return samples
}

private func timingTake(_ voice: OpaquePointer) -> ([LabVoiceTiming], UInt64) {
    var count: UInt32 = 0
    var lost: UInt64 = 0
    guard let records = lab_voice_take_timing(voice, &count, &lost) else {
        Issue.record("Timing records unavailable")
        return ([], lost)
    }
    return (Array(UnsafeBufferPointer(start: records, count: Int(count))), lost)
}

@Test func t50TimingSinkKeepsPositiveContributionAndIdentity() throws {
    let voice = try #require(lab_voice_create(24_000, 48_000, 2))
    let sink = try #require(lab_silence_test_create_with_rate(1, 4096, 0, 48_000))
    defer { lab_silence_destroy(sink); lab_voice_release(voice) }
    #expect(lab_voice_prepare_timing(voice, 8) == 1)
    #expect(lab_silence_attach_voice(sink, voice) == 0)
    lab_voice_enable(voice, 1)
    #expect(timingPush(voice, 1) == 1)
    #expect(timingPush(voice, 1200, capture: 11, delivery: 21, enqueue: 31) == 1)
    let output = timingRender(sink, 8)
    #expect(output.allSatisfy { abs($0 - 0.05) < 0.00001 })
    lab_voice_enable(voice, 0)
    let (records, lost) = timingTake(voice)
    #expect(lost == 0 && records.count == 2)
    if records.count == 2 {
        #expect(records[0].position == 0 && records[1].position == 1)
        #expect(records[0].epoch == records[1].epoch)
        #expect(records[0].weight == 1 && records[0].offset == 0)
        #expect(records[1].weight > 0 && records[1].weight < 1 && records[1].offset == 1)
        #expect(records[1].capture == 11 && records[1].delivery == 21 && records[1].enqueue == 31)
        #expect(records[1].unit == 40 && records[1].commit == 50 && records[1].rate_scalar == 1)
    }
}

@Test func t50TimingCloseRejectsAndCountsSaturation() throws {
    let voice = try #require(lab_voice_create(24_000, 24_000, 2))
    let sink = try #require(lab_silence_test_create_with_rate(1, 2048, 0, 24_000))
    defer { lab_silence_destroy(sink); lab_voice_release(voice) }
    #expect(lab_voice_prepare_timing(voice, 2) == 1)
    #expect(lab_silence_attach_voice(sink, voice) == 0)
    lab_voice_enable(voice, 1)
    #expect(timingPush(voice, 1) == 1)
    #expect(timingPush(voice, 1) == 1)
    #expect(timingPush(voice, 1200) == 1)
    #expect(timingRender(sink, 8, close: true).allSatisfy { $0 == 0 })
    let (records, lost) = timingTake(voice)
    #expect(records.count == 2 && lost == 1)
    #expect(records.allSatisfy { $0.commit == 0 })
    #expect(timingPush(voice, 1) == 0)
}

@Test func t50TimingShiftAndRestartDiscardOldProvenance() throws {
    let voice = try #require(lab_voice_create(24_000, 24_000, 2))
    let sink = try #require(lab_silence_test_create_with_rate(1, 4096, 0, 24_000))
    defer { lab_silence_destroy(sink); lab_voice_release(voice) }
    #expect(lab_voice_prepare_timing(voice, 8) == 1)
    #expect(lab_silence_attach_voice(sink, voice) == 0)
    #expect(lab_voice_enable_shifted(voice) == 2400)
    #expect(timingPush(voice, 2400) == 1)
    #expect(timingRender(sink, 1200).allSatisfy { $0 == 0 })
    lab_voice_enable(voice, 0)
    let (first, _) = timingTake(voice)
    #expect(first.count == 1 && first[0].commit == 0 && first[0].delay_frames == 2400)
    lab_voice_enable(voice, 1)
    #expect(timingPush(voice, 1200, capture: 99) == 1)
    let audio = timingRender(sink, 8, unit: 70, commit: 80)
    #expect(audio.allSatisfy { abs($0 - 0.05) < 0.00001 })
    lab_voice_enable(voice, 0)
    let (second, _) = timingTake(voice)
    #expect(second.count == 1)
    if let record = second.first {
        #expect(record.capture == 99 && record.commit == 80 && record.unit == 70)
        #expect(record.delay_frames == 0 && record.offset == 0)
    }
}

@Test func t50TimingOverflowAndUnderflowLeaveUnmatchedTags() throws {
    let voice = try #require(lab_voice_create(24_000, 24_000, 2))
    let sink = try #require(lab_silence_test_create_with_rate(1, 4096, 0, 24_000))
    defer { lab_silence_destroy(sink); lab_voice_release(voice) }
    #expect(lab_voice_prepare_timing(voice, 8) == 1)
    #expect(lab_silence_attach_voice(sink, voice) == 0)
    lab_voice_enable(voice, 1)
    #expect(timingPush(voice, 1200) == 1)
    #expect(timingPush(voice, 3000) == 0)
    #expect(timingRender(sink, 8).allSatisfy { $0 == 0 })
    #expect(timingPush(voice, 1200, capture: 12) == 1)
    let audio = timingRender(sink, 1600)
    #expect(audio[0] > 0 && audio.last == 0)
    lab_voice_enable(voice, 0)
    let (records, lost) = timingTake(voice)
    #expect(records.count == 2 && lost == 0)
    if records.count == 2 {
        #expect(records[0].commit == 0)
        #expect(records[1].capture == 12 && records[1].commit == 50 && records[1].offset == 0)
    }
}

@Test func t50TimingDownsamplingSkipsZeroWeightMarker() throws {
    let voice = try #require(lab_voice_create(48_000, 16_000, 2))
    let sink = try #require(lab_silence_test_create_with_rate(1, 128, 0, 16_000))
    defer { lab_silence_destroy(sink); lab_voice_release(voice) }
    #expect(lab_voice_prepare_timing(voice, 4) == 1)
    #expect(lab_silence_attach_voice(sink, voice) == 0)
    lab_voice_enable(voice, 1)
    #expect(timingPush(voice, 1) == 1)
    #expect(timingPush(voice, 1) == 1)
    #expect(timingPush(voice, 2000) == 1)
    #expect(timingRender(sink, 8).allSatisfy { abs($0 - 0.05) < 0.00001 })
    lab_voice_enable(voice, 0)
    let (records, _) = timingTake(voice)
    #expect(records.count == 3)
    if records.count == 3 {
        #expect(records[0].commit == 50 && records[0].weight == 1)
        #expect(records[1].position == 1 && records[1].commit == 0)
        #expect(records[2].position == 2 && records[2].commit == 0)
    }
}

@Test func t50TimingShiftCarriesMarkerAcrossQueueAndDelayWrap() throws {
    let voice = try #require(lab_voice_create(24_000, 24_000, 2))
    let sink = try #require(lab_silence_test_create_with_rate(1, 1200, 0, 24_000))
    defer { lab_silence_destroy(sink); lab_voice_release(voice) }
    #expect(lab_voice_prepare_timing(voice, 8) == 1)
    #expect(lab_silence_attach_voice(sink, voice) == 0)
    #expect(lab_voice_enable_shifted(voice) == 2400)
    #expect(timingPush(voice, 2400) == 1)
    #expect(timingRender(sink, 1000).allSatisfy { $0 == 0 })
    #expect(timingPush(voice, 1000, capture: 11) == 1)
    #expect(timingRender(sink, 1000).allSatisfy { $0 == 0 })
    #expect(timingPush(voice, 1000, capture: 12) == 1)
    let output = timingRender(sink, 1000, unit: 90, commit: 100)
    #expect(output.prefix(400).allSatisfy { $0 == 0 })
    #expect(output.dropFirst(400).allSatisfy { abs($0 - 0.05) < 0.00001 })
    lab_voice_enable(voice, 0)
    let (records, _) = timingTake(voice)
    #expect(records.count == 3)
    if let first = records.first {
        #expect(first.commit == 100 && first.unit == 90 && first.offset == 400)
        #expect(first.weight == 1 && first.delay_frames == 2400)
    }
}

@Test func t50TimingBudgetKeepsOnlyRenderedPrefix() throws {
    let voice = try #require(lab_voice_create(24_000, 24_000, 4.0 / 24_000.0))
    let sink = try #require(lab_silence_test_create_with_rate(1, 128, 0, 24_000))
    defer { lab_silence_destroy(sink); lab_voice_release(voice) }
    #expect(lab_voice_prepare_timing(voice, 4) == 1)
    #expect(lab_silence_attach_voice(sink, voice) == 0)
    lab_voice_enable(voice, 1)
    #expect(timingPush(voice, 10) == 1)
    #expect(timingPush(voice, 1200) == 1)
    let output = timingRender(sink, 8)
    #expect(output.prefix(4).allSatisfy { abs($0 - 0.05) < 0.00001 })
    #expect(output.dropFirst(4).allSatisfy { $0 == 0 })
    lab_voice_enable(voice, 0)
    let (records, _) = timingTake(voice)
    #expect(records.count == 2)
    if records.count == 2 {
        #expect(records[0].commit == 50 && records[0].offset == 0)
        #expect(records[1].commit == 0)
    }
}

private struct DriftMatch {
    let offset: UInt32
    let commit: UInt64
    let weight: Double
    let sample: Float
}

private struct DriftOracle {
    var positions: Set<UInt64> = []
    var cursor: UInt64 = 0
    var fraction = 0.0
    var expected: [UInt64: DriftMatch] = [:]

    mutating func record(audio: [Float], step: Double, commit: UInt64) {
        for offset in audio.indices {
            for (position, weight) in [(cursor, 1 - fraction), (cursor + 1, fraction)] {
                if positions.contains(position), weight > 0, expected[position] == nil {
                    expected[position] = DriftMatch(
                        offset: UInt32(offset), commit: commit, weight: weight, sample: audio[offset])
                }
            }
            fraction += step
            let advance = UInt64(fraction)
            cursor += advance
            fraction -= Double(advance)
        }
    }
}

@Test func t50TimingTracksDriftAcrossQueueWraps() throws {
    let voice = try #require(lab_voice_create(24_000, 24_000, 3))
    let sink = try #require(lab_silence_test_create_with_rate(1, 2000, 0, 24_000))
    defer { lab_silence_destroy(sink); lab_voice_release(voice) }
    #expect(lab_voice_prepare_timing(voice, 32) == 1)
    #expect(lab_silence_attach_voice(sink, voice) == 0)
    lab_voice_enable(voice, 1)
    var activeCount: UInt32 = 0
    var activeLost: UInt64 = 0
    #expect(lab_voice_take_timing(voice, &activeCount, &activeLost) == nil)

    var write: UInt64 = 0
    var oracle = DriftOracle()
    func pushImpulse(_ count: Int) {
        var samples = [Float](repeating: 0.2, count: count)
        samples[0] = 0.3
        oracle.positions.insert(write)
        let result = samples.withUnsafeBytes {
            lab_voice_push_timed(voice, $0.baseAddress, UInt32(count), 1, 10, 20, 30)
        }
        #expect(result == 1)
        write += UInt64(count)
    }

    pushImpulse(2600)
    for cycle in 0..<12 {
        var snapshot = LabVoiceSnapshot()
        lab_voice_snapshot(voice, &snapshot)
        let ppm = min(2000.0, max(-2000.0, (Double(snapshot.queued_frames) - 960) * 2000 / 960))
        let step = 1 + ppm / 1_000_000
        let commit = UInt64(100 + cycle)
        let audio = timingRender(sink, 2000, unit: 90, commit: commit)
        oracle.record(audio: audio, step: step, commit: commit)
        if cycle < 11 {
            // Switching between 2001 and 1999 frames represents +500 and -500 ppm
            // relative to the 2000-frame output callbacks.
            pushImpulse(cycle < 6 ? 2001 : 1999)
        }
    }
    lab_voice_enable(voice, 0)
    let (records, lost) = timingTake(voice)
    #expect(lost == 0 && records.count == 12 && oracle.expected.count >= 10)
    for record in records {
        if let match = oracle.expected[record.position] {
            #expect(record.commit == match.commit && record.offset == match.offset)
            #expect(abs(record.weight - match.weight) < 0.000000001)
            #expect(abs(Double(match.sample) - (0.05 + 0.025 * match.weight)) < 0.000002)
        } else {
            #expect(record.commit == 0)
        }
    }
}
