import Darwin
import Foundation
import RealtimeCore

struct VoiceTiming: Codable, Equatable, Sendable {
    struct Distribution: Codable, Equatable, Sendable {
        let count: Int
        let medianMS, p95MS: Double?

        init(_ values: inout [Double]) {
            values.sort()
            count = values.count
            if count == 0 {
                medianMS = nil
                p95MS = nil
            } else {
                let middle = count / 2
                medianMS = count.isMultiple(of: 2)
                    ? values[middle - 1] + (values[middle] - values[middle - 1]) / 2 : values[middle]
                p95MS = values[Int(ceil(Double(count) * 0.95)) - 1]
            }
        }

        func valid(maxCount: Int, signed: Bool = false) -> Bool {
            guard count >= 0, count <= maxCount else { return false }
            guard count > 0 else { return medianMS == nil && p95MS == nil }
            guard let medianMS, let p95MS else { return false }
            return medianMS.isFinite && p95MS.isFinite && (signed || medianMS >= 0) && p95MS >= medianMS
                && (count != 1 || medianMS == p95MS)
        }
    }

    struct OutputSchedule: Codable, Equatable, Sendable {
        let commitToBufferStart, frameOffset, commitToFrame: Distribution

        func valid(count: Int) -> Bool {
            guard commitToBufferStart.count == count, frameOffset.count == count, commitToFrame.count == count,
                commitToBufferStart.valid(maxCount: count, signed: true),
                frameOffset.valid(maxCount: count),
                commitToFrame.valid(maxCount: count, signed: true)
            else { return false }
            guard count > 0 else { return true }
            guard let startMedian = commitToBufferStart.medianMS, let startP95 = commitToBufferStart.p95MS,
                let frameMedian = commitToFrame.medianMS, let frameP95 = commitToFrame.p95MS
            else { return false }
            return frameMedian >= startMedian && frameP95 >= startP95
        }
    }

    let tracked, matched, missingCapture, missingUnit: Int
    let lost: UInt64
    var delayFrames: Int
    let captureToDelivery, deliveryToEnqueue, enqueueToCommit, captureToUnit: Distribution
    let enqueueToUnit: Distribution
    let outputSchedule: OutputSchedule?

    static func take(_ lane: VoiceLane) -> VoiceTiming? {
        var count: UInt32 = 0
        var lost: UInt64 = 0
        guard let records = lab_voice_take_timing(lane.handle, &count, &lost), count <= 65_536 else { return nil }
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom != 0 else { return nil }
        var accumulator = TimingAccumulator(
            millisecondsPerTick: Double(info.numer) / Double(info.denom) / 1_000_000, outputRate: lane.outputRate)
        for index in 0..<Int(count) { accumulator.add(records[index]) }
        return accumulator.result(tracked: Int(count), lost: lost)
    }

    func valid(delay: Int, acceptedFrames: UInt64) -> Bool {
        guard tracked >= 0, tracked <= 65_536, matched >= 0, matched <= tracked,
            missingCapture >= 0, missingCapture <= tracked, missingUnit >= 0, missingUnit <= matched,
            delayFrames == delay, UInt64(tracked) <= acceptedFrames,
            lost <= acceptedFrames - UInt64(tracked),
            captureToDelivery.valid(maxCount: tracked - missingCapture),
            captureToDelivery.count == tracked - missingCapture,
            deliveryToEnqueue.valid(maxCount: tracked),
            enqueueToCommit.valid(maxCount: matched),
            captureToUnit.valid(maxCount: min(matched - missingUnit, captureToDelivery.count)),
            enqueueToUnit.valid(maxCount: matched - missingUnit),
            outputSchedule?.valid(count: matched - missingUnit) ?? true
        else { return false }
        return true
    }
}

private struct TimingAccumulator {
    let millisecondsPerTick: Double
    let outputRate: Double
    var captureDelivery: [Double] = [], deliveryEnqueue: [Double] = [], enqueueCommit: [Double] = []
    var captureUnit: [Double] = [], enqueueUnit: [Double] = []
    var commitBufferStart: [Double] = [], frameOffsets: [Double] = [], commitFrame: [Double] = []
    var matched = 0, missingCapture = 0, missingUnit = 0, delay = 0
    var previousCapture: UInt64 = 0, previousDelivery: UInt64 = 0, previousEnqueue: UInt64 = 0
    var previousUnit: UInt64 = 0, previousUnitCommit: UInt64 = 0

