import CoreAudio
import Foundation

/// Control-thread guard. A running-device flag is not evidence of callback progress.
final class SilentRoutes {
    let endpoints: [Endpoint]
    let defaults: () throws -> AudioDefaults
    let observe: (Endpoint, Bool) throws -> Observation
    let initialDefaults: AudioDefaults
    private var acceptedDefaults: AudioDefaults?
    private var recoveryDefaults = false
    var startupProbe: StartupRouteProbe?
    var playback: PlaybackDefaults?
    var sharedOutput: ListeningRelease.SharedOutput?
    var playbackHidden: ((UInt32) throws -> Bool)?
    var recoveryRestartFormats: Snapshot?
    var recoveryRestart: Bool { recoveryRestartFormats != nil }
    var validateAlignment: ((AudioDefaults) throws -> Void)?
    var commitAlignment: ((AudioDefaults) throws -> Void)?
    var observeAlertFallback: ((AudioDefaults) throws -> Void)?
    var defaultFailure: String?
    var routeFailure: String?
    private(set) var releaseFailureIndex: Int?
    private var bridgeWindow: BridgeWindow?
    private var previous: Snapshot?
    private var started = [false, false, false, false]
    private var quiescing = [false, false, false, false]
    init(
        endpoints: [String: Endpoint],
        defaults: @escaping () throws -> AudioDefaults = audioDefaults,
        observe: @escaping (Endpoint, Bool) throws -> Observation = { try $0.silentObservation(input: $1) }
    ) throws {
        self.endpoints = try Self.validateSelection(endpoints)
        self.defaults = defaults
        self.observe = observe
        initialDefaults = try defaults()
    }

    func beginBridgeDefaults(
        now: @escaping () -> Double, event: @escaping (String) throws -> Void, recovery: Bool = false
    ) {
        recoveryDefaults = recovery
        let system = initialDefaults.systemOutput
        let eligible = system != kAudioObjectUnknown && system != kAudioObjectSystemObject
            && !endpoints.contains(where: { $0.deviceID == system }) && (startupProbe?.isBuiltIn(system) ?? false)
        let alertFallbackEligible = recovery && observeAlertFallback != nil
            && initialDefaults.input == endpoints[0].deviceID
            && initialDefaults.output == endpoints[2].deviceID
            && initialDefaults.systemOutput == endpoints[3].deviceID
        bridgeWindow = BridgeWindow(
            now: now, event: event, recovery: recovery, builtInEligible: eligible,
            alertFallbackEligible: alertFallbackEligible, startedAt: now())
    }

    var bridgeDefaultsReady: Bool {
        guard let window = bridgeWindow, window.departed else { return true }
        return window.candidate != nil && (window.observedAt ?? window.since) - window.since >= 0.5
    }

    var recoveryAlignmentReady: Bool {
        guard let window = bridgeWindow, window.recovery,
            window.builtInEligible || window.alertFallbackPending,
            let candidate = window.candidate, candidate != initialDefaults,
            let observedAt = window.observedAt else { return false }
        return observedAt - window.since >= 0.5
    }

    func finishBridgeDefaults(cancelled: () -> Bool = { false }) throws {
        guard let window = bridgeWindow else { return }
        bridgeWindow = nil
        guard window.departed else { return }
        guard let candidate = window.candidate, let observedAt = window.observedAt,
            observedAt - window.since >= 0.5
        else {
            defaultFailure = "unsettled"
            try window.event("unsettled")
            throw Blocked.defaultsChanged
        }
        let builtInAlignment = window.builtInEligible && candidate != initialDefaults
        if builtInAlignment || window.alertFallbackPending {
            do { try validateAlignment?(candidate) } catch { try handleDefaultError(error) }
            if window.recovery {
                let time = window.now()
                guard time.isFinite, time >= observedAt, time <= window.startedAt + 3,
                    time - observedAt <= 0.25 else {
                    defaultFailure = "unsettled"
                    try window.event("unsettled")
                    throw Blocked.defaultsChanged
                }
            }
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            if window.alertFallbackPending { try revalidateFallback(candidate, window: window, observedAt: observedAt) }
            do { try commitAlignment?(candidate) } catch { try handleDefaultError(error) }
        }
        acceptedDefaults = candidate
        defaultFailure = nil
        let detail = window.alertFallbackPending ? "builtInFallback"
            : candidate == initialDefaults ? "restored" : builtInAlignment ? "builtInAligned" : "aligned"
        try window.event(detail)
    }

