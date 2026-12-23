import ConversationCore
import Foundation

/// Offline evidence only; queue delay is not a physical latency measurement.
public struct VoiceSimulation: Encodable, Sendable {
    public let matchedExpectation: Bool
    let scenario: String
    let synthetic: Bool
    let duration: Double
    let aToB: VoiceStats
    let bToA: VoiceStats
    let phases: [PhaseEvidence]
    let maxSoftwareQueueDelaySeconds: Double
    let maxCorrectionPPM: Double
    let faultDetected: Bool
    let staleRejected: Bool
    let recovery: Bool
    let reason: String
    let generations: Int

    struct PhaseEvidence: Encodable, Sendable {
        let direction: VoiceDirection
        let destinationA: SignalEvidence
        let destinationB: SignalEvidence
    }

    struct SignalEvidence: Encodable, Sendable {
        let sampledFrames: Int
        let nonzeroSamples: Int
        let quietSamples: Int
        let sourceAPower: Double
        let sourceBPower: Double
        let channelsMatch: Bool
    }

    enum Problem: Error { case unknownScenario }

    public static func run(scenario: String, duration: Double) throws -> Self {
        let program = try VoiceProgram(seconds: duration)
        let scenarios = [
            "voice-normal", "voice-unequal", "voice-drift", "voice-gap", "voice-overflow", "voice-format",
            "voice-disconnect", "voice-restart"
        ]
        guard scenarios.contains(scenario) else { throw Problem.unknownScenario }
        var simulation = try VoiceSimulationEngine(scenario: scenario, duration: duration, program: program)
        return try simulation.run()
    }
}

/// The simulator validates each observation before using a route. This is not the live route monitor.
private struct VoiceRouteObservation {
    let routes: SilentRoutes.Snapshot?

    enum Fault: Error { case missing, changed }

    func validate(expected: SilentRoutes.Snapshot) throws {
        guard let routes else { throw Fault.missing }
        guard routes == expected else { throw Fault.changed }
    }
}

private struct VoiceSimulationEngine {
    let scenario: String
    let duration: Double
    let program: VoiceProgram
    let routes: SilentRoutes.Snapshot
    let rates: [Double]
    let patterns: [[Float]]
    var patch: VoicePatch
    var generation = 1
    var faultObserved = false
    var staleRejected = true
    var recovery = false
    var recoveredRoles = [false, false]
    var stoppedAt = -1
    var inputPosition = [0, 0]
    var outputPosition = [0, 0]
    var inputFraction = [0.0, 0.0]
    var outputFraction = [0.0, 0.0]
    var input = [Float](repeating: 0, count: 1024)
    var output = [Float](repeating: 0, count: 2048)
    var meters = (0..<3).map { _ in [VoiceMeter(), VoiceMeter()] }
    var mutedClean = true
    var maxDelay = 0.0
    var maxCorrection = 0.0
    var gapUnderflows: UInt64 = 0
    var cycles = 0

    init(scenario: String, duration: Double, program: VoiceProgram) throws {
        self.scenario = scenario
        self.duration = duration
        self.program = program
        let rateA = 24_000.0
        let rateB = scenario == "voice-normal" ? 24_000.0 : 16_000.0
        let aInput = SilentRoutes.Format(rate: rateA, channels: 1)
        let bInput = SilentRoutes.Format(rate: rateB, channels: 1)
        let aOutput = SilentRoutes.Format(rate: rateA, channels: 2)
        let bOutput = SilentRoutes.Format(rate: rateB, channels: 2)
        let snapshot = SilentRoutes.Snapshot(aInput: aInput, bInput: bInput, aOutput: aOutput, bOutput: bOutput)
        let sampleRates = [rateA, rateB]
        routes = snapshot
        rates = sampleRates
        patterns = sampleRates.enumerated().map { role, rate in
            var samples = [Float](repeating: 0, count: Int(rate * 10))
            samples.withUnsafeMutableBufferPointer {
                VirtualSpeaker.fill($0, startFrame: 0, rate: rate, sourceA: role == 0, cue: false)
            }
            return samples
        }
        patch = try VoicePatch(routes: snapshot, limitSeconds: duration + 6)
    }

    mutating func run() throws -> VoiceSimulation {
        for tick in 0..<Int((duration + 4) * 100) {
            let time = Double(tick) / 100
            guard let direction = program.direction(at: time) else { break }
            try step(tick: tick, time: time, direction: direction)
        }
        return result()
    }

