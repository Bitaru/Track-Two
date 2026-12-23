import AudioToolbox
import Foundation

// This adapter owns a virtual clock. Sessions are advanced only by sleep(), never by hardware.
final class SimulatedAdapter: IndependentAdapter {
    static let firstUID = "synthetic-A"
    static let secondUID = "synthetic-B"
    let scenario: String
    let leakLevel: Float
    private(set) var time = 0.0
    private(set) var sessions: [SimulatedSession] = []
    var silentInput: ((String) -> SimulatedSession.Input)?
    private var peerStart: Double?
    private(set) var previousIdentityCue: String?
    private(set) var identityCueStart = 0.0
    var identityCue: String? {
        didSet {
            if identityCue != oldValue {
                previousIdentityCue = oldValue
                identityCueStart = time
            }
        }
    }

    init(scenario: String, leakLevel: Float) {
        self.scenario = scenario
        self.leakLevel = leakLevel
    }

    func makeSession(uid: String) throws -> any IndependentSession {
        guard uid == Self.firstUID || uid == Self.secondUID else {
            throw IndependentCapture.Problem.unavailable("Unknown synthetic device")
        }
        let session = try SimulatedSession(uid: uid, scenario: scenario, leakLevel: leakLevel,
                                           clock: { [unowned self] in self.time })
        sessions.append(session)
        return session
    }
    func now() -> Double { time }
    func sleep(_ seconds: Double) {
        time += max(0, seconds)
        let input = secondInput()
        let stagedTransport = scenario.hasPrefix("staged-ab") || scenario.hasPrefix("staged-ba")
        let joiner = stagedTransport && sessions.count == 2 ? sessions[1] : nil
        if let joiner, joiner.running && peerStart == nil { peerStart = time }
        for session in sessions where session.running {
            let sessionInput: SimulatedSession.Input
            if let silentInput {
                sessionInput = silentInput(session.uid)
            } else if stagedTransport, session === joiner, let peerStart {
                let elapsed = time - peerStart
                if scenario.hasSuffix("-gap") && elapsed >= 1.5 {
                    sessionInput = .missing
                } else if scenario.hasSuffix("-silent") || elapsed < 0.8
                    || (scenario.hasSuffix("-drop") && elapsed >= 59.8)
                {
                    sessionInput = .silence
                } else {
                    sessionInput = .signal
                }
            } else {
                sessionInput = !stagedTransport && session.uid == Self.secondUID ? input : .signal
            }
            session.advance(
                to: time, input: sessionInput,
                identityCue: identityCue, previousIdentityCue: previousIdentityCue,
                identityCueStart: identityCueStart)
        }
    }

    // Follow session activity rather than assuming when setup or measurement ends.
    private func secondInput() -> SimulatedSession.Input {
        guard scenario.hasPrefix("transition-") else { return .signal }
        let paired = sessions.contains { $0.uid == Self.firstUID && $0.running }
        if paired && peerStart == nil { peerStart = time }
        guard let peerStart else { return .signal }
        switch scenario {
        case "transition-recovered": return paired ? .silence : .signal
        case "transition-not-recovered": return .silence
        case "transition-gap" where paired && time - peerStart >= 1: return .missing
        default: return .signal
        }
    }
}

final class SimulatedSession: IndependentSession {
    let uid: String
    let scenario: String
    let clock: () -> Double
    private(set) var running = false
    private(set) var starts = 0
    private var startTime = 0.0
    private var nextCallback = 0.0
    private var accumulator = IndependentAccumulator()
    private var failure: IndependentCapture.Problem?
    private var generation = 1
    private var outageStart: Double?
    private var queue: [(block: IndependentAccumulator, generation: Int)?] = [nil, nil]
    private var queueHead = 0
    private var queued = 0
    private(set) var droppedBlocks: UInt64 = 0
    private(set) var underflows: UInt64 = 0
    private(set) var staleBlocks: UInt64 = 0
    private(set) var reconnects: UInt64 = 0
    private(set) var outageCallbacks: UInt64 = 0
    private(set) var outageSeconds = 0.0
    private(set) var resumedFrames: UInt64 = 0
    private(set) var callbackGaps: UInt64 = 0
    private(set) var formatChanges: UInt64 = 0
    private(set) var disconnects: UInt64 = 0
    private(set) var startupFailures: UInt64 = 0
    private(set) var soloBlocks: UInt64 = 0
    private(set) var overlapBlocks: UInt64 = 0
    private(set) var leakBlocks: UInt64 = 0
    private let active: IndependentAccumulator
    private let quiet: IndependentAccumulator
    private let leak: IndependentAccumulator
    private let identityFloor: IndependentAccumulator
    private let identityLeak: IndependentAccumulator
    private let identityDuplicate: IndependentAccumulator
    private let description: AudioStreamBasicDescription