    func cancelBridgeDefaults() {
        bridgeWindow = nil
    }

    func readDefaults() throws -> AudioDefaults {
        do { return try defaults() } catch {
            try handleDefaultError(error)
        }
    }

    private func handleDefaultError(_ error: Error) throws -> Never {
        if let fault = error as? RecoveryRouteFault {
            defaultFailure = fault.detail
            throw Blocked.defaultsChanged
        }
        if let failure = error as? RecoveryReadFailure {
            defaultFailure = RecoveryRouteFault.readDetail(failure) ?? "read"
            throw failure
        }
        if let blocked = error as? Blocked, blocked == .deviceChanged || blocked == .selection {
            routeFailure = "identity"
            throw blocked
        }
        if let blocked = error as? Blocked, blocked == .defaultsChanged {
            if defaultFailure == nil { defaultFailure = recoveryDefaults ? "unsettled" : "unavailable" }
            throw blocked
        }
        defaultFailure = "unavailable"
        throw error
    }

    func defaultsMismatch(_ value: AudioDefaults, expected: AudioDefaults) -> String {
        if recoveryDefaults { return RecoveryRouteFault.mismatch(value, expected: expected).detail }
        let changes = [
            value.input != expected.input ? "input" : nil,
            value.output != expected.output ? "media" : nil,
            value.systemOutput != expected.systemOutput ? "system" : nil
        ].compactMap { $0 }
        return changes.count == 1 ? changes[0] : "multiple"
    }

}

extension SilentRoutes {
    func checkInitialFallbackDefaults() throws {
        let value = try readDefaults()
        guard value == initialDefaults else {
            defaultFailure = defaultsMismatch(value, expected: initialDefaults)
            throw Blocked.defaultsChanged
        }
    }

    private func revalidateFallback(_ candidate: AudioDefaults, window: BridgeWindow, observedAt: Double) throws {
        let current = try readDefaults()
        guard current == candidate else {
            defaultFailure = defaultsMismatch(current, expected: candidate)
            throw Blocked.defaultsChanged
        }
        do { try validateAlignment?(candidate) } catch { try handleDefaultError(error) }
        let time = window.now()
        guard time.isFinite, time >= observedAt, time <= window.startedAt + 3,
            time - observedAt <= 0.25 else {
            defaultFailure = "unsettled"
            try window.event("unsettled")
            throw Blocked.defaultsChanged
        }
    }

    private func alignments(
        _ value: AudioDefaults, window: BridgeWindow, bAlone: Bool, time: Double
    ) -> (builtIn: Bool, selected: Bool) {
        let output = endpoints[2...3].contains { $0.deviceID == initialDefaults.output }
        let input = endpoints[0...1].contains { $0.deviceID == initialDefaults.input }
        let origin = endpoints[2...3].contains { $0.deviceID == initialDefaults.systemOutput }
        let aligned = output && value.systemOutput == initialDefaults.output
            && initialDefaults.systemOutput != initialDefaults.output
        let withinDeadline = time <= window.startedAt + 3
            || (!window.recovery && window.candidate == value && window.since <= window.startedAt + 2.5)
        return (
            aligned && input && window.builtInEligible && bAlone && !window.unsafeIntermediate && withinDeadline,
            aligned && origin && !window.recovery
        )
    }

    private func observeTime(_ window: inout BridgeWindow) throws -> (time: Double, gap: Bool) {
        let time = window.now()
        guard time.isFinite, window.startedAt.isFinite, time >= window.startedAt,
            window.lastTime.map({ time >= $0 }) ?? true
        else {
            defaultFailure = "unsettled"
            throw Blocked.defaultsChanged
        }
        let gap = window.lastTime.map { time - $0 > 0.25 } ?? false
        window.lastTime = time
        window.observedAt = time
        return (time, gap)
    }

