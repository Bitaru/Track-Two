import ConversationCore
import Foundation

final class OutputStream {
    let destinationA: Bool
    let sink: any SilentSink
    var active = false
    var registered = false
    var startedAt = 0.0
    var initial: SilentTotals?
    var previous: SilentTotals?

    init(destinationA: Bool, sink: any SilentSink) {
        self.destinationA = destinationA
        self.sink = sink
    }
}

final class OutputInputs {
    private(set) var inputA: StagedCapture.Source?
    private(set) var inputB: StagedCapture.Source?
    private(set) var activeA = false
    private(set) var activeB = false
    private(set) var stages: [OutputInputStage] = []
    private var countsA = InputFailure.Counts()
    private var countsB = InputFailure.Counts()
    private(set) var dueSamplesA = 0
    private(set) var dueSamplesB = 0
    private var stage: InputFailure.Stage?
    private(set) var failure: InputFailure?
    private var stopped = false
    let settling: Bool
    var generationA: UInt64?
    var generationB: UInt64?
    private var bGenerationSeen = false
    private var bCountsReset = false

    var silentBWindow: Bool {
        let validGeneration = inputB?.session is any SettlingInputSession
            ? generationB == 1 && bGenerationSeen : generationB == nil
        return activeB && !activeA && validGeneration && !bCountsReset && countsB.sampleBuffers > 0
            && countsB.frames > 0 && countsB.nonzeroSamples == 0
    }

    init(settling: Bool = false) {
        self.settling = settling
    }

    func begin(_ stage: InputFailure.Stage) {
        self.stage = stage
        reset()
    }

    func endWarmup() {
        stage = nil
    }

    func capture(_ role: InputFailure.Role, _ reason: InputFailure.Reason, formatIssue: CaptureFormatIssue? = nil) {
        guard failure == nil, let stage else { return }
        let withA = stage == .inputA || stage == .outputA
        failure = InputFailure(
            stage: stage, role: role, reason: reason, aInput: withA ? countsA : nil, bInput: countsB,
            formatIssue: formatIssue)
    }

    private func captureError(
        _ error: Error, role: InputFailure.Role, reason: InputFailure.Reason, source: StagedCapture.Source? = nil
    ) {
        let formatIssue = (source?.session as? any SettlingInputSession)?.formatIssue
        if let problem = error as? IndependentCapture.Problem {
            if case .cancelled = problem { return }
            if case .unsupportedFormat = problem {
                capture(role, .formatChanged, formatIssue: formatIssue)
                return
            }
        }
        if let interruption = error as? SilentInterruption, interruption.issue == .format {
            capture(role, .formatChanged, formatIssue: formatIssue)
        } else {
            capture(role, reason)
        }
    }

    func prepare(first: Bool, uid: String, adapter: any IndependentAdapter) throws {
        guard !stopped, (first ? inputA : inputB) == nil else { throw RunContractError.incompleteResult }
        do {
            let source = try StagedCapture.Source(uid: uid, adapter: adapter, identity: true)
            if first { inputA = source } else { inputB = source }
        } catch {
            captureError(error, role: first ? .aInput : .bInput, reason: .prepare)
            throw error
        }
    }

    func start(first: Bool) throws {
        guard !stopped, !(first ? activeA : activeB), let source = first ? inputA : inputB else {
            throw RunContractError.incompleteResult
        }
        let role: InputFailure.Role = first ? .aInput : .bInput
        var started = false
        do {
            try source.start { started = true }
        } catch {
            captureError(error, role: role, reason: started ? .read : .start, source: source)
            throw error
        }
        if first { activeA = true } else { activeB = true }
    }

    func sampleB(requireProgress: Bool) throws {
        guard let inputB, activeB else { throw RunContractError.incompleteResult }
        try sample(inputB, role: .bInput, requireProgress: requireProgress)
    }

    func sampleAll(requireProgress: Bool) throws {
        if activeB { try sampleB(requireProgress: requireProgress) }
        if let inputA, activeA {
            try sample(inputA, role: .aInput, requireProgress: requireProgress)
        }
    }

    private func sample(_ source: StagedCapture.Source, role: InputFailure.Role, requireProgress: Bool) throws {
        guard var previous = source.previous else { throw RunContractError.incompleteResult }
        let current: IndependentCaptureReport
        do {
            if settling, source.startupPending, let startup = source.session as? any SettlingInputSession {
                let sample = try settlementSample(source, startup: startup, due: requireProgress)
                previous = try settlementPrevious(source, sample: sample, role: role, previous: previous)
                current = sample.report
                if sample.frozen { source.startupPending = false }
            } else if source.startupPending, let startup = source.identityStartup {
                try source.session.check()
                current = try startup.freezeIdentityStartup(
                    uid: source.uid, elapsed: source.adapter.now() - source.startTime)
                try DualCapture.validate(current, uid: source.uid)
                source.startupPending = false
            } else {
                current = try source.snapshot()
            }
        } catch {
            captureError(error, role: role, reason: .read, source: source)
            throw error
        }
        if let format = previous.observedFormat, current.observedFormat != format {
            capture(role, .formatChanged, formatIssue: .changed)
            throw SilentInterruption(issue: .format)
        }
        let delta: DualCaptureEndpointWindow
        do {
            delta = try DualCapture.delta(previous, current)
        } catch {
            capture(role, .invalidCounters)
            throw error
        }
        source.previous = current
        guard (delta.frames == 0) == (delta.sampleBuffers == 0), delta.nonzeroSamples <= delta.frames else {
            capture(role, .invalidCounters)
            throw SilentInterruption(issue: .input)
        }
        guard !requireProgress || delta.frames > 0 else {
            capture(role, .noProgress)
            throw SilentInterruption(issue: .input)
        }
        record(delta, role: role, due: requireProgress)
    }

