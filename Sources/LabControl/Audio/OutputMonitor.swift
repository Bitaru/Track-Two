import ConversationCore
import Foundation

final class OutputMonitor: VoiceTransport {
    enum Purpose { case control, bridge, recovery }
    let transport: OutputTransport
    var event: ((String, String) throws -> Void)?
    var cancelled: (() -> Bool)?
    var streams: [OutputStream] = []
    var starts: [OutputStart] = []
    var inputs: OutputInputs?
    var patch: VoicePatch?
    var issue: SilentIssue?
    var currentIssue: SilentIssue = .route
    var escaped: Error?
    var recovered = true
    var localStopSucceeded = true
    var closed = false
    private var entered = false
    private var heartbeat: Double
    var sampledAt: Double
    private var inspectedAt: Double
    private var lastTime: Double
    private var pending: Error?
    private var snapshot: SilentRoutes.Snapshot?
    private var baseline: SilentRoutes.Snapshot?
    private var playbackDefaultsFailed = false
    private var releaseHandoff: (ListeningRelease.SharedOutput?, ListeningRelease.Credit?)?
    var startupProfile: String?
    var trackingStartupProfile = false
    private let options: OutputTransport.Listening?
    var listening: Bool { options != nil }
    private(set) var fastSwitch = false
    let bridge: Bool
    let recovery: Bool
    var routes: SilentRoutes.Snapshot { snapshot! }
    init(
        transport: OutputTransport, event: @escaping (String, String) throws -> Void,
        cancelled: @escaping () -> Bool, bridge: Bool = false, recovery: Bool = false,
        options: OutputTransport.Listening? = nil
    ) {
        self.transport = transport
        self.options = options
        self.bridge = bridge
        self.recovery = recovery
        self.event = event
        self.cancelled = cancelled
        let time = transport.now()
        heartbeat = time; sampledAt = time; inspectedAt = time; lastTime = time
    }
    func run(mode: OutputMode, body: (any VoiceTransport) throws -> Void) throws -> OutputPreflight {
        guard !entered, !closed else { throw VoiceTransportFailure() }
        entered = true
        if mode.usesMicrophones { inputs = OutputInputs(settling: bridge || recovery || listening) }
        var retireDisconnectedRoutes = false
        do {
            try withMediaReturnDiagnostic(when: {
                self.options?.release.isMacAudio == true && !self.bridge && !mode.usesMicrophones
            }, operation: {
                self.releaseHandoff = try self.options?.release.takeSharedOutput(
                    for: self.transport.routes, resumingMedia: self.listening && !self.bridge && !mode.usesMicrophones)
            })
            try check()
            if options?.release.isMacAudio == true && !bridge {
                let routes = transport.routes
                routes.playback = PlaybackDefaults(routes: routes, now: transport.now) { [weak self] kind, detail in
                    try self?.emit(kind, detail)
                }
                try routes.playback?.stage("readiness")
            }
            try withMediaReturnDiagnostic(when: {
                self.transport.routes.pendingMediaReturn != nil || self.transport.routes.mediaReturnObserved
            }, operation: { try self.prepareReadiness() })
            try withMediaReturnDiagnostic(
                when: { self.transport.routes.mediaReturnObserved && !self.streams.contains(where: { $0.active }) },
                operation: { try self.warmup(mode: mode) })
            try handoff(body)
        } catch let failure as SilentEventError {
            escaped = failure.underlying
        } catch IndependentCapture.Problem.cancelled {
            escaped = IndependentCapture.Problem.cancelled
        } catch is VoiceTransportFailure {
            // The monitor recorded the incident before invalidating the session.
        } catch let failure as VoiceBodyFailure {
            if recovery && issue != nil && failure.underlying is RecoveryDisconnect {
                retireDisconnectedRoutes = true
            } else {
                escaped = failure.underlying
            }
        } catch {
            if listening && baseline == nil { reportRouteFailure(error, cleanup: false) }
            record(error)
        }
        return try complete(retireDisconnectedRoutes: retireDisconnectedRoutes)
    }
    private func complete(retireDisconnectedRoutes: Bool) throws -> OutputPreflight {
        transport.routes.playback?.endWarmup()
        transport.routes.sharedOutput = nil
        transport.routes.clearMediaReturn()
        defer { transport.routes.playback = nil }
        transport.routes.cancelBridgeDefaults()
        invalidate()
        if let shutdown = transport.recoveryShutdown, recovery {
            return try shutdownRecovery(shutdown, retireDisconnectedRoutes: retireDisconnectedRoutes)
        }
        // Listening readiness precedes every input and sink construction. A rejection
        // here is a startup failure, not a second, unconfirmed headset release.
        if !listening || baseline != nil {
            cleanup(retireDisconnectedRoutes: retireDisconnectedRoutes)
        }
        defer { inputs = nil }
        streams.removeAll()
        if escaped == nil && cancelled?() == true { escaped = IndependentCapture.Problem.cancelled }
        (event, cancelled) = (nil, nil)
        switch escaped as? IndependentCapture.Problem {
        case .cancelled where listening && baseline != nil
            && (!recovered || issue != nil || inputs?.failure != nil):
            break
        default: if let escaped { throw escaped }
        }
        return OutputPreflight(
            synthetic: transport.synthetic, starts: starts, issue: issue, recovered: recovered,
            inputStages: inputs?.stages, localStopSucceeded: recovery ? localStopSucceeded : nil,
            inputFailure: inputs?.failure)
    }
    private func prepareReadiness() throws {
        if let options {
            transport.routes.clearMediaReturn()
            let (shared, credit) = releaseHandoff ?? (nil, nil)
            releaseHandoff = nil
            let pending = shared?.idleReleaseTime != nil ? shared : nil
            transport.routes.sharedOutput = pending == nil ? shared : nil
            transport.routes.pendingMediaReturn = pending.map { ($0, transport.now) }
            let validatePair = shared?.requiresPairValidation == true
            if validatePair { try transport.routes.playbackValidateEndpoints() }
            let ready = try options.readiness.wait(
                binding: (transport.routes, transport.endpoints),
                now: transport.now, sleep: transport.sleep,
                cancelled: { self.cancelled?() == true }, event: emit,
                releaseCredit: credit, credited: { self.fastSwitch = true })
            if transport.routes.mediaReturnObserved {
                transport.routes.sharedOutput = transport.routes.pendingMediaReturn?.shared
            }
            transport.routes.pendingMediaReturn = nil
            if validatePair && transport.routes.sharedOutput?.idleReleaseTime == nil {
                try transport.routes.playbackValidateEndpoints()
            }
            if validatePair {
                _ = try inspect()
                baseline = ready
            } else {
                baseline = ready
                _ = try inspect()
            }
            if transport.routes.mediaReturnObserved {
                try emit("mediaReturnDiagnostic",
                         "stage=readiness reason=accepted interruptions=\(transport.routes.mediaReturnInterruptions)")
            }
        } else {
            try transport.isolation.wait(
                now: transport.now, sleep: transport.sleep,
                cancelled: { self.cancelled?() == true }, event: emit)
            _ = try inspect()
        }
    }
    func check() throws {
        if cancelled?() == true { throw IndependentCapture.Problem.cancelled }
        let time = transport.now()
        guard time.isFinite, time >= lastTime else { throw SilentInterruption(issue: .timing) }
        lastTime = time
        if time - heartbeat >= 1 {
            try emit("progress", "Output control: monitoring playback.")
            heartbeat = transport.now()
        }
    }
    func inspect() throws -> SilentRoutes.Snapshot {
        currentIssue = .route
        let read = {
            try self.transport.routes.inspect(
                aInput: self.inputs?.activeA == true, bInput: self.inputs?.activeB == true,
                aOutput: self.streams.contains { $0.destinationA && $0.active },
                bOutput: self.streams.contains { !$0.destinationA && $0.active })
        }
        let value: SilentRoutes.Snapshot
        do {
            value = try recovery ? recoveryRead(read) : read()
            if recovery && inputs?.activeB == true && inputs?.activeA != true
                && !streams.contains(where: { $0.active }) && transport.routes.recoveryAlignmentReady {
                try transport.routes.finishBridgeDefaults(cancelled: { self.cancelled?() == true })
            }
        } catch {
            if transport.routes.playback != nil && transport.routes.defaultFailure != nil {
                playbackDefaultsFailed = true
            }
            if trackingStartupProfile { try observeStartupProfile() }
            reportRouteFailure(error, cleanup: false)
            throw error
        }
        if trackingStartupProfile { try observeStartupProfile() }
        for stream in streams where stream.active { stream.registered = true }
        snapshot = value
        inspectedAt = transport.now()
        return value
    }
}
extension OutputMonitor {
    func poll() throws { try poll(forceInspection: false) }
    func poll(forceInspection: Bool, finalSample: Bool = false) throws {
        if let pending { throw pending }
        guard !closed else { throw VoiceTransportFailure() }
        do {
            try check()
            let time = transport.now()
            let elapsed = time - sampledAt
            guard elapsed >= 0, elapsed <= 0.35 else { throw SilentInterruption(issue: .timing) }
            if let patch, patch.aToB.snapshot().invalidated || patch.bToA.snapshot().invalidated {
                throw SilentInterruption(issue: .output)
            }
            let due = elapsed >= 0.20
            if forceInspection || due || time - inspectedAt >= 0.05 {
                let value = try inspect()
                guard transport.now() - sampledAt <= 0.35 else { throw SilentInterruption(issue: .timing) }
                if due || finalSample { try samplePaths(value, due: due, started: time) }
            }
        } catch { try fail(error) }
    }
    func now() -> Double { closed ? lastTime : transport.now() }
    func sleep(_ seconds: Double) {
        guard !closed, seconds.isFinite, seconds > 0, pending == nil else { return }
        let end = now() + seconds
        var stagnant = 0
        while now() < end {
            let before = now()
            do { try poll() } catch {
                pending = error
                return
            }
            let remaining = min(0.02, end - now())
            if remaining > 0 { transport.sleep(remaining) }
            stagnant = now() == before ? stagnant + 1 : 0
            if stagnant >= 100 {
                do { try fail(SilentInterruption(issue: .timing)) } catch { pending = error }
                return
            }
        }
        do { try poll() } catch { pending = error }
    }
    func fail(_ error: Error) throws -> Never {
        invalidate()
        if error is SilentEventError { throw error }
        if let problem = error as? IndependentCapture.Problem, case .cancelled = problem { throw error }
        if error is VoiceTransportFailure { throw error }
        record(error)
        throw VoiceTransportFailure()
    }
    private func invalidate() {
        patch?.invalidate()
        patch = nil
        closed = true
    }
    private func record(_ error: Error) {
        if transport.routes.playback != nil && transport.routes.defaultFailure != nil {
            playbackDefaultsFailed = true
        }
        if recovery, let failure = error as? RecoveryReadFailure { reportRead(failure, phase: "monitor") }
        if let failure = error as? SilentSinkError, let status = failure.stopStatus, recovery || listening {
            localStopSucceeded = false
            if recovery { report("recoveryStopFailure", "role=unknown status=\(status)") }
        }
        if transport.routes.playback != nil && transport.routes.defaultFailure != nil {
            issue = .route
        } else if let interruption = error as? SilentInterruption {
            issue = interruption.issue
        } else if let blocked = error as? SilentRoutes.Blocked, blocked == .formatChanged {
            issue = .format
        } else if let cause = error as? IndependentCapture.Problem, case .unsupportedFormat = cause {
            issue = .format
        } else {
            issue = currentIssue
        }
        report("incident", issue!.rawValue)
    }
    private func stopStreams(checkpoint: (RecoveryStopPhase) -> Void) {
        for stream in streams.reversed() {
            checkpoint(stream.destinationA ? .outputA : .outputB)
            do {
                try stream.sink.stop()
            } catch {
                localStopSucceeded = false
                if recovery, let failure = error as? SilentSinkError {
                    let role = stream.destinationA ? "aOutput" : "bOutput"
                    report("recoveryStopFailure", "role=\(role) status=\(failure.status)")
                }
            }
            if stream.registered {
                do {
                    try transport.routes.allowOutputQuiescence(
                        aOutput: stream.destinationA, bOutput: !stream.destinationA)
                } catch {
                    localStopSucceeded = false
                    if recovery, let failure = error as? RecoveryReadFailure { reportRead(failure, phase: "cleanup") }
                }
            }
        }
        inputs?.stop(checkpoint: checkpoint)
    }
    func cleanup(retireDisconnectedRoutes: Bool, checkpoint: (RecoveryStopPhase) -> Void = { _ in }) {
        stopStreams(checkpoint: checkpoint)
        if listening { reportTeardownContext() }
        if !localStopSucceeded { recovered = false }
        if recovery {
            report("recoveryStop", localStopSucceeded ? "succeeded" : "failed")
        } else {
            report("stopped", localStopSucceeded ? "Output control streams stopped."
                : "Output control stream stop failed.")
        }
        checkpoint(.idle)
        if retireDisconnectedRoutes {
            recovered = false
            report("recoveryIdle", "unavailable")
            if !localStopSucceeded { report("incident", "cleanup") }
            return
        }
        let idleConfirmed = listening ? confirmListeningRelease() : confirmIdle()
        if recovery { report("recoveryIdle", idleConfirmed ? "confirmed" : "unavailable") }
        if !recovered {
            if issue == nil { issue = .cleanup }
            report("incident", "cleanup")
        }
    }
    private func confirmListeningRelease() -> Bool {
        guard let baseline, let release = options?.release else {
            recovered = false
            return false
        }
        var context = ListeningRelease.Context(
            now: transport.now, sleep: transport.sleep, defaultsFailed: playbackDefaultsFailed,
            canContinue: recovered && issue == nil && inputs?.failure == nil,
            creditAllowed: escaped == nil || (escaped as? IndependentCapture.Problem).map {
                if case .cancelled = $0 { return true }; return false
            } == true,
            onDefaultsFailure: { error in
                self.reportRouteFailure(error, cleanup: true)
                if self.issue == nil {
                    self.issue = .route
                    self.report("incident", SilentIssue.route.rawValue)
                }
            })
        let cancelledCleanly = (escaped as? IndependentCapture.Problem).map {
            if case .cancelled = $0 { return true }; return false
        } == true || (escaped == nil && cancelled?() == true)
        context.leavingConversation = options?.conversation == true && cancelledCleanly
            && recovered && issue == nil && inputs?.failure == nil && localStopSucceeded
            && starts.contains(where: { $0.destinationA }) && starts.contains(where: { !$0.destinationA })
        defer { playbackDefaultsFailed = context.defaultsFailed }
        do {
            try release.wait(routes: transport.routes, baseline: baseline, context: &context, event: emit)
            return true
        } catch let failure as SilentEventError {
            recovered = false
            if escaped == nil { escaped = failure.underlying }
        } catch {
            recovered = false
            if error is SilentRoutes.Blocked || error is RecoveryReadFailure {
                reportRouteFailure(error, cleanup: true)
            }
            report("releaseFailure", "Listening release could not be confirmed.")
        }
        return false
    }
    private func confirmIdle() -> Bool {
        do {
            let verifyIdle = {
                try self.transport.isolation.wait(
                    now: self.transport.now, sleep: self.transport.sleep, cancelled: { false }, event: self.emit)
                do {
                    let read = {
                        try self.transport.routes.inspect(
                            aInput: false, bInput: false, aOutput: false, bOutput: false)
                    }
                    return try self.recovery ? recoveryRead(read) : read()
                } catch {
                    self.reportRouteFailure(error, cleanup: true)
                    throw error
                }
            }
            _ = try recovery ? recoveryRead(verifyIdle) : verifyIdle()
            return true
        } catch let failure as SilentEventError {
            recovered = false
            if escaped == nil { escaped = failure.underlying }
        } catch {
            recovered = false
            if recovery, let failure = error as? RecoveryReadFailure { reportRead(failure, phase: "cleanup") }
        }
        return false
    }
}
