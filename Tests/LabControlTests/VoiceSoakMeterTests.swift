import Testing

@testable import LabControl

private func t50Stats(
    correction: Double = 0, peak: Double = 0.03125, underflows: UInt64 = 0,
    overflows: UInt64 = 0, queuedFrames: Int = 240
) -> VoiceStats {
    VoiceStats(
        inputRate: 24_000, outputRate: 24_000, correctionPPM: correction, peak: peak,
        acceptedFrames: 10_000, renderedFrames: 10_000, nonzeroFrames: 9_000,
        underflows: underflows, overflows: overflows, droppedFrames: 0, discontinuities: 0,
        queuedFrames: queuedFrames, highWaterFrames: 480, capacityFrames: 2_882, invalidated: false)
}

private func t50Observe(
    _ meter: inout VoiceSoakMeter, _ samples: [Float], frames: Int? = nil,
    stats: VoiceStats = t50Stats()
) {
    samples.withUnsafeBufferPointer {
        meter.observe($0, frames: frames ?? samples.count / 2, stats: stats)
    }
}

@Test func t50GapThresholdAndContiguousFrames() {
    var meter = VoiceSoakMeter(expected: 0.03125)
    t50Observe(&meter, [0.03125, 0.03125])
    t50Observe(&meter, [Float](repeating: 0, count: 2_400 * 2))
    var result = meter.finish()
    #expect(result.longestGapFrames == 2_400)
    #expect(!result.gapOver100ms)
    #expect(!result.finishedWithSignal)
    t50Observe(&meter, [0, 0, 0.03125, 0.03125])
    result = meter.finish()
    #expect(result.longestGapFrames == 2_401)
    #expect(result.gapOver100ms)
    #expect(result.finishedWithSignal)
    #expect(result.validSignalAndBounds)
    #expect(!result.stable)
}

@Test func t50SeparatedAndTrailingGaps() {
    var meter = VoiceSoakMeter(expected: 0.03125)
    t50Observe(&meter, [0.03125, 0.03125, 0, 0, 0, 0, 0.03125, 0.03125, 0, 0])
    t50Observe(&meter, [0, 0, 0, 0])
    let result = meter.finish()
    #expect(result.longestGapFrames == 3)
    #expect(!result.gapOver100ms)
    #expect(!result.finishedWithSignal)
    #expect(!result.stable)
}

@Test func t50PrimingAndSilentRun() {
    var meter = VoiceSoakMeter(expected: 0.03125)
    t50Observe(&meter, [0, 0, 0, 0, 0.03125, 0.03125])
    let result = meter.finish()
    #expect(result.primingFrames == 2)
    #expect(result.longestGapFrames == 0)
    #expect(result.finishedWithSignal)
    #expect(result.stable)
    var silent = VoiceSoakMeter(expected: 0.03125)
    t50Observe(&silent, [Float](repeating: 0, count: 100))
    let silence = silent.finish()
    #expect(silence.primingFrames == 50)
    #expect(silence.longestGapFrames == 0)
    #expect(!silence.finishedWithSignal)
    #expect(!silence.stable)
}

@Test func t50PartialAndMalformedBuffers() {
    var meter = VoiceSoakMeter(expected: 0.03125)
    t50Observe(&meter, [0.03125, 0.03125, -0.03125, -0.03125], frames: 1)
    #expect(meter.finish().stable)
    t50Observe(&meter, [0.03125], frames: 1)
    let result = meter.finish()
    #expect(result.wrongFrames > 0)
    #expect(!result.finishedWithSignal)
    #expect(!result.stable)
}

@Test func t50LeakageAndMixedChannelsAreWrong() {
    var positive = VoiceSoakMeter(expected: 0.03125)
    var negative = VoiceSoakMeter(expected: -0.03125)
    let signal: [Float] = [0.03125, 0.03125, -0.03125, -0.03125, 0.03125, -0.03125, 0.03125, 0]
    t50Observe(&positive, signal)
    t50Observe(&negative, signal)
    #expect(positive.finish().wrongFrames == 3)
    #expect(negative.finish().wrongFrames == 3)
    #expect(!positive.finish().stable)
    #expect(!negative.finish().stable)
}

