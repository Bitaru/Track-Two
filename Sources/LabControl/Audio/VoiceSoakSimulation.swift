import ConversationCore
import Foundation

/// Synthetic software evidence only; signal gaps do not measure audible gaps or latency.
public struct VoiceSoakSimulation: Encodable, Sendable {
    public let matchedExpectation: Bool
    let scenario: String
    let synthetic: Bool
    let duration: Double
    let aToB: VoiceSoakDirection
    let bToA: VoiceSoakDirection
    let stable: Bool
    let stopped: Bool

    enum Problem: Error { case unknownScenario, invalidDuration }

    public static func run(scenario: String, duration: Double) throws -> Self {
        guard ["voice-soak", "voice-soak-gap", "voice-soak-overflow"].contains(scenario) else {
            throw Problem.unknownScenario
        }
        guard duration.isFinite, (1...1800).contains(duration), duration.rounded(.towardZero) == duration else {
            throw Problem.invalidDuration
        }
        var engine = try VoiceSoakEngine(scenario: scenario, duration: duration)
        return engine.run()
    }
}

private struct VoiceSoakEngine {
    let scenario: String
    let duration: Double
    let patch: VoicePatch
    var aMeter = VoiceSoakMeter(expected: 0.03125)
    var bMeter = VoiceSoakMeter(expected: -0.03125)
    var aFraction = 0
    var bFraction = 0
    var inputA: [Float]
    var inputB: [Float]
    var overflowInput: [Float]
    var output = [Float](repeating: 0, count: 482)
    var overflowRejected = false
    var operationsSucceeded = true

    init(scenario: String, duration: Double) throws {
        self.scenario = scenario
        self.duration = duration
        let input = SilentRoutes.Format(rate: 24_000, channels: 1)
        let output = SilentRoutes.Format(rate: 24_000, channels: 2)
        let routes = SilentRoutes.Snapshot(aInput: input, bInput: input, aOutput: output, bOutput: output)
        let newPatch = try VoicePatch(routes: routes, limitSeconds: duration + 6)
        patch = newPatch
        inputA = [Float](repeating: 0.125, count: 241)
        inputB = [Float](repeating: -0.125, count: 241)
        overflowInput =
            scenario == "voice-soak-overflow"
            ? [Float](repeating: -0.125, count: newPatch.input(sourceA: false).snapshot().capacityFrames + 1)
            : []
    }

    mutating func run() -> VoiceSoakSimulation {
        patch.select(.both)
        for tick in 0..<(Int(duration) * 100) {
            step(tick: tick)
        }
        let aToB = aMeter.finish()
        let bToA = bMeter.finish()
        let stopped = stop()
        let withheldFrames: UInt64 = scenario == "voice-soak-gap" ? 7_204 : 0
        let complete =
            aToB.stats.acceptedFrames == UInt64(duration) * 24_012 - withheldFrames
            && bToA.stats.acceptedFrames == UInt64(duration) * 23_988
            && aToB.stats.renderedFrames == UInt64(duration) * 23_988
            && bToA.stats.renderedFrames == UInt64(duration) * 24_012
        let stable = aToB.stable && bToA.stable && stopped && complete && operationsSucceeded
        let matched: Bool
        switch scenario {
        case "voice-soak":
            matched = stable
        case "voice-soak-gap":
            matched =
                !stable && stopped && complete && operationsSucceeded
                && !aToB.stable && bToA.stable && aToB.validSignalAndBounds && aToB.gapOver100ms
                && aToB.stats.underflows > 0 && aToB.stats.overflows == 0
                && aToB.stats.discontinuities == aToB.stats.underflows
        default:
            matched =
                !stable && stopped && complete && operationsSucceeded
                && aToB.stable && !bToA.stable && bToA.validSignalAndBounds && overflowRejected
                && bToA.stats.overflows == 1 && bToA.stats.underflows == 0
                && bToA.stats.droppedFrames > 0 && bToA.stats.discontinuities == 1
        }
        return VoiceSoakSimulation(
            matchedExpectation: matched, scenario: scenario, synthetic: true,
            duration: duration, aToB: aToB, bToA: bToA, stable: stable, stopped: stopped)
    }

    mutating func step(tick: Int) {
        aFraction += 240_120
        bFraction += 239_880
        let aCount = aFraction / 1_000
        let bCount = bFraction / 1_000
        aFraction %= 1_000
        bFraction %= 1_000
        if scenario != "voice-soak-gap" || tick < 30 || tick >= 60 {
            let pushed = inputA.withUnsafeBytes {
                patch.input(sourceA: true).push($0.baseAddress!, frames: aCount, float32: true)
            }
            operationsSucceeded = operationsSucceeded && pushed
        }
        if scenario == "voice-soak-overflow" && tick == 30 {
            overflowRejected = overflowInput.withUnsafeBytes {
                !patch.input(sourceA: false).push($0.baseAddress!, frames: overflowInput.count, float32: true)
            }
        }
        let pushed = inputB.withUnsafeBytes {
            patch.input(sourceA: false).push($0.baseAddress!, frames: bCount, float32: true)
        }
        operationsSucceeded = operationsSucceeded && pushed
        let renderedToB = Self.render(
            lane: patch.output(destinationA: false), meter: &aMeter,
            output: &output, frames: bCount)
        let renderedToA = Self.render(
            lane: patch.output(destinationA: true), meter: &bMeter,
            output: &output, frames: aCount)
        operationsSucceeded = operationsSucceeded && renderedToB && renderedToA
    }

    private static func render(
        lane: VoiceLane, meter: inout VoiceSoakMeter, output: inout [Float], frames: Int
    ) -> Bool {
        let result = output.withUnsafeMutableBufferPointer {
            lane.render($0.baseAddress!, frames: frames, channels: 2)
        }
        let stats = lane.snapshot()
        output.withUnsafeBufferPointer { meter.observe($0, frames: frames, stats: stats) }
        return result >= 0
    }

    private mutating func stop() -> Bool {
        patch.invalidate()
        patch.select(.both)
        let aRejected = inputA.withUnsafeBytes {
            !patch.input(sourceA: true).push($0.baseAddress!, frames: 240, float32: true)
        }
        let bRejected = inputB.withUnsafeBytes {
            !patch.input(sourceA: false).push($0.baseAddress!, frames: 240, float32: true)
        }
        let toBSilent = staleRender(patch.output(destinationA: false))
        let toASilent = staleRender(patch.output(destinationA: true))
        let toB = patch.output(destinationA: false)
        let toA = patch.output(destinationA: true)
        return aRejected && bRejected && toBSilent && toASilent && toB.snapshot().invalidated
            && toA.snapshot().invalidated && toB.quiescent() && toA.quiescent()
    }

    private mutating func staleRender(_ lane: VoiceLane) -> Bool {
        for index in output.indices { output[index] = 1 }
        let result = output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 240, channels: 2) }
        return result == 0 && output.prefix(480).allSatisfy { $0 == 0 }
    }
}
