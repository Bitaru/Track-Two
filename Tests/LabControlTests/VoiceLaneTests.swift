import Dispatch
import RealtimeCore
import Testing

@testable import LabControl

@Test func voiceOutputClaimIsPermanent() throws {
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 1)
    #expect(lab_voice_claim_output(lane.handle) == 1)
    #expect(lab_voice_claim_output(lane.handle) == 0)
    lane.invalidate()
    #expect(lab_voice_claim_output(lane.handle) == 0)
    #expect(lab_voice_claim_output(nil) == 0)
}

@Test func voiceGainChannelsAndMetrics() throws {
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 2)
    let samples = [Float](repeating: 0.2, count: 800)
    #expect(samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: samples.count, float32: true) } == false)
    lane.enable(true)
    #expect(samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: samples.count, float32: true) })
    var output = [Float](repeating: -1, count: 200)
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 100, channels: 2) } == 1)
    #expect(output.allSatisfy { abs($0 - 0.05) < 0.00001 })
    let stats = lane.snapshot()
    #expect(stats.acceptedFrames == 800 && stats.renderedFrames == 100 && stats.nonzeroFrames == 100)
    #expect(abs(stats.peak - 0.05) < 0.00001)
    #expect(stats.highWaterFrames == 800 && abs(stats.correctionPPM) <= 2000)
}

@Test func voiceMuteReprimeAndInvalidationDiscardSpeech() throws {
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 3)
    let old = [Float](repeating: 0.2, count: 800)
    let fresh = [Float](repeating: -0.2, count: 800)
    var output = [Float](repeating: 1, count: 20)
    lane.enable(true)
    #expect(old.withUnsafeBytes { lane.push($0.baseAddress!, frames: old.count, float32: true) })
    lane.enable(false)
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 20, channels: 1) } == 0)
    #expect(output.allSatisfy { $0 == 0 })
    lane.enable(true)
    #expect(fresh.withUnsafeBytes { lane.push($0.baseAddress!, frames: fresh.count, float32: true) })
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 20, channels: 1) } == 1)
    #expect(output.allSatisfy { abs($0 + 0.05) < 0.00001 })
    lane.invalidate()
    lane.enable(true)
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 20, channels: 1) } == 0)
    #expect(output.allSatisfy { $0 == 0 })
    #expect(lane.snapshot().invalidated && lane.snapshot().underflows == 0)
}

@Test func voiceOverflowDropsBacklogAndReprimes() throws {
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 3)
    lane.enable(true)
    let old = [Float](repeating: 0.2, count: 1500)
    let fresh = [Float](repeating: -0.2, count: 800)
    #expect(old.withUnsafeBytes { lane.push($0.baseAddress!, frames: old.count, float32: true) })
    #expect(fresh.withUnsafeBytes { !lane.push($0.baseAddress!, frames: fresh.count, float32: true) })
    var output = [Float](repeating: 1, count: 700)
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 700, channels: 1) } == 0)
    #expect(output.allSatisfy { $0 == 0 })
    #expect(lane.snapshot().overflows == 1 && lane.snapshot().droppedFrames == 2300)
    for _ in 0..<4 {
        #expect(fresh.withUnsafeBytes { lane.push($0.baseAddress!, frames: fresh.count, float32: true) })
        #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 700, channels: 1) } == 1)
        #expect(output.allSatisfy { abs($0 + 0.05) < 0.00001 })
    }
    #expect(lane.snapshot().overflows == 1)
}

@Test func voiceUnderflowDiscardsTrailingInterpolationSample() throws {
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 2)
    lane.enable(true)
    let old = [Float](repeating: 0.2, count: 641)
    let fresh = [Float](repeating: -0.2, count: 800)
    var output = [Float](repeating: 0, count: 650)
    #expect(old.withUnsafeBytes { lane.push($0.baseAddress!, frames: old.count, float32: true) })
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 650, channels: 1) } == 1)
    #expect(output.last == 0 && lane.snapshot().underflows == 1)
    #expect(fresh.withUnsafeBytes { lane.push($0.baseAddress!, frames: fresh.count, float32: true) })
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 650, channels: 1) } == 1)
    #expect(output.allSatisfy { abs($0 + 0.05) < 0.00001 })
}

private final class VoiceConcurrentResults: @unchecked Sendable {
    var acceptedAfterStop = true
    var outputAfterStop = [Float](repeating: 1, count: 32)
    var renderAfterStop: Int32 = -1
}