    private func record(_ delta: DualCaptureEndpointWindow, role: InputFailure.Role, due: Bool) {
        if role == .aInput {
            countsA.sampleBuffers += delta.sampleBuffers
            countsA.frames += delta.frames
            countsA.nonzeroSamples += delta.nonzeroSamples
            if due { dueSamplesA += 1 }
        } else {
            countsB.sampleBuffers += delta.sampleBuffers
            countsB.frames += delta.frames
            countsB.nonzeroSamples += delta.nonzeroSamples
            if due { dueSamplesB += 1 }
        }
    }

    func reset() {
        if activeB { bCountsReset = true }
        countsA = .init()
        countsB = .init()
        dueSamplesA = 0
        dueSamplesB = 0
    }

    func resetCounts(role: InputFailure.Role) {
        if role == .aInput {
            countsA = .init()
            dueSamplesA = 0
        } else {
            if bGenerationSeen { bCountsReset = true }
            bGenerationSeen = true
            countsB = .init()
            dueSamplesB = 0
        }
    }

    var hasSettledInputs: Bool {
        guard settling else { return true }
        return !(activeA && inputA?.startupPending == true && inputA?.session is any SettlingInputSession)
            && !(activeB && inputB?.startupPending == true && inputB?.session is any SettlingInputSession)
    }

    func requireSettledInputs() throws {
        guard !hasSettledInputs else { return }
        try requireStageSignal()
        let role: InputFailure.Role = activeB && inputB?.startupPending == true
            && inputB?.session is any SettlingInputSession ? .bInput : .aInput
        capture(role, .formatChanged, formatIssue: .unstable)
        throw SilentInterruption(issue: .format)
    }

    var hasStageSignal: Bool {
        (!activeB || countsB.nonzeroSamples > 0) && (!activeA || countsA.nonzeroSamples > 0)
    }

    func requireStageSignal() throws {
        if let role = InputFailure.silentRole(aInput: activeA ? countsA : nil, bInput: countsB) {
            capture(role, .noSignal)
            throw SilentInterruption(issue: .input)
        }
    }

    func append(withA: Bool, routes: SilentRoutes.Snapshot, seconds: Double, frames: UInt64, callbacks: UInt64) throws {
        if let role = InputFailure.silentRole(aInput: withA ? countsA : nil, bInput: countsB) {
            capture(role, .noSignal)
            throw SilentInterruption(issue: .input)
        }
        guard countsB.frames > 0, !withA || countsA.frames > 0 else {
            throw SilentInterruption(issue: .input)
        }
        stages.append(
            .init(
                withA: withA, routes: routes, seconds: seconds,
                bFrames: countsB.frames, bNonzeroSamples: countsB.nonzeroSamples,
                aFrames: withA ? countsA.frames : nil, aNonzeroSamples: withA ? countsA.nonzeroSamples : nil,
                outputFrames: frames, outputCallbacks: callbacks))
    }

    func attach(_ patch: VoicePatch, check: () throws -> Void) throws {
        guard !stopped, activeA, activeB, let inputA = inputA?.session as? any VoiceInput,
              let inputB = inputB?.session as? any VoiceInput
        else { throw SilentInterruption(issue: .input) }
        try check()
        try inputA.attachVoice(patch.input(sourceA: true))
        try check()
        try inputB.attachVoice(patch.input(sourceA: false))
        try check()
    }

    func stop(checkpoint: (RecoveryStopPhase) -> Void = { _ in }) {
        guard !stopped else { return }
        stopped = true
        activeA = false
        activeB = false
        checkpoint(.inputA)
        inputA?.session.stop()
        inputA = nil
        checkpoint(.inputB)
        inputB?.session.stop()
        inputB = nil
    }
}

