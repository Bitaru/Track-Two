import ConversationCore
import Foundation

struct SilentTrial {
    let endpoints: [String: Endpoint]
    let adapter: any IndependentAdapter
    let isolation: RouteIsolation
    let routes: SilentRoutes
    let makeSink: (UInt32) throws -> any SilentSink

    static func live(
        endpoints: [String: Endpoint], order: StagedOrder,
        event: (String, String) throws -> Void, cancelled: () -> Bool
    ) throws -> SilentMeasurement {
        guard let isolation = RouteIsolation.bluetoothPair(endpoints) else {
            throw RunContractError.invalidIdentity
        }
        let trial = try Self(
            endpoints: endpoints, adapter: IndependentLiveAdapter(), isolation: isolation,
            routes: SilentRoutes(endpoints: endpoints), makeSink: { try HALSilentSink(deviceID: $0) })
        return try trial.run(order: order, event: event, cancelled: cancelled)
    }

    func run(
        order: StagedOrder, event: (String, String) throws -> Void, cancelled: () -> Bool
    ) throws -> SilentMeasurement {
        try withoutActuallyEscaping(event) { event in
            try withoutActuallyEscaping(cancelled) { cancelled in
                let state = try SilentTrialState(trial: self, order: order, event: event, cancelled: cancelled)
                return try state.run()
            }
        }
    }
}

struct SilentEventError: Error { let underlying: Error }
struct SilentInterruption: Error { let issue: SilentIssue }
private struct ActivePaths {
    let anchor: Bool
    let peer: Bool
    let aOutput: Bool
    let bOutput: Bool
}

final class SilentTrialState {
    let trial: SilentTrial
    let order: StagedOrder
    let event: (String, String) throws -> Void
    let cancelled: () -> Bool
    let inputA: Endpoint
    let inputB: Endpoint
    let outputA: Endpoint
    let outputB: Endpoint
    var policy: SilentPlayback
    var windows: [SilentPlayback.Window] = []
    var transitions: [SilentTransition] = []
    var issue: SilentIssue?
    var escaped: Error?
    var anchor: StagedCapture.Source?
    var peer: StagedCapture.Source?
    var inputAStarted = false
    var inputBStarted = false
    var sinkA: (any SilentSink)?
    var sinkB: (any SilentSink)?
    var activeA = false
    var activeB = false
    var totalsA: SilentTotals?
    var totalsB: SilentTotals?
    var heartbeat: Double
    var previous: Double
    var currentIssue: SilentIssue = .route
    var cleanupFailed = false
    var cleanupStatus: Int32?
    var voiceSession: ScopedVoiceTransport?
    var cleanedUp = false

    init(
        trial: SilentTrial, order: StagedOrder, event: @escaping (String, String) throws -> Void,
        cancelled: @escaping () -> Bool
    ) throws {
        guard let inputA = trial.endpoints["aInput"], let inputB = trial.endpoints["bInput"],
            let outputA = trial.endpoints["aOutput"], let outputB = trial.endpoints["bOutput"]
        else { throw RunContractError.invalidIdentity }
        self.trial = trial
        self.order = order
        self.event = event
        self.cancelled = cancelled
        self.inputA = inputA
        self.inputB = inputB
        self.outputA = outputA
        self.outputB = outputB
        policy = SilentPlayback(order: order)
        heartbeat = trial.adapter.now()
        previous = heartbeat
    }

    func run(voiceBody: ((any VoiceTransport) throws -> Void)? = nil) throws -> SilentMeasurement {
        do {
            try execute(voiceBody: voiceBody)
        } catch let failure as SilentEventError {
            escaped = failure.underlying
        } catch IndependentCapture.Problem.cancelled {
            escaped = IndependentCapture.Problem.cancelled
        } catch let failure as VoiceBodyFailure {
            escaped = failure.underlying
        } catch is VoiceTransportFailure {
            // The transport already recorded the incident.
        } catch {
            record(error)
        }
        voiceSession?.invalidate()
        voiceSession = nil
        cleanup()
        if escaped == nil && cancelled() { escaped = IndependentCapture.Problem.cancelled }
        if let escaped { throw escaped }
        return .init(
            synthetic: !(trial.adapter is IndependentLiveAdapter), order: order, windows: windows,
            transitions: transitions, finding: policy.finding, stage: policy.stage,
            issue: issue, recovered: !cleanupFailed)
    }

