import AudioToolbox
import CoreMedia
import Foundation
import RealtimeCore
import Testing

@testable import LabControl

private func t50Ticks(_ milliseconds: UInt64) -> UInt64 {
    AudioConvertNanosToHostTime(milliseconds * 1_000_000)
}

private enum TimingFault {
    case none, futureCapture, repeatedCapture, repeatedUnit

    func captureTime(_ normal: UInt64, base: UInt64, block: Int) -> UInt64 {
        guard block == 12 else { return normal }
        switch self {
        case .futureCapture: return base + 10_000
        case .repeatedCapture: return base - 20
        default: return normal
        }
    }
}

private func t50TimingRun(
    phase: UInt64 = 0, shifted: Bool = false, capacity: UInt32 = 128,
    timestampFlags: AudioTimeStampFlags = [.hostTimeValid, .rateScalarValid],
    captureMissing: Bool = false, reverse: Bool = false, backstepCapture: Bool = false, scalar: Double = 1.25,
    fault: TimingFault = .none
) throws -> (VoiceTiming, VoiceStats) {
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_voice_prepare_timing(lane.handle, capacity) == 1)
    let sink = try #require(lab_silence_test_create_with_rate(1, 960, 0, 48_000))
    defer { lab_silence_destroy(sink) }
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    if shifted { #expect(lane.enableShifted() == 4800) } else { lane.enable(true) }
    let input = [Float](repeating: 0.2, count: 960)
    var output = [Float](repeating: 0, count: 960)
    var list = AudioBufferList()
    var flags: UInt32 = 0
    for block in 0..<25 {
        let base = UInt64(1000 + block * 20)
        let normalCapture = backstepCapture && block == 12 ? base - 25 : base + (reverse ? 10 : 0)
        let captureMS = fault.captureTime(normalCapture, base: base, block: block)
        let capture = captureMissing ? 0 : t50Ticks(captureMS)
        let result = input.withUnsafeBytes {
            lab_voice_push_timed(lane.handle, $0.baseAddress, 960, 1, capture,
                                 t50Ticks(base + 5), t50Ticks(base + 7))
        }
        #expect(result == 1)
        var time = AudioTimeStamp()
        time.mHostTime = t50Ticks(base + 7 + phase - (block == 12 && fault == .repeatedUnit ? 20 : 0))
        time.mRateScalar = scalar
        time.mFlags = timestampFlags
        let status = output.withUnsafeMutableBytes { bytes in
            list.mNumberBuffers = 1
            list.mBuffers = AudioBuffer(
                mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            return lab_silence_test_render_timed(
                sink, &list, MemoryLayout<AudioBufferList>.size, 960, &flags, &time,
                t50Ticks(base + 7 + phase), 0)
        }
        #expect(status == 0)
    }
    lane.enable(false)
    #expect(lane.quiescent())
    return (try #require(VoiceTiming.take(lane)), lane.snapshot())
}

@Test func t50TimingRenderPhaseChangesUnitTimeWithoutChangingCounters() throws {
    let (early, earlyStats) = try t50TimingRun()
    let (late, lateStats) = try t50TimingRun(phase: 19)
    #expect(earlyStats == lateStats)
    #expect(early.matched > 0 && early.matched == late.matched)
    let first = try #require(early.captureToUnit.medianMS)
    let second = try #require(late.captureToUnit.medianMS)
    #expect(abs(second - first - 19) < 0.001)
    #expect(abs((try #require(early.captureToDelivery.medianMS)) - 5) < 0.001)
    #expect(abs((try #require(early.deliveryToEnqueue.medianMS)) - 2) < 0.001)
    #expect(early.enqueueToCommit.count > 0)
    let earlyCommit = try #require(early.enqueueToCommit.medianMS)
    let lateCommit = try #require(late.enqueueToCommit.medianMS)
    #expect(abs(lateCommit - earlyCommit - 19) < 0.001)
    #expect(early.captureToUnit.count > 0)
    #expect(try #require(early.outputSchedule) == #require(late.outputSchedule))
}

@Test func t50TimingUnitUsesFrameOffsetAndRateScalar() throws {
    let (nominal, nominalStats) = try t50TimingRun(scalar: 1)
    let (scaled, scaledStats) = try t50TimingRun(scalar: 1.25)
    #expect(nominalStats == scaledStats)
    #expect(nominal.captureToUnit.count > 0 && nominal.captureToUnit.count == scaled.captureToUnit.count)
    let nominalMedian = try #require(nominal.captureToUnit.medianMS)
    let scaledMedian = try #require(scaled.captureToUnit.medianMS)
    #expect(abs(nominalMedian - scaledMedian) > 0.00001)
    #expect(nominal.enqueueToCommit == scaled.enqueueToCommit)
    let nominalSchedule = try #require(nominal.outputSchedule)
    let scaledSchedule = try #require(scaled.outputSchedule)
    #expect(nominalSchedule.commitToBufferStart == scaledSchedule.commitToBufferStart)
    #expect(try #require(scaledSchedule.frameOffset.medianMS) > #require(nominalSchedule.frameOffset.medianMS))
    #expect(try #require(scaledSchedule.commitToFrame.medianMS) > #require(nominalSchedule.commitToFrame.medianMS))
}

@Test func t50TimingShiftedPilotAndLostTags() throws {
    let (normal, _) = try t50TimingRun(capacity: 1)
    let (shifted, _) = try t50TimingRun(shifted: true, capacity: 1)
    #expect(normal.tracked == 1 && shifted.tracked == 1)
    #expect(normal.lost > 0 && shifted.lost > 0)
    #expect(normal.delayFrames == 0 && shifted.delayFrames == 4800)
    let normalMedian = try #require(normal.captureToUnit.medianMS)
    let shiftedMedian = try #require(shifted.captureToUnit.medianMS)
    #expect(abs(shiftedMedian - normalMedian - 100) < 0.1)
    let normalSchedule = try #require(normal.outputSchedule)
    let shiftedSchedule = try #require(shifted.outputSchedule)
    #expect(normalSchedule.commitToFrame.count == normal.matched - normal.missingUnit)
    #expect(shiftedSchedule.commitToFrame.count == shifted.matched - shifted.missingUnit)
}

@Test func t50TimingInvalidTimestampsStayMissing() throws {
    let (invalid, _) = try t50TimingRun(timestampFlags: [])
    #expect(invalid.matched > 0 && invalid.missingUnit > 0)
    #expect(invalid.captureToUnit.count == 0 && invalid.captureToUnit.medianMS == nil)
    #expect(invalid.enqueueToCommit.count > 0)
    let invalidSchedule = try #require(invalid.outputSchedule)
    #expect(invalidSchedule.commitToBufferStart.count == 0)
    #expect(invalidSchedule.frameOffset.medianMS == nil && invalidSchedule.commitToFrame.p95MS == nil)
    let (missing, _) = try t50TimingRun(captureMissing: true)
    #expect(missing.missingCapture == missing.tracked)
    #expect(missing.captureToDelivery.count == 0 && missing.captureToUnit.count == 0)
    #expect(missing.deliveryToEnqueue.count > 0)
    #expect(missing.enqueueToUnit.count > 0 && missing.enqueueToCommit.count > 0)
    #expect(try #require(missing.outputSchedule).commitToFrame.count == missing.matched - missing.missingUnit)
    let (reversed, _) = try t50TimingRun(reverse: true)
    #expect(reversed.captureToDelivery.count == 0 && reversed.captureToUnit.count == 0)
    #expect(reversed.deliveryToEnqueue.count > 0 && reversed.enqueueToCommit.count > 0)
    let (normal, _) = try t50TimingRun()
    let (backward, _) = try t50TimingRun(backstepCapture: true)
    #expect(backward.captureToDelivery.count == normal.captureToDelivery.count - 1)
    #expect(backward.captureToUnit.count == normal.captureToUnit.count - 1)
    #expect(backward.enqueueToCommit == normal.enqueueToCommit)
    let (hostOnly, _) = try t50TimingRun(timestampFlags: [.hostTimeValid])
    #expect(hostOnly.captureToUnit.count > 0)
    #expect(hostOnly.captureToUnit.count < normal.captureToUnit.count)
    #expect(hostOnly.enqueueToCommit == normal.enqueueToCommit)
    let hostSchedule = try #require(hostOnly.outputSchedule)
    #expect(hostSchedule.frameOffset.count == hostOnly.matched - hostOnly.missingUnit)
    #expect(hostSchedule.frameOffset.medianMS == 0 && hostSchedule.frameOffset.p95MS == 0)
}

@Test func t50TimingMalformedSequencesRecoverWithoutChangingQueueMetrics() throws {
    let (normal, stats) = try t50TimingRun()
    for fault in [TimingFault.futureCapture, .repeatedCapture] {
        let (invalid, invalidStats) = try t50TimingRun(fault: fault)
        #expect(invalidStats == stats)
        #expect(invalid.missingCapture == normal.missingCapture + 1)
        #expect(invalid.captureToDelivery.count == normal.captureToDelivery.count - 1)
        #expect(invalid.captureToUnit.count == normal.captureToUnit.count - 1)
        #expect(invalid.deliveryToEnqueue == normal.deliveryToEnqueue)
        #expect(invalid.enqueueToCommit == normal.enqueueToCommit)
        #expect(invalid.enqueueToUnit == normal.enqueueToUnit)
    }
    let (repeated, repeatedStats) = try t50TimingRun(fault: .repeatedUnit)
    #expect(repeatedStats == stats)
    #expect(repeated.missingUnit == normal.missingUnit + 1)
    #expect(repeated.captureToUnit.count == normal.captureToUnit.count - 1)
    #expect(repeated.enqueueToUnit.count == normal.enqueueToUnit.count - 1)
    #expect(repeated.captureToDelivery == normal.captureToDelivery)
    #expect(repeated.enqueueToCommit == normal.enqueueToCommit)
    #expect(
        try #require(repeated.outputSchedule).commitToFrame.count
            == #require(normal.outputSchedule).commitToFrame.count - 1)
}

@Test func t50TimingRepeatedCaptureInSameRenderCallback() throws {
    let lane = try VoiceLane(inputRate: 24_000, outputRate: 24_000, limitSeconds: 2)
    #expect(lab_voice_prepare_timing(lane.handle, 4) == 1)
    let sink = try #require(lab_silence_test_create_with_rate(1, 100, 0, 24_000))
    defer { lab_silence_destroy(sink) }
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    lane.enable(true)
    for count in [10, 1200] {
        let input = [Float](repeating: 0.2, count: count)
        let accepted = input.withUnsafeBytes {
            lab_voice_push_timed(
                lane.handle, $0.baseAddress, UInt32(count), 1,
                t50Ticks(1000), t50Ticks(1005), t50Ticks(1007))
        }
        #expect(accepted == 1)
    }
    var output = [Float](repeating: 0, count: 100)
    var list = AudioBufferList()
    var flags: UInt32 = 0
    var time = AudioTimeStamp()
    time.mHostTime = t50Ticks(1010)
    time.mRateScalar = 1
    time.mFlags = [.hostTimeValid, .rateScalarValid]
    let status = output.withUnsafeMutableBytes { bytes in
        list.mNumberBuffers = 1
        list.mBuffers = AudioBuffer(
            mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        return lab_silence_test_render_timed(
            sink, &list, MemoryLayout<AudioBufferList>.size, 100, &flags, &time, t50Ticks(1012), 0)
    }
    #expect(status == 0)
    lane.enable(false)
    #expect(lane.quiescent())
    let timing = try #require(VoiceTiming.take(lane))
    #expect(timing.matched == 2)
    #expect(timing.missingCapture == 1 && timing.missingUnit == 0)
    #expect(timing.captureToUnit.count == 1 && timing.enqueueToUnit.count == 2)
    let schedule = try #require(timing.outputSchedule)
    #expect(schedule.commitToBufferStart.count == 2 && schedule.frameOffset.count == 2)
    #expect(schedule.commitToFrame.count == 2)
    #expect(abs((try #require(schedule.commitToBufferStart.medianMS)) + 2) < 0.001)
    #expect(abs((try #require(schedule.commitToBufferStart.p95MS)) + 2) < 0.001)
    #expect(try #require(schedule.frameOffset.p95MS) > #require(schedule.frameOffset.medianMS))
    #expect(try #require(schedule.commitToFrame.medianMS) > #require(schedule.commitToBufferStart.medianMS))
    #expect(try #require(schedule.commitToFrame.p95MS) < 0)
}

@Test func t50TimingClockConversionRejectsInvalidInputs() {
    let host = CMClockGetHostTimeClock()
    #expect(voiceCaptureHostTime(.invalid, clock: host) == 0)
    #expect(voiceCaptureHostTime(.indefinite, clock: host) == 0)
    #expect(voiceCaptureHostTime(CMTime(value: 1, timescale: 1), clock: nil) == 0)
    #expect(voiceCaptureHostTime(CMTime(value: -1, timescale: 1), clock: host) == 0)
    #expect(voiceCaptureHostTime(CMTime(value: 1, timescale: 1, flags: .valid, epoch: 1), clock: host) == 0)
    #expect(voiceCaptureHostTime(CMTime(value: 1, timescale: 1), clock: host) == t50Ticks(1000))
}

@Test func t50TimingEvidenceContainsNoSamplesOrClockValues() throws {
    let (timing, _) = try t50TimingRun()
    let text = try #require(String(data: JSONEncoder().encode(timing), encoding: .utf8))
    for forbidden in [
        "position", "epoch", "capture\"", "delivery\"", "enqueue\"", "commit\"", "unit\"",
        "weight", "rateScalar", "samples", "speech", "pcm"
    ] {
        #expect(!text.contains(forbidden))
    }
    let decoded = try JSONDecoder().decode(VoiceTiming.self, from: Data(text.utf8))
    #expect(decoded == timing)
    var object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    object.removeValue(forKey: "outputSchedule")
    let legacy = try JSONDecoder().decode(VoiceTiming.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(legacy.outputSchedule == nil)
    #expect(legacy.valid(delay: legacy.delayFrames, acceptedFrames: UInt64(legacy.tracked) + legacy.lost))
}

@Test func t50TimingScheduleValidationRejectsInvalidAggregates() throws {
    let (timing, _) = try t50TimingRun()
    let data = try JSONEncoder().encode(timing)
    let original = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    var schedule = try #require(original["outputSchedule"] as? [String: Any])
    var offset = try #require(schedule["frameOffset"] as? [String: Any])
    offset["count"] = timing.matched - timing.missingUnit + 1
    schedule["frameOffset"] = offset
    var object = original
    object["outputSchedule"] = schedule
    let badCount = try JSONDecoder().decode(VoiceTiming.self, from: JSONSerialization.data(withJSONObject: object))
    let accepted = UInt64(timing.tracked) + timing.lost
    #expect(!badCount.valid(delay: timing.delayFrames, acceptedFrames: accepted))

    schedule = try #require(original["outputSchedule"] as? [String: Any])
    var frame = try #require(schedule["commitToFrame"] as? [String: Any])
    frame["medianMS"] = -1_000_000.0
    schedule["commitToFrame"] = frame
    object["outputSchedule"] = schedule
    let badOrder = try JSONDecoder().decode(VoiceTiming.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(!badOrder.valid(delay: timing.delayFrames, acceptedFrames: accepted))
}
