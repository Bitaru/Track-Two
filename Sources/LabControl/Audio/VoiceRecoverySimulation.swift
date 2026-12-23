import ConversationCore
import CoreAudio

/// Offline lifecycle evidence. Generated samples are discarded after each callback.
public struct VoiceRecoverySimulation: Encodable, Sendable {
    public let matchedExpectation: Bool
    let scenario = "voice-recovery"
    let synthetic = true
    let cycles: [Cycle]

    struct Cycle: Encodable, Sendable {
        let generation: Int
        let terminalCause: String
        let uids: [String]
        let deviceIDs: [UInt32]
        let rate: Double
        let observedRates: [Double]
        let observedChannels: [Int]
        let stoppedOnce: Bool
        let inputStarts: Int
        let inputStops: Int
        let outputStarts: Int
        let outputStops: Int
        let activePaths: Int
        let releaseSeconds: Double
        var released: Bool
        let staleInputRejected: Bool
        let staleOutputSilent: Bool
        let newLanesUnaffected: Bool
        let lanesInvalidated: Bool
        let postStopInputRejected: Bool
        let postStopOutputSilent: Bool
        let audibleA: Int
        let audibleB: Int
        let wrongA: Int
        let wrongB: Int
        let faultStopped: Bool
    }

    public static func run() throws -> Self {
        let engine = RecoverySimulationEngine()
        let cycles = try (1...5).map { try engine.cycle($0) }
        let matched =
            cycles.allSatisfy {
                $0.inputStarts == 2 && $0.inputStops == 2 && $0.outputStarts == 2 && $0.outputStops == 2
                    && $0.activePaths == 0 && $0.releaseSeconds <= 8 && $0.released && $0.stoppedOnce
                    && $0.lanesInvalidated && $0.postStopInputRejected && $0.postStopOutputSilent
                    && $0.observedRates == Array(repeating: $0.rate, count: 4)
                    && $0.observedChannels == [1, 1, 2, 2]
                    && $0.audibleA > 0 && $0.audibleB > 0 && $0.wrongA == 0 && $0.wrongB == 0
                    && $0.faultStopped
            }
            && cycles.dropFirst().allSatisfy {
                $0.staleInputRejected && $0.staleOutputSilent && $0.newLanesUnaffected
            } && cycles.map(\.terminalCause) == ["disconnect", "format", "cancelled", "stopped", "stopped"]
            && Set(cycles.flatMap(\.deviceIDs)).count == 20
            && cycles.allSatisfy { $0.uids == cycles[0].uids }
            && cycles[1].rate != cycles[2].rate
        return Self(matchedExpectation: matched, cycles: cycles)
    }
}

private struct RecoveryStale {
    var input = false
    var output = false
    var unaffected = false
}

private struct RecoveryEvidenceState {
    let cause: String
    let stale: RecoveryStale
    let releaseSeconds: Double
    let stopped: Bool
    let lanesInvalidated: Bool
    let postStop: RecoveryStale
}

private final class RecoveryCycleState {
    var patch: VoicePatch?
    var cancelled = false
    var cancellationObserved = false
    var faultPollStopped = false
    var bodyCompleted = false
    var stale = RecoveryStale()
    var startedRelease = 0.0
}

private final class RecoveryWeakReference {
    weak var value: AnyObject?
    init(_ value: AnyObject) { self.value = value }
}

private final class RecoveryReferences {
    weak var adapter: RecoveryAdapter?
    weak var monitor: OutputMonitor?
    var paths: [RecoveryWeakReference] = []

    var released: Bool {
        adapter == nil && monitor == nil && paths.count == 6 && paths.allSatisfy { $0.value == nil }
    }
}

private final class RecoverySimulationEngine {
    private var previous: VoicePatch?
    private let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    private let uids = [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID, "recovery-output-A", "recovery-output-B"]
    private let selection = Selection(
        schemaVersion: 1,
        participantA: .init(inputUID: SimulatedAdapter.firstUID, outputUID: "recovery-output-A"),
        participantB: .init(inputUID: SimulatedAdapter.secondUID, outputUID: "recovery-output-B"))

