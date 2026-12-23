import ConversationCore
import Foundation

public struct AcousticRehearsal: Encodable, Sendable {
    public let matchedExpectation: Bool
    public let scenario = "acoustic"
    public let synthetic = true
    public let aToB: AcousticReport
    public let bToA: AcousticReport
    public let latency: GateStatus = .notTested
    public let conversationGate: GateStatus = .notTested

    private enum CodingKeys: String, CodingKey {
        case matchedExpectation, scenario, synthetic, aToB, bToA, latency
        case conversationGate = "h4"
    }

    public static func run() throws -> Self {
        let forward = try AcousticPilot(direction: "ab").run()
        let reverse = try AcousticPilot(direction: "ba").run()
        return Self(matchedExpectation: expected(forward) && expected(reverse), aToB: forward, bToA: reverse)
    }

    private static func expected(_ report: AcousticReport) -> Bool {
        guard report.calibrated, let estimates = report.estimates else { return false }
        return (90...110).contains(estimates.shiftMilliseconds)
            && report.attempts.allSatisfy { $0.sourceFrame != nil }
            && report.blocks.allSatisfy {
                $0.block == .muted ? $0.cleanMuted == $0.total : $0.validReturns == $0.total
            }
    }
}

private struct AcousticPilot {
    private static let rate = 24_000
    private static let block = 240
    private static let externalDelay = rate * 120 / 1_000
    private let program: AcousticProgram
    private let patch: VoicePatch

    init(direction: String) throws {
        guard let program = AcousticProgram(direction: direction, series: "pilot") else {
            throw AcousticAnalysis.Problem.invalidArguments
        }
        self.program = program
        let input = SilentRoutes.Format(rate: Double(Self.rate), channels: 1)
        let output = SilentRoutes.Format(rate: Double(Self.rate), channels: 2)
        let routes = SilentRoutes.Snapshot(aInput: input, bInput: input, aOutput: output, bOutput: output)
        patch = try VoicePatch(routes: routes, limitSeconds: program.duration + 4)
    }

    func run() throws -> AcousticReport {
        var direct = [Float](repeating: 0, count: (program.total * 3 + 4) * Self.rate)
        for index in 0..<program.total {
            let start = (1 + index * 3) * Self.rate
            let pulse = waveform(seed: UInt64(index + 41))
            for offset in pulse.indices { direct[start + offset] = pulse[offset] }
        }
        var samples = direct
        try render(direct: direct, into: &samples)
        patch.select(.silent)
        patch.invalidate()
        let direction = program.direction == .aToB ? "ab" : "ba"
        let request = AcousticAnalysis.Request(
            direction: direction, series: "pilot", start: 1, channel: 0, distancesCM: nil)
        return try AcousticAnalysis.analyze(
            recording: AcousticRecording(samples: samples, sampleRateHz: Self.rate),
            program: program, request: request, synthetic: true)
    }

    private func render(direct: [Float], into samples: inout [Float]) throws {
        var input = [Float](repeating: 0, count: Self.block)
        let silence = [Float](repeating: 0, count: Self.block)
        var output = [Float](repeating: 0, count: Self.block * 2)
        var current: AcousticProgram.Block?
        let sourceA = program.direction == .aToB
        for origin in stride(from: 0, to: samples.count - Self.externalDelay, by: Self.block) {
            let slot = origin / (3 * Self.rate)
            let block = program.block(at: slot)
            if block != current {
                patch.select(.silent)
                if block == .normal { patch.select(program.direction) }
                if block == .shifted { _ = try patch.selectShifted(program.direction) }
                current = block
            }
            for index in input.indices { input[index] = direct[origin + index] }
            let sent = input.withUnsafeBytes {
                patch.input(sourceA: sourceA).push($0.baseAddress!, frames: Self.block, float32: true)
            }
            let opposite = silence.withUnsafeBytes {
                patch.input(sourceA: !sourceA).push($0.baseAddress!, frames: Self.block, float32: true)
            }
            let rendered = output.withUnsafeMutableBufferPointer {
                patch.output(destinationA: !sourceA).render($0.baseAddress!, frames: Self.block, channels: 2)
            }
            guard sent == (block == .normal || block == .shifted), !opposite, rendered >= 0 else {
                throw AcousticAnalysis.Problem.invalidArguments
            }
            for index in input.indices { samples[origin + Self.externalDelay + index] += output[index * 2] }
        }
    }

    private func waveform(seed: UInt64) -> [Float] {
        var state = seed
        var filtered = 0.0
        return (0..<(Self.rate * 12 / 100)).map { index in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let noise = Double(Int((state >> 32) & 0xffff)) / 32_768 - 1
            filtered = 0.55 * filtered + 0.45 * noise
            let time = Double(index) / Double(Self.rate)
            let envelope =
                min(1, time / 0.01) * min(1, (0.12 - time) / 0.025)
                * (0.7 + 0.3 * sin(time * 90))
            return Float(filtered * envelope * 0.3)
        }
    }
}