extension OutputMonitor {
    func sample(_ stream: OutputStream, snapshot: SilentRoutes.Snapshot, requireProgress: Bool) throws {
        currentIssue = .output
        let value = try stream.sink.snapshot()
        let format = stream.destinationA ? snapshot.aOutput : snapshot.bOutput
        guard value.rate.isFinite, value.rate > 0, value.channels > 0,
              value.rate == format.rate, value.channels == format.channels
        else {
            throw SilentInterruption(issue: .format)
        }
        if let previous = stream.previous {
            guard value.frames >= previous.frames, value.callbacks >= previous.callbacks else {
                throw SilentInterruption(issue: .output)
            }
            if requireProgress && (listening || inputs != nil || transport.now() - stream.startedAt >= 1) {
                guard value.frames > previous.frames, value.callbacks > previous.callbacks else {
                    throw SilentInterruption(issue: .output)
                }
            }
        } else {
            stream.initial = value
        }
        stream.previous = value
    }

    func connect(_ patch: VoicePatch, microphones: Bool) throws {
        guard !recovery, !closed, self.patch == nil, microphones == bridge else {
            patch.invalidate()
            try fail(SilentInterruption(issue: microphones ? .input : .route))
        }
        self.patch = patch
        do {
            try poll(forceInspection: true)
            if bridge {
                guard inputs?.activeA == true, inputs?.activeB == true,
                      starts.map(\.destinationA) == [false, true], inputs?.stages.count == 3,
                      streams.filter(\.active).count == 2,
                      streams.contains(where: { $0.active && $0.destinationA }),
                      streams.contains(where: { $0.active && !$0.destinationA })
                else { throw SilentInterruption(issue: .input) }
            }
            guard !patch.aToB.snapshot().invalidated, !patch.bToA.snapshot().invalidated,
                  patch.aToB.inputRate == routes.aInput.rate, patch.aToB.outputRate == routes.bOutput.rate,
                  patch.bToA.inputRate == routes.bInput.rate, patch.bToA.outputRate == routes.aOutput.rate
            else {
                throw SilentInterruption(issue: .format)
            }
            currentIssue = .output
            for stream in streams where stream.active {
                try check()
                guard let output = stream.sink as? any VoiceOutput else { throw SilentInterruption(issue: .output) }
                try output.attachVoice(patch.output(destinationA: stream.destinationA))
            }
            if bridge {
                currentIssue = .input
                try check()
                try inputs?.attach(patch, check: check)
            }
            try poll(forceInspection: true)
        } catch { try fail(error) }
    }

    private func validateRestartProfile(transition: Double) throws {
        guard let probe = transport.routes.startupProbe,
              let output = transport.endpoints["bOutput"] else { throw SilentInterruption(issue: .route) }
        let profile = probe.profile(output.deviceID)
        try check()
        guard profile == .media || profile == .voice else { throw SilentInterruption(issue: .route) }
        let elapsed = transport.now() - transition
        guard elapsed >= 0, elapsed <= 2 else { throw SilentInterruption(issue: .timing) }
    }

    private func inspectRestartFormats(first: Bool) throws -> Bool {
        let initial = try inspect()
        let restartB = !first && transport.routes.recoveryRestart
        if restartB {
            try transport.routes.validateRestartFormats(initial)
        }
        return restartB
    }

    private func sampleInputBAndStreams(_ inputs: OutputInputs, snapshot: SilentRoutes.Snapshot) throws {
        let due = transport.now() - sampledAt >= 0.20
        currentIssue = .input
        try inputs.sampleB(requireProgress: due)
        for stream in streams where stream.active {
            try sample(stream, snapshot: snapshot, requireProgress: due)
        }
    }

    func startInput(first: Bool) throws {
        try check()
        let restartB = try inspectRestartFormats(first: first)
        let transition = transport.now()
        currentIssue = .input
        guard let inputs, let adapter = transport.inputAdapter,
              let endpoint = transport.endpoints[first ? "aInput" : "bInput"]
        else { throw RunContractError.invalidIdentity }
        if restartB { try beginStartupProfile(first: first) }
        try inputs.prepare(first: first, uid: endpoint.uid, adapter: adapter)
        try check()
        let before = try inspect()
        if !restartB { try beginStartupProfile(first: first) }
        if first {
            guard transport.now() - sampledAt <= 0.35 else { throw SilentInterruption(issue: .timing) }
            try sampleInputBAndStreams(inputs, snapshot: before)
            sampledAt = transport.now()
        }
        if listening { transport.routes.beginPlayerTransition(first: first, now: transport.now) }
        try check()
        if restartB {
            try transport.routes.validateRestartFormats(inspect())
            try validateRestartProfile(transition: transition)
        }
        if !first && transport.routes.observeAlertFallback != nil {
            try transport.routes.checkInitialFallbackDefaults()
        }
        currentIssue = .input
        try startStartupInput(inputs, first: first)
        try check()
        let elapsed = transport.now() - transition
        guard elapsed >= 0, elapsed <= (first ? 0.35 : 2),
              !first || transport.now() - sampledAt <= 0.35
        else { throw SilentInterruption(issue: .timing) }
        let value = try inspect()
        if first {
            try sampleInputBAndStreams(inputs, snapshot: value)
        }
        sampledAt = transport.now()
    }

}