    mutating func step(tick: Int, time: Double, direction: VoiceDirection) throws {
        patch.select(direction)
        if scenario == "voice-gap" && tick == 410 { gapUnderflows = patch.aToB.snapshot().underflows }
        do {
            try observation(at: tick).validate(expected: routes)
        } catch VoiceRouteObservation.Fault.missing {
            faultObserved = scenario == "voice-disconnect"
            try replacePatch(tick: tick, direction: direction)
        } catch VoiceRouteObservation.Fault.changed {
            faultObserved = scenario == "voice-format"
            try replacePatch(tick: tick, direction: direction)
        }
        if scenario == "voice-restart" && tick >= 410 && tick < 460 && tick.isMultiple(of: 10) {
            try replacePatch(tick: tick, direction: direction)
            faultObserved = staleRejected && cycles == generation - 1
        }
        if scenario == "voice-overflow" && tick == 410 { injectOverflow(tick: tick) }
        for role in 0..<2 { feed(role: role, tick: tick) }
        let phase = time < 2 ? 0 : (time < 4 ? 1 : 2)
        for role in 0..<2 { render(role: role, tick: tick, phase: phase, direction: direction) }
    }

    func observation(at tick: Int) -> VoiceRouteObservation {
        guard tick == 410 else { return VoiceRouteObservation(routes: routes) }
        if scenario == "voice-disconnect" { return VoiceRouteObservation(routes: nil) }
        if scenario == "voice-format" {
            let changed = SilentRoutes.Snapshot(
                aInput: routes.bInput, bInput: routes.bInput,
                aOutput: routes.aOutput, bOutput: routes.bOutput)
            return VoiceRouteObservation(routes: changed)
        }
        return VoiceRouteObservation(routes: routes)
    }

    mutating func replacePatch(tick: Int, direction: VoiceDirection) throws {
        recovery = false
        recoveredRoles = [false, false]
        let old = patch
        old.invalidate()
        old.select(.both)
        let probe = [Float](repeating: 0.2, count: 800)
        let accepted = probe.withUnsafeBytes {
            old.input(sourceA: true).push($0.baseAddress!, frames: probe.count, float32: true)
        }
        var stale = [Float](repeating: 1, count: 256)
        _ = stale.withUnsafeMutableBufferPointer {
            old.output(destinationA: false).render($0.baseAddress!, frames: 128, channels: 2)
        }
        staleRejected =
            staleRejected && !accepted && stale.allSatisfy { $0 == 0 } && old.aToB.snapshot().invalidated
            && old.bToA.snapshot().invalidated
        patch = try VoicePatch(routes: routes, limitSeconds: duration + 6)
        generation += 1
        cycles += 1
        stoppedAt = tick
        patch.select(direction)
    }

    mutating func injectOverflow(tick: Int) {
        let excessive = [Float](repeating: 0.2, count: patch.aToB.snapshot().capacityFrames + 1)
        let accepted = excessive.withUnsafeBytes {
            patch.aToB.push($0.baseAddress!, frames: excessive.count, float32: true)
        }
        faultObserved = !accepted && patch.aToB.snapshot().overflows > 0
        stoppedAt = tick
    }

    mutating func feed(role: Int, tick: Int) {
        let drift = scenario == "voice-drift" ? (role == 0 ? 1.0005 : 0.9995) : 1.0
        inputFraction[role] += rates[role] * (tick.isMultiple(of: 2) ? 0.008 : 0.012) * drift
        let count = Int(inputFraction[role])
        inputFraction[role] -= Double(count)
        for index in 0..<count {
            input[index] = patterns[role][(inputPosition[role] + index) % patterns[role].count]
        }
        inputPosition[role] += count
        guard !(scenario == "voice-gap" && role == 0 && tick >= 410 && tick < 440) else { return }
        input.withUnsafeBytes {
            _ = patch.input(sourceA: role == 0).push($0.baseAddress!, frames: count, float32: true)
        }
    }

