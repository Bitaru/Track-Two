import Testing

@testable import LabControl

private func t50TimingScheduleOutput(
    _ result: (timing: VoiceTiming, stats: VoiceStats), blocks: Int
) throws -> VoiceTiming.OutputSchedule {
    let timing = result.timing
    let schedule = try #require(timing.outputSchedule)
    #expect(timing.tracked == blocks && timing.lost == 0)
    #expect(timing.matched > 0 && timing.tracked - timing.matched <= 3)
    #expect(timing.missingCapture == 0 && timing.missingUnit == 0)
    #expect(schedule.commitToBufferStart.count == timing.matched - timing.missingUnit)
    #expect(schedule.frameOffset.count == timing.matched - timing.missingUnit)
    #expect(schedule.commitToFrame.count == timing.matched - timing.missingUnit)
    #expect(result.stats.underflows == 0 && result.stats.overflows == 0)
    #expect(result.stats.droppedFrames == 0 && result.stats.discontinuities == 0)
    return schedule
}

@Test func t50TimingScheduleOneWayAndClockControls() throws {
    // Rounded one-way enqueue-to-commit medians minus the 40 ms queue target.
    // These are schedule inputs, not expected hardware results.
    let controlAB = try T50Schedule.run { _ in (-4_083, 15_917) }
    let controlBA = try T50Schedule.run { _ in (-11_232, 8_768) }
    // Move commit only, keeping the AB output clock fixed.
    let commitOnly = try T50Schedule.run { _ in (-11_232, 15_917) }
    try T50Schedule.emit("control_ab", controlAB)
    try T50Schedule.emit("control_ba", controlBA)
    try T50Schedule.emit("control_commit_only", commitOnly)

    for result in [controlAB, controlBA, commitOnly] {
        #expect(result.timing.lost == 0)
        #expect(result.timing.missingCapture == 0 && result.timing.missingUnit == 0)
        #expect(result.stats.underflows == 0 && result.stats.overflows == 0)
        #expect(result.stats.droppedFrames == 0 && result.stats.discontinuities == 0)
        #expect(result.timing.matched > 0)
        #expect(result.timing.tracked - result.timing.matched <= 3)
    }
    #expect(
        controlAB.timing.tracked == controlBA.timing.tracked && controlBA.timing.tracked == commitOnly.timing.tracked)
    #expect(
        controlAB.timing.matched == controlBA.timing.matched && controlBA.timing.matched == commitOnly.timing.matched)

    let abCommit = try #require(controlAB.timing.enqueueToCommit.medianMS)
    let baCommit = try #require(controlBA.timing.enqueueToCommit.medianMS)
    let fixedUnitCommit = try #require(commitOnly.timing.enqueueToCommit.medianMS)
    let abUnit = try #require(controlAB.timing.captureToUnit.medianMS)
    let baUnit = try #require(controlBA.timing.captureToUnit.medianMS)
    let fixedUnit = try #require(commitOnly.timing.captureToUnit.medianMS)
    // All three schedules stay on the same side of the enqueue boundary.
    #expect(abs((abCommit - fixedUnitCommit) - 7.149) < 0.01)
    #expect(abs(baCommit - fixedUnitCommit) < 0.01)
    #expect(abs(abUnit - fixedUnit) < 0.01)
    #expect(abs((fixedUnit - baUnit) - 7.149) < 0.01)

    let scheduleAB = try t50TimingScheduleOutput(controlAB, blocks: 750)
    let scheduleBA = try t50TimingScheduleOutput(controlBA, blocks: 750)
    let commit = try t50TimingScheduleOutput(commitOnly, blocks: 750)
    #expect(abs(try #require(scheduleAB.commitToBufferStart.medianMS) - 20) < 0.001)
    #expect(abs(try #require(scheduleBA.commitToBufferStart.medianMS) - 20) < 0.001)
    #expect(abs(try #require(commit.commitToBufferStart.medianMS) - 27.149) < 0.001)
    #expect(scheduleAB.frameOffset == scheduleBA.frameOffset && scheduleAB.frameOffset == commit.frameOffset)
    #expect(scheduleAB.commitToFrame == scheduleBA.commitToFrame)
    #expect(
        abs(try #require(commit.commitToFrame.medianMS) - #require(scheduleAB.commitToFrame.medianMS) - 7.149) < 0.001)
    #expect(abs(try #require(commit.commitToFrame.p95MS) - #require(scheduleAB.commitToFrame.p95MS) - 7.149) < 0.001)
    try t50TimingScheduleUnitShiftAndLength(controlAB)
}