    private func verifyFallback(_ value: AudioDefaults, window: BridgeWindow, readAt: Double) throws {
        do { try observeAlertFallback?(value) } catch { try handleDefaultError(error) }
        let verifiedAt = window.now()
        guard verifiedAt.isFinite, verifiedAt >= readAt, verifiedAt - readAt <= 0.25,
            verifiedAt <= window.startedAt + 3 else {
            defaultFailure = "unsettled"
            throw Blocked.defaultsChanged
        }
    }

    private func rejectUnsafeDefaults(_ value: AudioDefaults, window: inout BridgeWindow, aligned: Bool) throws {
        guard value != initialDefaults && !aligned else { return }
        window.unsafeIntermediate = true
        if window.recovery {
            defaultFailure = RecoveryRouteFault.mismatch(value, expected: initialDefaults).detail
            bridgeWindow = window
            throw Blocked.defaultsChanged
        }
    }

    private func updateCandidate(
        _ value: AudioDefaults, window: inout BridgeWindow, aligned: Bool, time: Double, gap: Bool
    ) {
        if window.departed && (value == initialDefaults || aligned) {
            if window.candidate != value || gap {
                window.candidate = value
                window.since = time
            }
        } else if window.departed {
            window.candidate = nil
        }
    }

    func checkDefaults(_ value: AudioDefaults, bAlone: Bool = false) throws {
        guard var window = bridgeWindow else {
            let expected = acceptedDefaults ?? initialDefaults
            guard value == expected else {
                defaultFailure = defaultsMismatch(value, expected: expected)
                throw Blocked.defaultsChanged
            }
            return
        }
        guard value.input == initialDefaults.input, value.output == initialDefaults.output else {
            defaultFailure = defaultsMismatch(value, expected: initialDefaults)
            window.unsafeIntermediate = true
            window.candidate = nil
            bridgeWindow = window
            throw Blocked.defaultsChanged
        }
        let fallback = window.alertFallbackEligible && value != initialDefaults && bAlone
            && value.systemOutput != kAudioObjectUnknown && value.systemOutput != kAudioObjectSystemObject
            && !endpoints.contains(where: { $0.deviceID == value.systemOutput })
        if window.alertFallbackPending && (!fallback || window.candidate != value) {
            defaultFailure = RecoveryRouteFault.mismatch(value, expected: window.candidate ?? initialDefaults).detail
            throw Blocked.defaultsChanged
        }
        let (time, gap) = try observeTime(&window)
        if fallback { try verifyFallback(value, window: window, readAt: time) }
        let (builtInAligned, oldAligned) = alignments(value, window: window, bAlone: bAlone, time: time)
        let fallbackAligned = fallback && !window.unsafeIntermediate && time <= window.startedAt + 3
        try rejectUnsafeDefaults(value, window: &window, aligned: builtInAligned || oldAligned || fallbackAligned)
        if !window.departed && value != initialDefaults {
            window.departed = true
            bridgeWindow = window
            try window.event("changing")
        }
        if fallbackAligned { window.alertFallbackPending = true }
        updateCandidate(value, window: &window, aligned: builtInAligned || oldAligned || fallbackAligned,
                        time: time, gap: gap)
        if builtInAligned && !window.recovery { window.observedAt = min(time, window.startedAt + 3) }
        bridgeWindow = window
    }
}

extension SilentRoutes {
    // Release observes all routes even while a stopped output is quiescing.
    func releaseObservations(baseline: Snapshot) throws -> [Bool] {
        routeFailure = nil
        let expected = [baseline.aInput, baseline.bInput, baseline.aOutput, baseline.bOutput]
        var busy: [Bool] = []
        for (index, endpoint) in endpoints.enumerated() {
            releaseFailureIndex = index
            let value = try observe(endpoint, index < 2)
            guard value.alive else { routeFailure = "disconnected"; throw Blocked.deviceChanged }
            guard value.uid == endpoint.uid, value.transport == endpoint.transport else {
                routeFailure = "identity"
                throw Blocked.deviceChanged
            }
            guard value.rate.isFinite, value.rate > 0,
                index < 2 ? value.channels == 1 : value.channels > 0
            else {
                routeFailure = "format"
                throw Blocked.deviceChanged
            }
            if index >= 2 && Format(rate: value.rate, channels: value.channels) != expected[index] {
                routeFailure = "format"
                throw Blocked.formatChanged
            }
            busy.append(value.busy)
        }
        releaseFailureIndex = nil
        return busy
    }