    mutating func render(role: Int, tick: Int, phase: Int, direction: VoiceDirection) {
        let drift = scenario == "voice-drift" ? (role == 0 ? 1.0005 : 0.9995) : 1.0
        outputFraction[role] += rates[role] * (tick.isMultiple(of: 2) ? 0.012 : 0.008) * drift
        let count = Int(outputFraction[role])
        outputFraction[role] -= Double(count)
        let lane = patch.output(destinationA: role == 0)
        _ = output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: count, channels: 2) }
        let active = role == 0 ? direction.sendsB : direction.sendsA
        measure(role: role, phase: phase, count: count, active: active)
        outputPosition[role] += count
        let stats = lane.snapshot()
        maxDelay = max(maxDelay, Double(stats.highWaterFrames) / stats.inputRate)
        maxCorrection = max(maxCorrection, abs(stats.correctionPPM))
        let gapDetected =
            scenario == "voice-gap" && role == 1 && tick >= 410
            && stats.underflows > gapUnderflows && stats.discontinuities > 0
        if gapDetected {
            faultObserved = true
            if stoppedAt < 0 { stoppedAt = 440 }
        }
        updateRecovery(role: role, tick: tick, count: count, active: active)
    }

    mutating func measure(role: Int, phase: Int, count: Int, active: Bool) {
        for index in 0..<count {
            let left = output[index * 2]
            let right = output[index * 2 + 1]
            if !active && (left != 0 || right != 0) { mutedClean = false }
            if index.isMultiple(of: max(1, Int(rates[role] / 2000))) {
                meters[phase][role].observe(
                    left: left, right: right, time: Double(outputPosition[role] + index) / rates[role])
            }
        }
    }

    mutating func updateRecovery(role: Int, tick: Int, count: Int, active: Bool) {
        guard stoppedAt >= 0, tick > stoppedAt + 10, active,
            output.prefix(count * 2).contains(where: { $0 != 0 })
        else { return }
        recoveredRoles[role] = true
        recovery =
            scenario == "voice-gap" || scenario == "voice-overflow"
            ? recoveredRoles[1] : recoveredRoles[0] && recoveredRoles[1]
    }

    func result() -> VoiceSimulation {
        let phases = [VoiceDirection.aToB, .bToA, .both].enumerated().map { index, direction in
            VoiceSimulation.PhaseEvidence(
                direction: direction, destinationA: meters[index][0].result(), destinationB: meters[index][1].result())
        }
        let aToBStats = patch.aToB.snapshot()
        let bToAStats = patch.bToA.snapshot()
        let bounded =
            maxCorrection <= 2000 && aToBStats.highWaterFrames <= aToBStats.capacityFrames
            && bToAStats.highWaterFrames <= bToAStats.capacityFrames
        let faultScenario = ["voice-gap", "voice-overflow", "voice-format", "voice-disconnect", "voice-restart"]
            .contains(scenario)
        let faultOK =
            !faultScenario
            || (faultObserved && recovery && staleRejected
                && (scenario != "voice-overflow" || aToBStats.discontinuities > 0)
                && (scenario != "voice-restart" || cycles == 5))
        let healthy =
            faultScenario
            || (aToBStats.overflows == 0 && bToAStats.overflows == 0
                && aToBStats.underflows == 0 && bToAStats.underflows == 0)
        let driftConverged =
            scenario != "voice-drift" || duration < 10
            || (aToBStats.correctionPPM > 0 && bToAStats.correctionPPM < 0)
        let matched = signalMatches(phases) && mutedClean && bounded && faultOK && healthy && driftConverged
        let reason =
            matched
            ? (faultScenario
                ? "Expected fault detected; fresh output recovered." : "Cross-route signal and queue bounds observed.")
            : "Signal, routing, queue bounds, fault detection, or recovery did not match."
        return VoiceSimulation(
            matchedExpectation: matched, scenario: scenario, synthetic: true, duration: duration,
            aToB: aToBStats, bToA: bToAStats, phases: phases, maxSoftwareQueueDelaySeconds: maxDelay,
            maxCorrectionPPM: maxCorrection, faultDetected: faultObserved, staleRejected: staleRejected,
            recovery: recovery, reason: reason, generations: generation)
    }

    func signalMatches(_ phases: [VoiceSimulation.PhaseEvidence]) -> Bool {
        phases[0].destinationB.sourceAPower > phases[0].destinationB.sourceBPower * 1.2
            && phases[1].destinationA.sourceBPower > phases[1].destinationA.sourceAPower * 1.2
            && phases[2].destinationA.sourceBPower > phases[2].destinationA.sourceAPower * 1.2
            && phases[2].destinationB.sourceAPower > phases[2].destinationB.sourceBPower * 1.2
            && phases.allSatisfy { $0.destinationA.channelsMatch && $0.destinationB.channelsMatch }
            && phases[0].destinationB.quietSamples > 0 && phases[1].destinationA.quietSamples > 0
            && phases[2].destinationA.nonzeroSamples > 0 && phases[2].destinationB.nonzeroSamples > 0
    }
}

/// Measures actual output in short windows so independent clock drift cannot cancel a long correlation.
private struct VoiceMeter {
    var count = 0, nonzero = 0, quiet = 0, window = 0
    var channelsMatch = true
    var aSin = 0.0, aCos = 0.0, bSin = 0.0, bCos = 0.0
    var aPower = 0.0, bPower = 0.0

    mutating func observe(left: Float, right: Float, time: Double) {
        count += 1
        if left == 0 { quiet += 1 } else { nonzero += 1 }
        channelsMatch = channelsMatch && left == right
        let value = Double(left)
        aSin += value * sin(2 * .pi * 145 * time)
        aCos += value * cos(2 * .pi * 145 * time)
        bSin += value * sin(2 * .pi * 213 * time)
        bCos += value * cos(2 * .pi * 213 * time)
        window += 1
        if window == 500 { flush() }
    }

    mutating func flush() {
        aPower += aSin * aSin + aCos * aCos
        bPower += bSin * bSin + bCos * bCos
        aSin = 0
        aCos = 0
        bSin = 0
        bCos = 0
        window = 0
    }

    func result() -> VoiceSimulation.SignalEvidence {
        var meter = self
        meter.flush()
        return .init(
            sampledFrames: count, nonzeroSamples: nonzero, quietSamples: quiet,
            sourceAPower: meter.aPower, sourceBPower: meter.bPower, channelsMatch: channelsMatch)
    }
}