    func execute(voiceBody: ((any VoiceTransport) throws -> Void)? = nil) throws {
        try check()
        try trial.isolation.wait(
            now: trial.adapter.now, sleep: trial.adapter.sleep,
            cancelled: cancelled, event: emit)
        try switchStage()
        while policy.finding == nil {
            let stage = policy.stage
            let window = try measure()
            try policy.observe(window)
            windows.append(window)
            if policy.finding == nil && policy.stage != stage {
                if let voiceBody, policy.stage == .second {
                    try handoff(voiceBody)
                    return
                }
                try switchStage()
            }
        }
    }

    func emit(_ kind: String, _ detail: String) throws {
        do { try event(kind, detail) } catch { throw SilentEventError(underlying: error) }
    }

    func check() throws {
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        let now = trial.adapter.now()
        if now - heartbeat >= 1 {
            try emit("progress", "Silent playback: \(policy.stage.rawValue).")
            heartbeat = now
        }
    }

    func inspect() throws -> SilentRoutes.Snapshot {
        try trial.routes.inspect(
            aInput: inputAStarted, bInput: inputBStarted,
            aOutput: activeA, bOutput: activeB)
    }

}

extension SilentTrialState {
    func switchStage() throws {
        let start = policy.stage == .anchor ? trial.adapter.now() : previous
        try check()
        try emit("silentStage", policy.stage.rawValue)
        try check()
        currentIssue = .route
        _ = try inspect()
        try checkTransition(start)
        let ongoing = ActivePaths(anchor: inputAStarted, peer: inputBStarted, aOutput: activeA, bOutput: activeB)
        try startInput(start: start)
        try check()
        try stopUnwantedOutputs()
        currentIssue = .route
        _ = try inspect()
        try check()
        try checkTransition(start)
        try startOutput(start: start)
        try check()
        currentIssue = .route
        let snapshot = try inspect()
        try checkTransition(start)
        let requireProgress = trial.adapter.now() - start >= 0.25
        try rebase(snapshot, ongoing: ongoing, requireProgress: requireProgress)
        try checkTransition(start)
        previous = trial.adapter.now()
        transitions.append(.init(stage: policy.stage, routes: snapshot))
    }

    fileprivate func startInput(start: Double) throws {
        let first = anchor == nil
        guard first || (policy.stage == .baseline && peer == nil) else { return }
        currentIssue = .input
        let source = try StagedCapture.Source(
            uid: first ? inputA.uid : inputB.uid, adapter: trial.adapter, identity: true)
        if first { anchor = source } else { peer = source }
        try check()
        currentIssue = .route
        _ = try inspect()
        try checkTransition(start)
        try check()
        currentIssue = .input
        try source.start()
        if first { inputAStarted = true } else { inputBStarted = true }
    }

    fileprivate func stopUnwantedOutputs() throws {
        if activeA && !policy.wantsAOutput { try stopOutput(first: true) }
        if activeB && !policy.wantsBOutput { try stopOutput(first: false) }
    }

    fileprivate func stopOutput(first: Bool) throws {
        let sink = first ? sinkA : sinkB
        if first {
            sinkA = nil
            activeA = false
            totalsA = nil
        } else {
            sinkB = nil
            activeB = false
            totalsB = nil
        }
        currentIssue = .output
        var stopError: Error?
        do { try sink?.stop() } catch { stopError = error }
        currentIssue = .route
        try trial.routes.allowOutputQuiescence(aOutput: first, bOutput: !first)
        if let stopError {
            if let status = stopError as? SilentSinkError { cleanupStatus = status.status }
            cleanupFailed = true
            throw SilentInterruption(issue: .cleanup)
        }
        try check()
    }

    fileprivate func startOutput(start: Double) throws {
        let first = policy.wantsAOutput && !activeA
        guard first || (policy.wantsBOutput && !activeB) else { return }
        currentIssue = .output
        let sink = try trial.makeSink(first ? outputA.deviceID : outputB.deviceID)
        if first { sinkA = sink } else { sinkB = sink }
        try check()
        currentIssue = .route
        _ = try inspect()
        try checkTransition(start)
        try check()
        currentIssue = .output
        try sink.start()
        if first { activeA = true } else { activeB = true }
        try check()
        currentIssue = .route
        _ = try inspect()
        try checkTransition(start)
    }

    fileprivate func checkTransition(_ start: Double) throws {
        let elapsed = trial.adapter.now() - start
        guard elapsed >= 0, elapsed <= 0.5 else { throw SilentInterruption(issue: .timing) }
    }

}