    init(uid: String, scenario: String, leakLevel: Float, clock: @escaping () -> Double) throws {
        self.uid = uid
        self.scenario = scenario
        self.clock = clock
        let first = uid == SimulatedAdapter.firstUID
        let frames = first ? 480 : 320
        let format = AudioStreamBasicDescription(
            mSampleRate: first ? 24_000 : 16_000,
            mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        description = format
        // Precompute statistics from real repeating PCM blocks through the production parser.
        // The two devices have different waveforms; leakage is a lower-amplitude copy.
        let signal: [Float] = (0..<frames).map { index in
            if first { return index % 4 < 2 ? 0.5 : -0.5 }
            return index % 8 < 4 ? 0.25 : -0.25
        }
        active = try Self.measure(signal, description: format)
        quiet = try Self.measure(Array(repeating: 0, count: frames), description: format)
        let leakedSignal: [Float] = (0..<frames).map { index in
            let positive = first ? index % 12 < 6 : (index * 3 / 2) % 4 < 2
            let sourceAmplitude: Float = first ? 0.25 : 0.5
            return (positive ? sourceAmplitude : -sourceAmplitude) * leakLevel
        }
        leak = try Self.measure(leakedSignal, description: format)
        if scenario.hasPrefix("staged-identity") {
            identityFloor = try Self.measure(signal.map { $0 * 0.01 }, description: format)
            identityLeak = try Self.measure(signal.map { $0 * 0.04 }, description: format)
            // The same amplitude and waveform represent one moving source copied to both inputs.
            let duplicate: [Float] = (0..<frames).map { index in
                let sample = first ? index : index * 3 / 2
                return sample % 12 < 6 ? 0.3 : -0.3
            }
            identityDuplicate = try Self.measure(duplicate, description: format)
        } else {
            identityFloor = quiet
            identityLeak = quiet
            identityDuplicate = quiet
        }
    }

    private static func measure(_ values: [Float], description: AudioStreamBasicDescription) throws
        -> IndependentAccumulator
    {
        var samples = values
        let count = samples.count
        var result = IndependentAccumulator()
        let list = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(list.unsafeMutablePointer) }
        try samples.withUnsafeMutableBytes { bytes in
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            try result.ingest(list, frames: count, description: description)
        }
        return result
    }

    func start() throws {
        if scenario == "startup-failure" && uid == SimulatedAdapter.secondUID {
            startupFailures += 1
            throw IndependentCapture.Problem.unavailable("Synthetic startup failure")
        }
        starts += 1
        running = true
        startTime = clock()
        nextCallback = startTime + interval
    }
    func stop() { running = false }
    func check() throws { if let failure { throw failure } }

    private var interval: Double {
        scenario == "clock-drift" && uid == SimulatedAdapter.secondUID ? 0.019 : 0.02
    }

    enum Input { case signal, silence, missing }

    func advance(to time: Double, input: Input, identityCue: String? = nil,
                 previousIdentityCue: String? = nil, identityCueStart: Double = 0) {
        while running && failure == nil && nextCallback <= time + 1e-9 {
            let elapsed = nextCallback - startTime
            nextCallback += interval
            if input == .missing {
                callbackGaps += 1
                continue
            }
            if uid == SimulatedAdapter.secondUID && skipSecondCallback(elapsed: elapsed) { continue }
            let initial = input == .silence ? quiet : active
            let identityBlock = stagedIdentityBlock(initial, cue: identityCue,
                previousCue: previousIdentityCue, cueElapsed: nextCallback - interval - identityCueStart)
            let audibleBlock = silenceBlock(identityBlock, elapsed: elapsed)
            let block = conversationBlock(audibleBlock, elapsed: elapsed)
            if scenario == "buffer-overflow" && uid == SimulatedAdapter.secondUID {
                // Three producer blocks versus one consumer block, with a two-block bound.
                for _ in 0..<3 { enqueue(block) }
                if let consumed = dequeue() { accept(consumed.block, generation: consumed.generation) }
            } else if scenario == "starvation" && uid == SimulatedAdapter.secondUID {
                enqueue(block)
                for _ in 0..<2 {
                    if let consumed = dequeue() { accept(consumed.block, generation: consumed.generation) }
                }
            } else {
                accept(block, generation: generation)
                if scenario == "reconnect" && uid == SimulatedAdapter.secondUID && reconnects > 0 {
                    resumedFrames += block.frames
                }
            }
        }
    }

    private func stagedIdentityBlock(_ block: IndependentAccumulator, cue: String?,
                                     previousCue: String?, cueElapsed: Double) -> IndependentAccumulator {
        guard scenario.hasPrefix("staged-identity"), let cue else { return block }
        let audibleCue: String
        if cue.hasPrefix("pause-") {
            // The outgoing speaker can continue for one second into the handoff.
            audibleCue = cueElapsed <= 1 ? (previousCue ?? "quiet") : "quiet"
        } else if cue != "quiet" && cueElapsed <= 0.3 {
            // Speakers take a moment to respond to the next cue.
            audibleCue = "quiet"
        } else {
            audibleCue = cue
        }
        if scenario == "staged-identity-duplicate" {
            return audibleCue == "quiet" ? identityFloor : identityDuplicate
        }
        let first = uid == SimulatedAdapter.firstUID
        switch audibleCue {
        case "quiet": return identityFloor
        case "a": return first ? active : identityLeak
        case "b": return first ? identityLeak : active
        case "both": return active
        default: return block
        }
    }

