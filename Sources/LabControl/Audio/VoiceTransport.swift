import ConversationCore
import Foundation

protocol VoiceTransport: AnyObject {
    var routes: SilentRoutes.Snapshot { get }
    func connect(_ patch: VoicePatch, microphones: Bool) throws
    func poll() throws
    func now() -> Double
    func sleep(_ seconds: Double)
}

extension SilentTrial {
    static func withVoice(
        endpoints: [String: Endpoint], order: StagedOrder,
        event: (String, String) throws -> Void, cancelled: () -> Bool,
        body: (any VoiceTransport) throws -> Void
    ) throws -> SilentMeasurement {
        guard let isolation = RouteIsolation.bluetoothPair(endpoints) else {
            throw RunContractError.invalidIdentity
        }
        let trial = try Self(
            endpoints: endpoints, adapter: IndependentLiveAdapter(), isolation: isolation,
            routes: SilentRoutes(endpoints: endpoints), makeSink: { try HALSilentSink(deviceID: $0) })
        return try trial.runVoice(order: order, event: event, cancelled: cancelled, body: body)
    }

    func runVoice(
        order: StagedOrder, event: (String, String) throws -> Void, cancelled: () -> Bool,
        body: (any VoiceTransport) throws -> Void
    ) throws -> SilentMeasurement {
        try withoutActuallyEscaping(event) { event in
            try withoutActuallyEscaping(cancelled) { cancelled in
                try withoutActuallyEscaping(body) { body in
                    let state = try SilentTrialState(trial: self, order: order, event: event, cancelled: cancelled)
                    return try state.run(voiceBody: body)
                }
            }
        }
    }
}

extension SilentTrialState {
    func measure() throws -> SilentPlayback.Window {
        let end = previous + 0.25
        guard previous.isFinite, end.isFinite, end > previous else {
            throw SilentInterruption(issue: .timing)
        }
        var last = previous
        var attempts = 0
        while true {
            try check()
            let time = trial.adapter.now()
            guard time.isFinite, time >= last, time - previous <= 0.5 else {
                throw SilentInterruption(issue: .timing)
            }
            if time >= end { break }
            attempts += 1
            guard attempts <= 1000 else { throw SilentInterruption(issue: .timing) }
            last = time
            currentIssue = .route
            _ = try inspect()
            let inspected = trial.adapter.now()
            guard inspected.isFinite, inspected >= last, inspected - previous <= 0.5 else {
                throw SilentInterruption(issue: .timing)
            }
            last = inspected
            if inspected < end { trial.adapter.sleep(min(0.05, end - inspected)) }
        }
        try check()
        currentIssue = .route
        let snapshot = try inspect()
        currentIssue = .input
        guard let anchor else { throw SilentInterruption(issue: .input) }
        let first = try anchor.sample(identity: true)
        let second = try peer?.sample(identity: true)
        currentIssue = .output
        let left = try sinkA.map { try sampleSink($0, old: &totalsA, format: snapshot.aOutput) }
        let right = try sinkB.map { try sampleSink($0, old: &totalsB, format: snapshot.bOutput) }
        let now = trial.adapter.now()
        let seconds = ((now - previous) * 1_000_000_000).rounded() / 1_000_000_000
        guard (0.25...0.5).contains(seconds) else { throw SilentInterruption(issue: .timing) }
        previous = now
        return .init(
            stage: policy.stage, seconds: seconds, aInput: first, bInput: second,
            aOutput: left, bOutput: right)
    }
}

struct VoiceBodyFailure: Error { let underlying: Error }
struct VoiceTransportFailure: Error {}

extension SilentTrialState {
    func handoff(_ body: (any VoiceTransport) throws -> Void) throws {
        let session = ScopedVoiceTransport(state: self, routes: try inspect())
        voiceSession = session
        do {
            try body(session)
            try session.poll(forceInspection: true)
        } catch let failure as SilentEventError {
            throw failure
        } catch IndependentCapture.Problem.cancelled {
            throw IndependentCapture.Problem.cancelled
        } catch is VoiceTransportFailure {
            throw VoiceTransportFailure()
        } catch {
            throw VoiceBodyFailure(underlying: error)
        }
    }
}

final class ScopedVoiceTransport: VoiceTransport {
    private var state: SilentTrialState?
    let routes: SilentRoutes.Snapshot
    private var patch: VoicePatch?
    private var pending: Error?
    private var sampledAt: Double
    private var inspectedAt: Double
    private var lastTime: Double

    init(state: SilentTrialState, routes: SilentRoutes.Snapshot) {
        self.state = state
        self.routes = routes
        sampledAt = state.previous
        inspectedAt = state.trial.adapter.now()
        lastTime = inspectedAt
    }