@Test func voiceConcurrentInvalidationStopsProducerAndConsumer() throws {
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 2)
    lane.enable(true)
    let results = VoiceConcurrentResults()
    let ready = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        let samples = [Float](repeating: 0.2, count: 800)
        _ = samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: samples.count, float32: true) }
        ready.signal()
        proceed.wait()
        results.acceptedAfterStop = samples.withUnsafeBytes {
            lane.push($0.baseAddress!, frames: samples.count, float32: true)
        }
        group.leave()
    }
    group.enter()
    DispatchQueue.global().async {
        var before = [Float](repeating: 0, count: 32)
        _ = before.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 32, channels: 1) }
        ready.signal()
        proceed.wait()
        var after = [Float](repeating: 1, count: 32)
        results.renderAfterStop = after.withUnsafeMutableBufferPointer {
            lane.render($0.baseAddress!, frames: 32, channels: 1)
        }
        results.outputAfterStop = after
        group.leave()
    }
    ready.wait()
    ready.wait()
    lane.invalidate()
    proceed.signal()
    proceed.signal()
    group.wait()
    #expect(!results.acceptedAfterStop)
    #expect(results.renderAfterStop == 0)
    #expect(results.outputAfterStop.allSatisfy { $0 == 0 })
    #expect(lane.snapshot().invalidated)
}

@Test func voiceMuteQuiescenceKeepsSignalSnapshotStable() throws {
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 2)
    #expect(lane.quiescent())
    lane.enable(true)
    #expect(!lane.quiescent())

    let ready = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        let samples = [Float](repeating: 0.2, count: 800)
        _ = samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: samples.count, float32: true) }
        ready.signal()
        resume.wait()
        for _ in 0..<8 {
            _ = samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: samples.count, float32: true) }
        }
        group.leave()
    }
    group.enter()
    DispatchQueue.global().async {
        var samples = [Float](repeating: 0, count: 32)
        _ = samples.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 32, channels: 1) }
        ready.signal()
        resume.wait()
        for _ in 0..<8 {
            _ = samples.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 32, channels: 1) }
        }
        group.leave()
    }

    ready.wait()
    ready.wait()
    lane.enable(false)
    #expect(lane.quiescent())
    let muted = lane.snapshot()
    resume.signal()
    resume.signal()
    group.wait()
    let after = lane.snapshot()
    #expect(lane.quiescent())
    #expect(after.acceptedFrames == muted.acceptedFrames)
    #expect(after.nonzeroFrames == muted.nonzeroFrames)
    #expect(after.renderedFrames == muted.renderedFrames + 256)
    lane.invalidate()
    #expect(lane.quiescent())
}

@Test func voiceInt16BudgetAndMalformedInputs() throws {
    #expect(throws: VoiceLane.CreationError.self) {
        try VoiceLane(inputRate: 32_000, outputRate: 16_000, limitSeconds: 1)
    }
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 0.001)
    lane.enable(true)
    let samples = [Int16](repeating: 32767, count: 800)
    #expect(samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: samples.count, float32: false) })
    var output = [Float](repeating: 1, count: 40)
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 40, channels: 1) } == 1)
    #expect(output.prefix(16).allSatisfy { abs($0 - 0.08) < 0.00001 })
    #expect(output.dropFirst(16).allSatisfy { $0 == 0 })
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 40, channels: 1) } == 0)
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: -1, channels: 1) } == -1)
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 20, channels: 3) } == -1)
    #expect(samples.withUnsafeBytes { !lane.push($0.baseAddress!, frames: 65_537, float32: false) })
}

@Test func voiceNonfiniteInputAndInitialPriming() throws {
    let lane = try VoiceLane(inputRate: 24_000, outputRate: 48_000, limitSeconds: 1)
    lane.enable(true)
    let short = [Float](repeating: 0.2, count: 20)
    #expect(short.withUnsafeBytes { lane.push($0.baseAddress!, frames: short.count, float32: true) })
    var output = [Float](repeating: 1, count: 10)
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 10, channels: 1) } == 0)
    #expect(lane.snapshot().underflows == 0)
    lane.enable(false)
    lane.enable(true)
    let nonfinite = [Float](repeating: .nan, count: 1000)
    #expect(nonfinite.withUnsafeBytes { lane.push($0.baseAddress!, frames: nonfinite.count, float32: true) })
    #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 10, channels: 1) } == 0)
    #expect(output.allSatisfy { $0 == 0 })
}

@Test func voiceWrapUnderflowAndUnequalRates() throws {
    let lane = try VoiceLane(inputRate: 44_100, outputRate: 48_000, limitSeconds: 3)
    lane.enable(true)
    let samples = [Float](repeating: 0.12, count: 2000)
    var output = [Float](repeating: 0, count: 1500)
    for _ in 0..<4 {
        #expect(samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: samples.count, float32: true) })
        #expect(output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 1500, channels: 1) } == 1)
        #expect(output.allSatisfy { abs($0 - 0.03) < 0.00001 })
    }
    var drain = [Float](repeating: 1, count: 6000)
    _ = drain.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 6000, channels: 1) }
    #expect(lane.snapshot().underflows == 1)
    #expect(drain.suffix(10).allSatisfy { $0 == 0 })
}