    /// Call after stopping an output previously reported as started. Reopening it requires idle.
    func allowOutputQuiescence(aOutput: Bool, bOutput: Bool) throws {
        let requested = [false, false, aOutput, bOutput]
        routeFailure = nil
        defaultFailure = nil
        for index in 2..<4 where requested[index] {
            guard started[index], !quiescing[index] else {
                routeFailure = "quiescing"
                throw Blocked.quiescing
            }
        }
        for index in 2..<4 where requested[index] { quiescing[index] = true }
    }

    func validateRestartFormats(_ snapshot: Snapshot) throws {
        guard let expected = recoveryRestartFormats, snapshot != expected else { return }
        routeFailure = "format"
        throw Blocked.formatChanged
    }

    func inspect(aInput: Bool, bInput: Bool, aOutput: Bool, bOutput: Bool) throws -> Snapshot {
        defaultFailure = nil
        routeFailure = nil
        do {
            return try inspectActive([aInput, bInput, aOutput, bOutput])
        } catch {
            try playback?.readFailure(error)
            if var window = bridgeWindow {
                window.candidate = nil
                window.departed = true
                window.unsafeIntermediate = true
                bridgeWindow = window
            }
            throw error
        }
    }

    private func checkActivity(at index: Int, busy: Bool, active: [Bool]) throws {
        let originalOutput = index >= 2 && endpoints[index].deviceID == initialDefaults.output
        if originalOutput && (active[index] || !busy) { sharedOutput = nil }
        guard !active[index], busy, !quiescing[index] else { return }
        let peer = index == 2 ? 3 : 2
        guard originalOutput, let sharedOutput, playback?.observedDrift != true,
              try sharedOutput.stillOwned(active[peer] ? endpoints[peer].deviceID : nil) else {
            routeFailure = "busy"
            throw Blocked.busy
        }
    }

    private func inspectActive(_ active: [Bool]) throws -> Snapshot {
        guard !zip(active, quiescing).contains(where: { pair in pair.0 && pair.1 }) else {
            routeFailure = "quiescing"
            throw Blocked.quiescing
        }
        try checkCurrentDefaults(bAlone: active[1] && !active[0] && !active[2] && !active[3])
        let oldFormats = previous.map { [$0.aInput, $0.bInput, $0.aOutput, $0.bOutput] }
        var formats: [Format] = []
        var nextQuiescing = quiescing
        for index in endpoints.indices {
            let endpoint = endpoints[index]
            let value = try observe(endpoint, index < 2)
            guard value.alive else {
                routeFailure = "disconnected"
                throw Blocked.deviceChanged
            }
            guard value.uid == endpoint.uid, value.transport == endpoint.transport else {
                routeFailure = "identity"
                throw Blocked.deviceChanged
            }
            guard value.rate.isFinite, value.rate > 0,
                index < 2 ? value.channels == 1 : value.channels > 0
            else {
                routeFailure = "format"
                throw Blocked.deviceChanged
            }
            try checkActivity(at: index, busy: value.busy, active: active)
            if !value.busy { nextQuiescing[index] = false }
            let format = Format(rate: value.rate, channels: value.channels)
            if active[index], started[index], let oldFormats, oldFormats[index] != format {
                routeFailure = "format"
                throw Blocked.formatChanged
            }
            formats.append(format)
        }
        let snapshot = Snapshot(
            aInput: formats[0], bInput: formats[1],
            aOutput: formats[2], bOutput: formats[3])
        if let sharedOutput, !active.contains(true), snapshot != sharedOutput.baseline {
            routeFailure = "format"
            throw Blocked.formatChanged
        }
        previous = snapshot
        started = active
        quiescing = nextQuiescing
        return snapshot
    }
}