    func cycle(_ generation: Int) throws -> VoiceRecoverySimulation.Cycle {
        let inventory = uids.enumerated().map { index, uid in
            Endpoint(
                uid: uid, deviceID: UInt32(generation * 10 + index), name: roles[index],
                transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
        }
        let endpoints = try selection.resolve(in: inventory)
        let rate = generation < 3 ? 48_000.0 : 44_100.0
        let cause = ["disconnect", "format", "cancelled", "stopped", "stopped"][generation - 1]
        return try perform(generation: generation, endpoints: endpoints, rate: rate, cause: cause)
    }

    private func perform(
        generation: Int, endpoints: [String: Endpoint], rate: Double, cause: String
    ) throws -> VoiceRecoverySimulation.Cycle {
        let references = RecoveryReferences()
        var cycle = try execute(
            generation: generation, endpoints: endpoints, rate: rate, cause: cause,
            references: references)
        cycle.released = references.released
        return cycle
    }

    private func execute(
        generation: Int, endpoints: [String: Endpoint], rate: Double, cause: String,
        references: RecoveryReferences
    ) throws -> VoiceRecoverySimulation.Cycle {
        let state = RecoveryCycleState()
        var result: OutputPreflight?
        let owner = RecoveryAdapter(endpoints: endpoints, rate: rate)
        references.adapter = owner
        do {
            result = try owner.transport().runBridge(
                event: { _, _ in }, cancelled: { state.cancelled },
                body: { transport in
                    try self.runBody(transport, owner: owner, references: references, state: state, cause: cause)
                })
        } catch IndependentCapture.Problem.cancelled {
            state.cancellationObserved = true
        }
        let invalidated =
            state.patch.map {
                $0.aToB.snapshot().invalidated && $0.bToA.snapshot().invalidated
            } ?? false
        let postStop = state.patch.map { probeStale($0) } ?? RecoveryStale()
        let observedCause: String
        if state.cancellationObserved {
            observedCause = "cancelled"
        } else if result?.issue == .route {
            observedCause = "disconnect"
        } else if result?.issue == .format {
            observedCause = "format"
        } else if state.bodyCompleted && result?.issue == nil && result?.recovered == true {
            observedCause = "stopped"
        } else {
            observedCause = result?.issue?.rawValue ?? "unexpected"
        }
        let stopped =
            observedCause == cause && invalidated
            && (cause == "cancelled"
                ? state.cancellationObserved
                : cause == "stopped"
                    ? state.bodyCompleted && result?.recovered == true
                    : state.faultPollStopped && result?.recovered == true)
        previous = state.patch
        return evidence(
            owner, generation: generation, endpoints: endpoints, rate: rate,
            state: .init(
                cause: observedCause, stale: state.stale,
                releaseSeconds: owner.now() - state.startedRelease, stopped: stopped,
                lanesInvalidated: invalidated, postStop: postStop))
    }

    private func runBody(
        _ transport: any VoiceTransport, owner: RecoveryAdapter, references: RecoveryReferences,
        state: RecoveryCycleState, cause: String
    ) throws {
        references.monitor = transport as? OutputMonitor
        references.paths =
            owner.inputs.map { RecoveryWeakReference($0) }
            + owner.inputs.map { RecoveryWeakReference($0.base as AnyObject) }
            + owner.sinks.map { RecoveryWeakReference($0) }
        owner.record(transport.routes)
        let current = try VoicePatch(routes: transport.routes, limitSeconds: 0.5)
        state.patch = current
        try transport.connect(current, microphones: true)
        current.select(.both)
        transport.sleep(0.3)
        try transport.poll()
        let beforeA = owner.audibleA
        let beforeB = owner.audibleB
        if let previous { state.stale = deliverStale(previous, current: current) }
        transport.sleep(0.1)
        try transport.poll()
        if previous != nil {
            state.stale.unaffected = state.stale.unaffected && owner.audibleA > beforeA && owner.audibleB > beforeB
        }
        state.startedRelease = owner.now()
        if cause == "cancelled" { state.cancelled = true }
        if cause == "disconnect" || cause == "format" { owner.fault = cause }
        if cause != "stopped" {
            transport.sleep(0.1)
            do { try transport.poll() } catch is VoiceTransportFailure {
                state.faultPollStopped = true
                throw VoiceTransportFailure()
            }
        }
        state.bodyCompleted = true
    }

    private func evidence(
        _ owner: RecoveryAdapter, generation: Int, endpoints: [String: Endpoint], rate: Double,
        state: RecoveryEvidenceState
    ) -> VoiceRecoverySimulation.Cycle {
        let active = owner.inputs.filter(\.running).count + owner.sinks.filter(\.running).count
        return .init(
            generation: generation, terminalCause: state.cause, uids: roles.map { endpoints[$0]!.uid },
            deviceIDs: roles.map { endpoints[$0]!.deviceID }, rate: rate,
            observedRates: owner.observedRates, observedChannels: owner.observedChannels,
            stoppedOnce: owner.inputs.allSatisfy { $0.starts == 1 && $0.stops == 1 }
                && owner.sinks.allSatisfy { $0.starts == 1 && $0.stops == 1 },
            inputStarts: owner.inputStarts, inputStops: owner.inputStops,
            outputStarts: owner.sinkStarts, outputStops: owner.sinkStops,
            activePaths: active, releaseSeconds: state.releaseSeconds, released: false,
            staleInputRejected: state.stale.input, staleOutputSilent: state.stale.output,
            newLanesUnaffected: state.stale.unaffected, lanesInvalidated: state.lanesInvalidated,
            postStopInputRejected: state.postStop.input, postStopOutputSilent: state.postStop.output,
            audibleA: owner.audibleA, audibleB: owner.audibleB, wrongA: owner.wrongA, wrongB: owner.wrongB,
            faultStopped: state.stopped)
    }

    private func deliverStale(_ previous: VoicePatch, current: VoicePatch) -> RecoveryStale {
        let beforeA = current.aToB.snapshot()
        let beforeB = current.bToA.snapshot()
        var stale = probeStale(previous)
        stale.unaffected = current.aToB.snapshot() == beforeA && current.bToA.snapshot() == beforeB
        return stale
    }

    private func probeStale(_ patch: VoicePatch) -> RecoveryStale {
        var rejected = true
        var silent = true
        for lane in [patch.aToB, patch.bToA] {
            let input = [Float](repeating: 0.4, count: 64)
            if input.withUnsafeBytes({ lane.push($0.baseAddress!, frames: 64, float32: true) }) { rejected = false }
            var output = [Float](repeating: 1, count: 128)
            _ = output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 64, channels: 2) }
            if output.contains(where: { $0 != 0 }) { silent = false }
        }
        return RecoveryStale(input: rejected, output: silent)
    }
}