    private func silenceBlock(_ block: IndependentAccumulator, elapsed: Double) -> IndependentAccumulator {
        guard uid == SimulatedAdapter.secondUID else { return block }
        if scenario == "silent-microphone" || scenario == "staged-identity-silent" { return quiet }
        if (scenario == "staged-slow" || scenario == "staged-identity") && elapsed < 0.8 { return quiet }
        if (scenario == "staged-drop" || scenario == "staged-identity-drop") && elapsed >= 3.5 { return quiet }
        return block
    }

    private func conversationBlock(_ block: IndependentAccumulator, elapsed: Double) -> IndependentAccumulator {
        guard scenario == "conversation" else { return block }
        // Repeating one-second cycle: A alone, B alone, both, then neither.
        let phase = Int((elapsed.truncatingRemainder(dividingBy: 1) * 4).rounded(.down))
        let first = uid == SimulatedAdapter.firstUID
        if phase == 2 { overlapBlocks += 1 }
        else if (phase == 0 && first) || (phase == 1 && !first) { soloBlocks += 1 }
        else if phase == 3 { return quiet }
        else { leakBlocks += 1; return leak }
        return block
    }

    private func skipSecondCallback(elapsed: Double) -> Bool {
        if scenario == "disconnect" && elapsed >= 0.4 {
            disconnects += 1
            failure = .unavailable("Synthetic device disconnected")
            return true
        }
        if scenario == "format-change" && elapsed >= 0.4 {
            formatChanges += 1
            var changed = description
            changed.mSampleRate = 32_000
            var sample: Float = 0.25
            let list = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(list.unsafeMutablePointer) }
            withUnsafeMutablePointer(to: &sample) { pointer in
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 4, mData: pointer)
                do { try accumulator.ingest(list, frames: 1, description: changed) }
                catch let problem as IndependentCapture.Problem { failure = problem }
                catch { failure = .unsupportedFormat(String(describing: error)) }
            }
            return true
        }
        if scenario == "reconnect" && reconnects == 0 && elapsed >= 0.4 {
            if outageStart == nil {
                // A callback already in flight belongs to the disconnected generation.
                enqueue(active)
                outageStart = elapsed
            }
            if elapsed - (outageStart ?? elapsed) < 0.08 - 1e-9 {
                outageCallbacks += 1
                return true
            }
            outageSeconds += elapsed - (outageStart ?? elapsed)
            generation += 1
            reconnects += 1
            if let pending = dequeue() { accept(pending.block, generation: pending.generation) }
        }
        if scenario == "callback-gap" && elapsed >= 0.3 && elapsed < 0.8 {
            callbackGaps += 1
            return true
        }
        return false
    }

    private func enqueue(_ block: IndependentAccumulator) {
        guard queued < queue.count else { droppedBlocks += 1; return }
        queue[(queueHead + queued) % queue.count] = (block, generation)
        queued += 1
    }

    private func dequeue() -> (block: IndependentAccumulator, generation: Int)? {
        guard queued > 0 else { underflows += 1; return nil }
        let block = queue[queueHead]
        queue[queueHead] = nil
        queueHead = (queueHead + 1) % queue.count
        queued -= 1
        return block
    }

    private func accept(_ block: IndependentAccumulator, generation: Int) {
        guard generation == self.generation else { staleBlocks += 1; return }
        accumulator.buffers += block.buffers
        accumulator.frames += block.frames
        accumulator.zeros += block.zeros
        accumulator.nonzeros += block.nonzeros
        accumulator.sumSquares += block.sumSquares
        accumulator.peak = max(accumulator.peak, block.peak)
        accumulator.format = block.format
    }

    func report(uid: String, elapsed: Double) -> IndependentCaptureReport {
        IndependentCaptureReport(requestedUID: uid, resolvedUniqueID: self.uid,
            resolvedName: self.uid == SimulatedAdapter.firstUID ? "Synthetic microphone A" : "Synthetic microphone B",
            backend: "Synthetic PCM", sampleBuffers: accumulator.buffers, frames: accumulator.frames,
            zeroSamples: accumulator.zeros, nonzeroSamples: accumulator.nonzeros,
            rms: accumulator.rms, peak: accumulator.peak, observedFormat: accumulator.format,
            completedSeconds: elapsed, disposition: failure == nil ? "synthetic" : "error",
            limitations: ["Synthetic data; not evidence of physical device behavior."])
    }
}
