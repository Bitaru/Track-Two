import AudioToolbox
import CoreMedia
import Foundation
import RealtimeCore
import Testing

@testable import LabControl

enum T50Schedule {
    private enum ProbeError: Error {
        case invalidSchedule, setup, callback, notQuiescent, timing
    }

    private struct Report: Encodable {
        let timing: VoiceTiming
        let stats: VoiceStats
    }

    private static func ticks(_ microseconds: Int) throws -> UInt64 {
        guard microseconds > 0, let value = UInt64(exactly: microseconds),
            value <= UInt64.max / 1_000
        else { throw ProbeError.invalidSchedule }
        let result = AudioConvertNanosToHostTime(value * 1_000)
        guard result > 0 else { throw ProbeError.invalidSchedule }
        return result
    }

    private static func render(
        sink: OpaquePointer, output: inout [Float], commit: Int, unit: Int
    ) throws {
        var time = AudioTimeStamp()
        time.mHostTime = try ticks(unit)
        time.mRateScalar = 1
        time.mFlags = [.hostTimeValid, .rateScalarValid]
        let commitTicks = try ticks(commit)
        var list = AudioBufferList()
        var flags: UInt32 = 0
        let status = output.withUnsafeMutableBytes { bytes in
            list.mNumberBuffers = 1
            list.mBuffers = AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            return lab_silence_test_render_timed(
                sink, &list, MemoryLayout<AudioBufferList>.size, 480, &flags, &time, commitTicks, 0)
        }
        guard status == 0 else { throw ProbeError.callback }
    }

    private static func schedule(
        index: Int, previous: (commit: Int, unit: Int), offsets: (Int) -> (commitUS: Int, unitUS: Int)
    ) throws -> (commit: Int, unit: Int) {
        let base = 1_020_000 + index * 20_000
        let offset = offsets(index)
        guard offset.commitUS > -20_000, offset.commitUS < 20_000 else {
            throw ProbeError.invalidSchedule
        }
        let (commit, commitOverflow) = base.addingReportingOverflow(offset.commitUS)
        let (unit, unitOverflow) = base.addingReportingOverflow(offset.unitUS)
        guard !commitOverflow, !unitOverflow, commit > previous.commit, unit > previous.unit,
            commit > 0, unit > 0
        else { throw ProbeError.invalidSchedule }
        return (commit, unit)
    }

    private static func drive(
        lane: VoiceLane, sink: OpaquePointer, blocks: Int, renderFirstOnTie: Bool,
        offsets: (Int) -> (commitUS: Int, unitUS: Int)
    ) throws {
        let input = [Float](repeating: 0.2, count: 480)
        var output = [Float](repeating: 0, count: 960)
        var inputIndex = 0
        var renderIndex = 0
        var previous = (commit: 0, unit: 0)
        var nextRender: (commit: Int, unit: Int)?
        while inputIndex < blocks || renderIndex < blocks {
            if nextRender == nil && renderIndex < blocks {
                nextRender = try schedule(index: renderIndex, previous: previous, offsets: offsets)
            }
            let enqueue = 1_020_000 + inputIndex * 20_000
            let renderNow: Bool
            if let nextRender {
                renderNow =
                    inputIndex == blocks || nextRender.commit < enqueue
                    || (renderFirstOnTie && nextRender.commit == enqueue)
            } else {
                renderNow = false
            }
            if renderNow, let renderEvent = nextRender {
                try render(sink: sink, output: &output, commit: renderEvent.commit, unit: renderEvent.unit)
                previous = renderEvent
                renderIndex += 1
                nextRender = nil
            } else {
                let delivery = try ticks(enqueue)
                let capture = try ticks(enqueue - 20_000)
                let status = input.withUnsafeBytes {
                    lab_voice_push_timed(lane.handle, $0.baseAddress, 480, 1, capture, delivery, delivery)
                }
                guard status == 1 else { throw ProbeError.callback }
                inputIndex += 1
            }
        }
    }