extension SilentTrialState {
    func sampleSink(
        _ sink: any SilentSink, old: inout SilentTotals?, format: SilentRoutes.Format
    ) throws -> SilentPlayback.Output {
        let value = try sink.snapshot()
        guard value.rate == format.rate, value.channels == format.channels,
            value.rate.isFinite, value.rate > 0, value.channels > 0
        else { throw SilentInterruption(issue: .format) }
        guard let prior = old else {
            old = value
            return .init(callbacks: 0, frames: 0)
        }
        guard value.callbacks >= prior.callbacks, value.frames >= prior.frames else {
            throw SilentInterruption(issue: .output)
        }
        old = value
        return .init(callbacks: value.callbacks - prior.callbacks, frames: value.frames - prior.frames)
    }

    fileprivate func rebase(
        _ snapshot: SilentRoutes.Snapshot, ongoing: ActivePaths,
        requireProgress: Bool
    ) throws {
        if let anchor, ongoing.anchor { try rebaseInput(anchor, requireProgress: requireProgress) }
        if let peer, ongoing.peer { try rebaseInput(peer, requireProgress: requireProgress) }
        currentIssue = .output
        if let sinkA, activeA {
            let sample = try sampleSink(sinkA, old: &totalsA, format: snapshot.aOutput)
            try requireOutput(sample, required: requireProgress && ongoing.aOutput)
        }
        if let sinkB, activeB {
            let sample = try sampleSink(sinkB, old: &totalsB, format: snapshot.bOutput)
            try requireOutput(sample, required: requireProgress && ongoing.bOutput)
        }
    }

    fileprivate func rebaseInput(_ source: StagedCapture.Source, requireProgress: Bool) throws {
        currentIssue = .input
        let sample = try source.sample(identity: true)
        if requireProgress && (sample.frames == 0 || sample.nonzeroSamples == 0) {
            throw SilentInterruption(issue: .timing)
        }
    }

    fileprivate func requireOutput(_ sample: SilentPlayback.Output, required: Bool) throws {
        if required && (sample.frames == 0 || sample.callbacks == 0) {
            throw SilentInterruption(issue: .timing)
        }
    }

}

extension SilentTrialState {
    func record(_ error: Error) {
        if let interrupted = error as? SilentInterruption {
            issue = interrupted.issue
        } else if let blocked = error as? SilentRoutes.Blocked, blocked == .formatChanged {
            issue = .format
        } else {
            issue = currentIssue
        }
        let status = (error as? SilentSinkError)?.status ?? cleanupStatus
        let detail = status.map { "\(issue!.rawValue): OSStatus \($0)" } ?? issue!.rawValue
        reportEvent("incident", detail)
    }

    fileprivate func reportEvent(_ kind: String, _ detail: String) {
        do { try emit(kind, detail) } catch let failure as SilentEventError {
            if escaped == nil { escaped = failure.underlying }
        } catch {
            if escaped == nil { escaped = error }
        }
    }

    fileprivate func cleanupSink(_ sink: (any SilentSink)?, first: Bool, active: Bool) {
        guard let sink else { return }
        do { try sink.stop() } catch {
            cleanupFailed = true
            if cleanupStatus == nil { cleanupStatus = (error as? SilentSinkError)?.status }
        }
        if active {
            do { try trial.routes.allowOutputQuiescence(aOutput: first, bOutput: !first) } catch {
                cleanupFailed = true
            }
        }
    }

    func cleanup() {
        guard !cleanedUp else { return }
        cleanedUp = true
        voiceSession?.invalidate()
        voiceSession = nil
        let left = sinkA
        let right = sinkB
        let leftActive = activeA
        let rightActive = activeB
        let first = anchor
        let second = peer
        sinkA = nil
        sinkB = nil
        activeA = false
        activeB = false
        anchor = nil
        peer = nil
        inputAStarted = false
        inputBStarted = false
        cleanupSink(left, first: true, active: leftActive)
        cleanupSink(right, first: false, active: rightActive)
        second?.session.stop()
        first?.session.stop()
        reportEvent("stopped", "Silent playback streams stopped.")
        do {
            try trial.isolation.wait(
                now: trial.adapter.now, sleep: trial.adapter.sleep,
                cancelled: { false }, event: emit)
            _ = try trial.routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
        } catch let failure as SilentEventError {
            cleanupFailed = true
            if escaped == nil { escaped = failure.underlying }
        } catch { cleanupFailed = true }
        if cleanupFailed {
            if issue == nil { issue = .cleanup }
            let detail = cleanupStatus.map { "cleanup: OSStatus \($0)" } ?? "cleanup"
            reportEvent("incident", detail)
        }
    }
}
