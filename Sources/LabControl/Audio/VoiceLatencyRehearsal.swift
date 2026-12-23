import ConversationCore
import Foundation

public struct VoiceLatencyRehearsal: Encodable, Sendable {
    public let matchedExpectation: Bool
    public let scenario = "voice-latency"
    public let synthetic = true
    public let method = VoiceLatencyMethod.softwareLoop
    public let sampleRateHz: Int
    public let aToB: VoiceLatencyDirection
    public let bToA: VoiceLatencyDirection
    public let latency: GateStatus = .notTested
    public let conversationGate: GateStatus = .notTested

    private enum CodingKeys: String, CodingKey {
        case matchedExpectation, scenario, synthetic, method, sampleRateHz, aToB, bToA, latency
        case conversationGate = "h4"
    }

    static func run() throws -> Self {
        var engine = try LatencyEngine()
        return engine.run()
    }
}

private struct LatencyEngine {
    private static let sampleRateHz = 24_000
    private static let block = 240
    private static let ticks = 340
    private let patch: VoicePatch
    private var inputA = [Float](repeating: 0, count: 240)
    private var inputB = [Float](repeating: 0, count: 240)
    private var output = [Float](repeating: 0, count: 480)
    private var toB = PulseObserver(sign: 1, offset: 80)
    private var toA = PulseObserver(sign: -1, offset: 160)
    private var operationsSucceeded = true

    init() throws {
        let input = SilentRoutes.Format(rate: Double(Self.sampleRateHz), channels: 1)
        let output = SilentRoutes.Format(rate: Double(Self.sampleRateHz), channels: 2)
        let routes = SilentRoutes.Snapshot(aInput: input, bInput: input, aOutput: output, bOutput: output)
        patch = try VoicePatch(routes: routes, limitSeconds: 5)
    }

    mutating func run() -> VoiceLatencyRehearsal {
        patch.select(.both)
        for tick in 0..<Self.ticks { step(tick) }
        let forward = VoiceLatencyPolicy.analyze(toB.markers, sampleRateHz: Self.sampleRateHz, softwareOnly: true)
        let reverse = VoiceLatencyPolicy.analyze(toA.markers, sampleRateHz: Self.sampleRateHz, softwareOnly: true)
        let healthy = healthy(patch.aToB.snapshot()) && healthy(patch.bToA.snapshot())
        let stopped = stop()
        return VoiceLatencyRehearsal(
            matchedExpectation: operationsSucceeded && healthy && stopped && toB.valid && toA.valid
                && forward.validCount == 32 && reverse.validCount == 32,
            sampleRateHz: Self.sampleRateHz, aToB: forward, bToA: reverse)
    }

    private mutating func step(_ tick: Int) {
        for index in 0..<Self.block {
            inputA[index] = 0
            inputB[index] = 0
        }
        if tick >= 10 && tick < 330 && tick.isMultiple(of: 10) {
            for index in 80..<88 { inputA[index] = 0.125 }
            for index in 160..<168 { inputB[index] = -0.125 }
        }
        let sentA = inputA.withUnsafeBytes {
            patch.input(sourceA: true).push($0.baseAddress!, frames: Self.block, float32: true)
        }
        let sentB = inputB.withUnsafeBytes {
            patch.input(sourceA: false).push($0.baseAddress!, frames: Self.block, float32: true)
        }
        operationsSucceeded = operationsSucceeded && sentA && sentB
        render(destinationA: false)
        toB.observe(output, origin: tick * Self.block)
        render(destinationA: true)
        toA.observe(output, origin: tick * Self.block)
    }

    private mutating func render(destinationA: Bool) {
        let result = output.withUnsafeMutableBufferPointer {
            patch.output(destinationA: destinationA).render($0.baseAddress!, frames: Self.block, channels: 2)
        }
        operationsSucceeded = operationsSucceeded && result >= 0
    }

    private func healthy(_ stats: VoiceStats) -> Bool {
        stats.acceptedFrames == UInt64(Self.ticks * Self.block)
            && stats.renderedFrames == UInt64(Self.ticks * Self.block)
            && stats.underflows == 0 && stats.overflows == 0 && stats.droppedFrames == 0
            && stats.discontinuities == 0 && stats.queuedFrames <= stats.capacityFrames
    }

    private mutating func stop() -> Bool {
        patch.invalidate()
        patch.select(.both)
        let rejectedA = inputA.withUnsafeBytes {
            !patch.input(sourceA: true).push($0.baseAddress!, frames: Self.block, float32: true)
        }
        let rejectedB = inputB.withUnsafeBytes {
            !patch.input(sourceA: false).push($0.baseAddress!, frames: Self.block, float32: true)
        }
        let silentA = stale(patch.output(destinationA: true))
        let silentB = stale(patch.output(destinationA: false))
        return rejectedA && rejectedB && silentA && silentB && patch.aToB.quiescent() && patch.bToA.quiescent()
            && patch.aToB.snapshot().invalidated && patch.bToA.snapshot().invalidated
    }

    private mutating func stale(_ lane: VoiceLane) -> Bool {
        for index in output.indices { output[index] = 1 }
        let result = output.withUnsafeMutableBufferPointer {
            lane.render($0.baseAddress!, frames: Self.block, channels: 2)
        }
        return result >= 0 && output.allSatisfy { $0 == 0 }
    }
}

private struct PulseObserver {
    let sign: Float
    let offset: Int
    var markers: [VoiceMarker] = []
    var valid = true
    private var active = false
    private var pulseFrames = 0

    init(sign: Float, offset: Int) {
        self.sign = sign
        self.offset = offset
    }

    mutating func observe(_ output: [Float], origin: Int) {
        for index in 0..<(output.count / 2) {
            let sample = output[index * 2]
            let present = sample != 0
            if output[index * 2 + 1] != sample || sample * sign < 0 { valid = false }
            if present && !active {
                let source = (10 + markers.count * 10) * 240 + offset
                let received = origin + index
                if received <= source || received - source > 2_000 { valid = false }
                markers.append(VoiceMarker(sourceFrame: Int64(source), receivedFrame: Int64(received)))
                pulseFrames = 0
            }
            if present { pulseFrames += 1 }
            if !present && active && !(7...10).contains(pulseFrames) { valid = false }
            active = present
        }
    }
}