private func t50TimingScheduleUnitShiftAndLength(
    _ long: (timing: VoiceTiming, stats: VoiceStats)
) throws {
    let short = try T50Schedule.run(blocks: 100) { _ in (-4_083, 15_917) }
    let negative = try T50Schedule.run { _ in (-4_083, -9_083) }
    try T50Schedule.emit("ab_2s", short)
    try T50Schedule.emit("unit_negative", negative)

    let shortSchedule = try t50TimingScheduleOutput(short, blocks: 100)
    let longSchedule = try t50TimingScheduleOutput(long, blocks: 750)
    let negativeSchedule = try t50TimingScheduleOutput(negative, blocks: 750)
    #expect(long.stats == negative.stats)
    #expect(longSchedule.frameOffset == negativeSchedule.frameOffset)
    #expect(abs(try #require(shortSchedule.commitToBufferStart.medianMS) - 20) < 0.001)
    #expect(abs(try #require(longSchedule.commitToBufferStart.medianMS) - 20) < 0.001)
    #expect(abs(try #require(negativeSchedule.commitToBufferStart.medianMS) + 5) < 0.001)
    #expect(
        abs(
            try #require(negativeSchedule.commitToFrame.medianMS)
                - #require(longSchedule.commitToFrame.medianMS) + 25) < 0.001)
    #expect(
        abs(
            try #require(negativeSchedule.commitToFrame.p95MS)
                - #require(longSchedule.commitToFrame.p95MS) + 25) < 0.001)
    #expect(
        abs(
            try #require(shortSchedule.frameOffset.medianMS)
                - #require(longSchedule.frameOffset.medianMS)) > 0.1)
}

@Test func t50TimingSchedulePairedQuantiles() throws {
    // The marker offsets drift down as interpolation consumes the queue.
    // Raise the unit clock halfway through, while commit and queue stay fixed.
    let result = try T50Schedule.run(blocks: 100) { index in
        (-4_083, index < 50 ? 5_917 : 15_917)
    }
    try T50Schedule.emit("paired_step", result)
    let schedule = try t50TimingScheduleOutput(result, blocks: 100)
    let leadP95 = try #require(schedule.commitToBufferStart.p95MS)
    let offsetP95 = try #require(schedule.frameOffset.p95MS)
    let frameP95 = try #require(schedule.commitToFrame.p95MS)
    #expect(abs(leadP95 - 20) < 0.001)
    #expect(offsetP95 > 19)
    #expect(frameP95 > 38 && frameP95 < 40)
    #expect(leadP95 + offsetP95 - frameP95 > 0.1)
}

@Test func t50TimingScheduleAlternatingCommitJitter() throws {
    // Both runs use the same fixed output clock. The first stays before enqueue;
    // the second alternates across it. Each starts from an independent empty queue.
    let away = try T50Schedule.run { index in
        (index.isMultiple(of: 2) ? -4_500 : -3_500, 16_000)
    }
    let crossing = try T50Schedule.run { index in
        (index.isMultiple(of: 2) ? -500 : 500, 16_000)
    }
    try T50Schedule.emit("jitter_away", away)
    try T50Schedule.emit("jitter_crossing", crossing)

    for result in [away, crossing] {
        #expect(result.timing.lost == 0)
        #expect(result.timing.matched > 0)
        #expect(result.stats.overflows == 0 && result.stats.droppedFrames == 0)
    }
    let awayP95 = try #require(away.timing.enqueueToCommit.p95MS)
    let crossingP95 = try #require(crossing.timing.enqueueToCommit.p95MS)
    #expect(crossingP95 > awayP95 + 2)
}