    static func run(
        blocks: Int = 750, renderFirstOnTie: Bool = false,
        offsets: (Int) -> (commitUS: Int, unitUS: Int)
    ) throws -> (timing: VoiceTiming, stats: VoiceStats) {
        guard (1...65_536).contains(blocks) else { throw ProbeError.invalidSchedule }
        let lane = try VoiceLane(
            inputRate: 24_000, outputRate: 24_000,
            limitSeconds: Double(blocks) * 0.02 + 1)
        guard lab_voice_prepare_timing(lane.handle, UInt32(blocks)) == 1,
            let sink = lab_silence_test_create_with_rate(2, 480, 0, 24_000)
        else {
            throw ProbeError.setup
        }
        defer { lab_silence_destroy(sink) }
        guard lab_silence_attach_voice(sink, lane.handle) == 0 else { throw ProbeError.setup }
        lane.enable(true)
        defer { lane.enable(false) }
        try drive(lane: lane, sink: sink, blocks: blocks, renderFirstOnTie: renderFirstOnTie, offsets: offsets)
        lane.enable(false)
        guard lane.quiescent() else { throw ProbeError.notQuiescent }
        guard let timing = VoiceTiming.take(lane) else { throw ProbeError.timing }
        return (timing, lane.snapshot())
    }

    static func emit(_ label: String, _ result: (timing: VoiceTiming, stats: VoiceStats)) throws {
        guard ProcessInfo.processInfo.environment["INTERCOM_SCHEDULE_REPORT"] == "1" else { return }
        let data = try JSONEncoder().encode(Report(timing: result.timing, stats: result.stats))
        guard let json = String(data: data, encoding: .utf8) else { throw ProbeError.timing }
        print("T50Schedule \(label) \(json)")
    }
}

private typealias ScheduleResult = (timing: VoiceTiming, stats: VoiceStats)

private func t50ScheduleRun(_ offset: Int, renderFirst: Bool = false, label: String) throws -> ScheduleResult {
    let result = try T50Schedule.run(renderFirstOnTie: renderFirst) { _ in
        (offset, offset + 20_000)
    }
    try T50Schedule.emit(label, result)
    let timing = result.timing
    let stats = result.stats
    #expect(stats.acceptedFrames == 750 * 480)
    #expect(stats.renderedFrames == 750 * 480)
    #expect(stats.underflows == 0 && stats.overflows == 0)
    #expect(stats.droppedFrames == 0 && stats.discontinuities == 0 && !stats.invalidated)
    #expect(timing.tracked == 750 && timing.lost == 0)
    #expect(timing.matched >= 746 && timing.matched < timing.tracked)
    #expect(timing.missingCapture == 0 && timing.missingUnit == 0)
    #expect(timing.enqueueToCommit.count == timing.matched)
    #expect(timing.captureToUnit.count == timing.matched)
    return result
}

private func t50ScheduleCompare(_ first: ScheduleResult, _ second: ScheduleResult, shiftMS: Double) throws {
    #expect(first.stats == second.stats)
    #expect(first.timing.matched == second.timing.matched)
    let commitShift =
        try #require(second.timing.enqueueToCommit.medianMS)
        - #require(first.timing.enqueueToCommit.medianMS)
    let unitShift =
        try #require(second.timing.captureToUnit.medianMS)
        - #require(first.timing.captureToUnit.medianMS)
    #expect(abs(commitShift - shiftMS) < 0.001)
    #expect(abs(unitShift - shiftMS) < 0.001)
}

@Test func t50TimingScheduleUniformSweep() throws {
    var negative: ScheduleResult?
    var tie: ScheduleResult?
    for milliseconds in -19...0 {
        let offset = milliseconds * 1_000
        let result = try t50ScheduleRun(offset, label: "phase_\(offset)")
        if let negative, offset < 0 {
            try t50ScheduleCompare(negative, result, shiftMS: Double(offset + 19_000) / 1_000)
        } else if offset < 0 {
            negative = result
        } else {
            tie = result
        }
    }
    let before = try t50ScheduleRun(-1, label: "phase_-1")
    let after = try t50ScheduleRun(1, label: "phase_1")
    let renderFirst = try t50ScheduleRun(0, renderFirst: true, label: "tie_render_first")
    try t50ScheduleCompare(try #require(negative), before, shiftMS: 18.999)
    try t50ScheduleCompare(before, renderFirst, shiftMS: 0.001)
    let inputFirst = try #require(tie)
    try t50ScheduleCompare(inputFirst, after, shiftMS: 0.001)
    let beforeCommit = try #require(before.timing.enqueueToCommit.medianMS)
    let tieCommit = try #require(inputFirst.timing.enqueueToCommit.medianMS)
    let beforeUnit = try #require(before.timing.captureToUnit.medianMS)
    let tieUnit = try #require(inputFirst.timing.captureToUnit.medianMS)
    #expect(abs(beforeCommit - tieCommit - 19.999) < 0.001)
    #expect(abs(beforeUnit - tieUnit - 19.999) < 0.001)
}