    mutating func add(_ record: LabVoiceTiming) {
        delay = Int(record.delay_frames)
        let deliveryValid = record.delivery != 0 && record.delivery >= previousDelivery
        let enqueueValid = record.enqueue != 0 && record.enqueue >= previousEnqueue
        let captureValid = record.capture > previousCapture && deliveryValid && record.capture <= record.delivery
        if record.delivery != 0 { previousDelivery = max(previousDelivery, record.delivery) }
        if record.enqueue != 0 { previousEnqueue = max(previousEnqueue, record.enqueue) }
        if captureValid {
            previousCapture = record.capture
            if let value = delta(record.capture, record.delivery) { captureDelivery.append(value) }
        } else {
            missingCapture += 1
        }
        if deliveryValid, enqueueValid, let value = delta(record.delivery, record.enqueue) {
            deliveryEnqueue.append(value)
        }
        guard record.commit != 0 else { return }
        matched += 1
        if enqueueValid, let value = delta(record.enqueue, record.commit) { enqueueCommit.append(value) }
        addUnit(record, captureValid: captureValid, enqueueValid: enqueueValid)
    }

    mutating func addUnit(_ record: LabVoiceTiming, captureValid: Bool, enqueueValid: Bool) {
        let valid = record.unit != 0 && record.unit >= previousUnit
            && (record.unit != previousUnit || record.commit == previousUnitCommit)
            && (record.offset == 0 || (record.rate_scalar.isFinite && record.rate_scalar > 0))
        guard valid else { missingUnit += 1; return }
        let offset = record.offset == 0 ? 0 : Double(record.offset) * record.rate_scalar * 1000 / outputRate
        let start = signedDelta(record.commit, record.unit)
        let frame = start + offset
        guard offset.isFinite, offset >= 0, start.isFinite, frame.isFinite else { missingUnit += 1; return }
        commitBufferStart.append(start)
        frameOffsets.append(offset)
        commitFrame.append(frame)
        previousUnit = record.unit
        previousUnitCommit = record.commit
        if captureValid, let value = unitDelta(record.capture, unit: record.unit, offset: offset) {
            captureUnit.append(value)
        }
        if enqueueValid, let value = unitDelta(record.enqueue, unit: record.unit, offset: offset) {
            enqueueUnit.append(value)
        }
    }

    func delta(_ start: UInt64, _ end: UInt64) -> Double? {
        guard start != 0, end != 0, end >= start else { return nil }
        return Double(end - start) * millisecondsPerTick
    }

    func signedDelta(_ start: UInt64, _ end: UInt64) -> Double {
        end >= start
            ? Double(end - start) * millisecondsPerTick : -Double(start - end) * millisecondsPerTick
    }

    func unitDelta(_ start: UInt64, unit: UInt64, offset: Double) -> Double? {
        guard start != 0 else { return nil }
        let value = signedDelta(start, unit) + offset
        return value.isFinite && value >= 0 ? value : nil
    }

    mutating func result(tracked: Int, lost: UInt64) -> VoiceTiming {
        VoiceTiming(
            tracked: tracked, matched: matched, missingCapture: missingCapture, missingUnit: missingUnit,
            lost: lost, delayFrames: delay, captureToDelivery: VoiceTiming.Distribution(&captureDelivery),
            deliveryToEnqueue: VoiceTiming.Distribution(&deliveryEnqueue),
            enqueueToCommit: VoiceTiming.Distribution(&enqueueCommit),
            captureToUnit: VoiceTiming.Distribution(&captureUnit),
            enqueueToUnit: VoiceTiming.Distribution(&enqueueUnit),
            outputSchedule: VoiceTiming.OutputSchedule(
                commitToBufferStart: VoiceTiming.Distribution(&commitBufferStart),
                frameOffset: VoiceTiming.Distribution(&frameOffsets),
                commitToFrame: VoiceTiming.Distribution(&commitFrame)))
    }
}