    func connect(_ patch: VoicePatch, microphones: Bool) throws {
        guard !microphones, let state, self.patch == nil else {
            patch.invalidate()
            try fail(SilentInterruption(issue: .route))
        }
        self.patch = patch
        do {
            guard !patch.aToB.snapshot().invalidated, !patch.bToA.snapshot().invalidated,
                patch.aToB.inputRate == routes.aInput.rate, patch.aToB.outputRate == routes.bOutput.rate,
                patch.bToA.inputRate == routes.bInput.rate, patch.bToA.outputRate == routes.aOutput.rate
            else { throw SilentInterruption(issue: .format) }
            try poll(forceInspection: true)
            state.currentIssue = .output
            guard let outputA = state.sinkA as? any VoiceOutput,
                let outputB = state.sinkB as? any VoiceOutput
            else { throw SilentInterruption(issue: .output) }
            try outputA.attachVoice(patch.output(destinationA: true))
            try outputB.attachVoice(patch.output(destinationA: false))
            try poll(forceInspection: true)
        } catch {
            try fail(error)
        }
    }

    func poll() throws { try poll(forceInspection: false) }

    fileprivate func poll(forceInspection: Bool) throws {
        if let pending { throw pending }
        guard let state else { throw VoiceTransportFailure() }
        do {
            try state.check()
            let time = state.trial.adapter.now()
            guard time.isFinite, time >= lastTime else { throw SilentInterruption(issue: .timing) }
            lastTime = time
            let elapsed = time - sampledAt
            // Allow one scheduling interval beyond 250 ms, but never accept an unobserved long gap.
            guard elapsed >= 0, elapsed <= 0.35 else { throw SilentInterruption(issue: .timing) }
            if let patch, patch.aToB.snapshot().invalidated || patch.bToA.snapshot().invalidated {
                throw SilentInterruption(issue: .input)
            }
            let due = elapsed >= 0.20
            if forceInspection || due || time - inspectedAt >= 0.05 {
                state.currentIssue = .route
                let snapshot = try state.inspect()
                inspectedAt = state.trial.adapter.now()
                guard inspectedAt.isFinite, inspectedAt >= lastTime, inspectedAt - sampledAt <= 0.35 else {
                    throw SilentInterruption(issue: .timing)
                }
                lastTime = inspectedAt
                if due { try sampleProgress(state, snapshot: snapshot) }
            }
        } catch {
            try fail(error)
        }
    }

    private func sampleProgress(_ state: SilentTrialState, snapshot: SilentRoutes.Snapshot) throws {
        state.currentIssue = .input
        guard let anchor = state.anchor, let peer = state.peer else {
            throw SilentInterruption(issue: .input)
        }
        let first = try anchor.sample(identity: false)
        let second = try peer.sample(identity: false)
        guard first.frames > 0, second.frames > 0 else { throw SilentInterruption(issue: .input) }
        state.currentIssue = .output
        guard let sinkA = state.sinkA, let sinkB = state.sinkB else {
            throw SilentInterruption(issue: .output)
        }
        let left = try state.sampleSink(sinkA, old: &state.totalsA, format: snapshot.aOutput)
        let right = try state.sampleSink(sinkB, old: &state.totalsB, format: snapshot.bOutput)
        guard left.frames > 0, left.callbacks > 0, right.frames > 0, right.callbacks > 0 else {
            throw SilentInterruption(issue: .output)
        }
        let finished = state.trial.adapter.now()
        guard finished.isFinite, finished >= lastTime, finished - sampledAt <= 0.35 else {
            throw SilentInterruption(issue: .timing)
        }
        sampledAt = finished
        lastTime = finished
    }

    func now() -> Double { state?.trial.adapter.now() ?? lastTime }

    func sleep(_ seconds: Double) {
        guard let state, seconds.isFinite, seconds > 0, pending == nil else { return }
        let start = now()
        let end = start + seconds
        var requested = 0.0
        var attempts = 0
        guard start.isFinite, end.isFinite, end > start else {
            do { try fail(SilentInterruption(issue: .timing)) } catch { pending = error }
            return
        }
        while true {
            do { try poll() } catch {
                pending = error
                return
            }
            let time = now()
            guard time.isFinite, time >= lastTime else {
                do { try fail(SilentInterruption(issue: .timing)) } catch { pending = error }
                return
            }
            lastTime = time
            if time >= end { return }
            let remaining = min(0.02, end - time)
            requested += remaining
            attempts += 1
            guard attempts <= 1_000_000, requested <= seconds * 100 + 2 else {
                do { try fail(SilentInterruption(issue: .timing)) } catch { pending = error }
                return
            }
            state.trial.adapter.sleep(remaining)
        }
    }

    func invalidate() {
        patch?.invalidate()
        patch = nil
        state = nil
    }

    private func fail(_ error: Error) throws -> Never {
        let current = state
        invalidate()
        if error is SilentEventError { throw error }
        if let problem = error as? IndependentCapture.Problem, case .cancelled = problem { throw error }
        if error is VoiceTransportFailure { throw error }
        current?.record(error)
        throw VoiceTransportFailure()
    }
}