@Test func t50RealLaneProducesStableSignal() throws {
    let lane = try VoiceLane(inputRate: 24_000, outputRate: 24_000, limitSeconds: 2)
    lane.enable(true)
    let input = [Float](repeating: 0.125, count: 800)
    #expect(input.withUnsafeBytes { lane.push($0.baseAddress!, frames: input.count, float32: true) })
    var output = [Float](repeating: 0, count: 200)
    #expect(
        output.withUnsafeMutableBufferPointer {
            lane.render($0.baseAddress!, frames: 100, channels: 2)
        } == 0)
    var meter = VoiceSoakMeter(expected: 0.03125)
    t50Observe(&meter, output, stats: lane.snapshot())
    #expect(output.allSatisfy { $0 == 0 })
    #expect(meter.finish().primingFrames == 100)
    #expect(!meter.finish().stable)

    let moreInput = [Float](repeating: 0.125, count: 400)
    #expect(moreInput.withUnsafeBytes { lane.push($0.baseAddress!, frames: moreInput.count, float32: true) })
    #expect(
        output.withUnsafeMutableBufferPointer {
            lane.render($0.baseAddress!, frames: 100, channels: 2)
        } == 1)
    t50Observe(&meter, output, stats: lane.snapshot())
    #expect(output.allSatisfy { $0 == 0.03125 })
    #expect(meter.finish().primingFrames == 100)
    #expect(meter.finish().stable)
}

@Test func t50CorrectionPeakAndDirectionalFault() {
    var healthy = VoiceSoakMeter(expected: 0.03125)
    var fault = VoiceSoakMeter(expected: -0.03125)
    t50Observe(&healthy, [0.03125, 0.03125], stats: t50Stats(correction: -1_500))
    t50Observe(&healthy, [0.03125, 0.03125], stats: t50Stats(correction: 500))
    t50Observe(&fault, [-0.03125, -0.03125], stats: t50Stats(underflows: 1))
    #expect(healthy.finish().maxCorrectionPPM == 1_500)
    #expect(healthy.finish().stable)
    #expect(!fault.finish().stable)
    #expect(fault.finish().validSignalAndBounds)
    #expect(fault.finish().stats.underflows == 1)
}

@Test func t50IncidentDoesNotHideLaterWrongSignalOrInvalidStats() {
    var wrong = VoiceSoakMeter(expected: 0.03125)
    t50Observe(&wrong, [0.03125, 0.03125])
    t50Observe(&wrong, [0, 0], stats: t50Stats(underflows: 1))
    t50Observe(&wrong, [-0.03125, -0.03125, 0.03125, 0.03125], stats: t50Stats(underflows: 1))
    #expect(!wrong.finish().validSignalAndBounds)
    #expect(!wrong.finish().stable)

    for badStats in [
        t50Stats(correction: .infinity, overflows: 1),
        t50Stats(peak: .nan, overflows: 1),
        t50Stats(overflows: 1, queuedFrames: 481)
    ] {
        var meter = VoiceSoakMeter(expected: 0.03125)
        t50Observe(&meter, [0.03125, 0.03125])
        t50Observe(&meter, [0.03125, 0.03125], stats: t50Stats(overflows: 1))
        #expect(meter.finish().validSignalAndBounds)
        #expect(!meter.finish().stable)
        t50Observe(&meter, [0.03125, 0.03125], stats: badStats)
        t50Observe(&meter, [0.03125, 0.03125], stats: t50Stats(overflows: 1))
        #expect(!meter.finish().validSignalAndBounds)
        #expect(!meter.finish().stable)
    }
}
