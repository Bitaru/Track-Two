import ConversationCore
import Dispatch
import Testing

@testable import LabControl

private func delayPush(_ lane: VoiceLane, _ samples: [Float]) -> Bool {
    samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: samples.count, float32: true) }
}

private func delayRender(_ lane: VoiceLane, frames: Int, channels: Int = 1) -> [Float] {
    var result = [Float](repeating: 0, count: frames * channels)
    _ = result.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: frames, channels: channels) }
    return result
}

@Test func t50AcousticDelayMatchesConvertedOutputFrames() throws {
    for inputRate in [16_000, 24_000, 44_100, 48_000] {
        for outputRate in [16_000, 24_000, 44_100, 48_000] {
            let normal = try VoiceLane(inputRate: Double(inputRate), outputRate: Double(outputRate), limitSeconds: 2)
            let shifted = try VoiceLane(inputRate: Double(inputRate), outputRate: Double(outputRate), limitSeconds: 2)
            normal.enable(true)
            #expect(shifted.enableShifted() == outputRate / 10)
            var seed = [Float](repeating: 0, count: inputRate / 20)
            seed[inputRate / 100] = 0.2
            #expect(delayPush(normal, seed) && delayPush(shifted, seed))
            var ordinary: [Float] = []
            var delayed: [Float] = []
            for block in 0..<30 {
                var input = [Float](repeating: 0, count: inputRate / 100)
                if block == 8 { input[input.count / 2] = -0.2 }
                #expect(delayPush(normal, input) && delayPush(shifted, input))
                ordinary += delayRender(normal, frames: outputRate / 100)
                let stereo = delayRender(shifted, frames: outputRate / 100, channels: 2)
                for frame in stride(from: 0, to: stereo.count, by: 2) {
                    #expect(stereo[frame] == stereo[frame + 1])
                    delayed.append(stereo[frame])
                }
            }
            let offset = outputRate / 10
            #expect(ordinary.contains { $0 != 0 })
            #expect(delayed.prefix(offset).allSatisfy { $0 == 0 })
            #expect(Array(delayed.dropFirst(offset)) == Array(ordinary.dropLast(offset)))
            #expect(shifted.snapshot().nonzeroFrames == UInt64(delayed.filter { $0 != 0 }.count))
        }
    }
}

@Test func t50AcousticDelayMuteRearmAndInvalidation() throws {
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 3)
    let old = [Float](repeating: 0.2, count: 800)
    let silence = [Float](repeating: 0, count: 800)
    #expect(lane.enableShifted() == 1600)
    #expect(delayPush(lane, old))
    #expect(delayRender(lane, frames: 500).allSatisfy { $0 == 0 })
    lane.enable(false)
    #expect(lane.enableShifted() == 1600)
    for _ in 0..<4 {
        #expect(delayPush(lane, silence))
        #expect(delayRender(lane, frames: 500).allSatisfy { $0 == 0 })
    }
    lane.invalidate()
    #expect(lane.enableShifted() == 0)
    #expect(!delayPush(lane, old))
    #expect(delayRender(lane, frames: 100).allSatisfy { $0 == 0 })
}

@Test func t50AcousticDelayStarvationAndOverflowDiscardPending() throws {
    for overflow in [false, true] {
        let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 3)
        #expect(lane.enableShifted() == 1600)
        let old = [Float](repeating: 0.2, count: 800)
        let silence = [Float](repeating: 0, count: 800)
        #expect(delayPush(lane, old))
        _ = delayRender(lane, frames: overflow ? 500 : 900)
        if overflow {
            #expect(!delayPush(lane, [Float](repeating: 0.2, count: 2000)))
            #expect(delayRender(lane, frames: 100).allSatisfy { $0 == 0 })
        }
        for _ in 0..<4 {
            #expect(delayPush(lane, silence))
            #expect(delayRender(lane, frames: 500).allSatisfy { $0 == 0 })
        }
        #expect(overflow ? lane.snapshot().overflows > 0 : lane.snapshot().underflows > 0)
    }
}

@Test func t50AcousticDelayConcurrentStopCancelsPending() throws {
    let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 3)
    #expect(lane.enableShifted() == 1600)
    #expect(delayPush(lane, [Float](repeating: 0.2, count: 800)))
    _ = delayRender(lane, frames: 500)
    let ready = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        ready.signal()
        proceed.wait()
        _ = delayRender(lane, frames: 200)
        group.leave()
    }
    ready.wait()
    lane.invalidate()
    proceed.signal()
    group.wait()
    #expect(delayRender(lane, frames: 200).allSatisfy { $0 == 0 })
    #expect(lane.snapshot().nonzeroFrames == 0)
}

@Test func t50AcousticShiftSelectionRejectsWrongLane() throws {
    let formatA = SilentRoutes.Format(rate: 16_000, channels: 1)
    let formatB = SilentRoutes.Format(rate: 24_000, channels: 2)
    let patch = try VoicePatch(
        routes: .init(aInput: formatA, bInput: formatB, aOutput: formatA, bOutput: formatB), limitSeconds: 2)
    #expect(throws: VoicePatch.SelectionError.self) { try patch.selectShifted(.silent) }
    #expect(throws: VoicePatch.SelectionError.self) { try patch.selectShifted(.both) }
    #expect(try patch.selectShifted(.aToB) == 2400)
    #expect(throws: VoicePatch.SelectionError.self) { try patch.selectShifted(.bToA) }
    let samples = [Float](repeating: 0.2, count: 800)
    #expect(!delayPush(patch.bToA, samples))
    patch.select(.silent)
    #expect(try patch.selectShifted(.bToA) == 1600)
    #expect(!delayPush(patch.aToB, samples))
    patch.invalidate()
    #expect(throws: VoicePatch.SelectionError.self) { try patch.selectShifted(.aToB) }
}
