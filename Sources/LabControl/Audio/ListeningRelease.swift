import CoreAudio
import Foundation

/// Control-thread state for a single capture. Only the next graph may use a clean release.
final class ListeningRelease {
    struct ProcessObservation {
        let pid: pid_t
        let runningOutput: Bool
        let devices: [AudioObjectID]
    }

    enum Problem: Error { case invalidClock }

    private let processes: (() throws -> [ProcessObservation])?
    private let ownPID: pid_t

    var isMacAudio: Bool { processes != nil }
    static var strict: ListeningRelease { ListeningRelease(processes: nil, ownPID: 0) }
    static var macAudio: ListeningRelease {
        ListeningRelease(processes: {
            if #available(macOS 14.2, *) { return try listeningOutputProcesses() }
            return []
        }, ownPID: getpid())
    }

    // Synthetic callers can supply process observations without consulting HAL.
    init(processes: (() throws -> [ProcessObservation])?, ownPID: pid_t) {
        self.processes = processes
        self.ownPID = ownPID
    }

    struct SharedOutput {
        let baseline: SilentRoutes.Snapshot
        let requiresPairValidation: Bool
        let stillOwned: (_ activePeer: AudioObjectID?) throws -> Bool

        init(
            baseline: SilentRoutes.Snapshot, requiresPairValidation: Bool = false,
            stillOwned: @escaping (_ activePeer: AudioObjectID?) throws -> Bool
        ) {
            self.baseline = baseline
            self.requiresPairValidation = requiresPairValidation
            self.stillOwned = stillOwned
        }
    }

    struct Credit {
        let baseline: SilentRoutes.Snapshot
        let time: Double
        let shared: Bool
    }

    private struct Handoff {
        let defaults: AudioDefaults
        let endpoints: [Endpoint]
        let baseline: SilentRoutes.Snapshot
        let owners: Set<pid_t>?
        let time: Double?
        let requiresPairValidation: Bool
    }
    private var handoff: Handoff?

    func takeSharedOutput(for routes: SilentRoutes) throws -> (SharedOutput?, Credit?) {
        guard let handoff else { return (nil, nil) }
        self.handoff = nil
        // A matched move is a one-time exception. A second change must not look
        // like a cold start, even if the player stopped between graphs.
        guard handoff.defaults == routes.initialDefaults else {
            if handoff.requiresPairValidation { throw SilentRoutes.Blocked.defaultsChanged }
            return (nil, nil)
        }
        guard handoff.endpoints.count == routes.endpoints.count,
              zip(handoff.endpoints, routes.endpoints).allSatisfy({
                  $0.uid == $1.uid && $0.deviceID == $1.deviceID &&
                      $0.transport == $1.transport && $0.inputChannels == $1.inputChannels &&
                      $0.outputChannels == $1.outputChannels
              }) else {
            if handoff.requiresPairValidation { throw SilentRoutes.Blocked.deviceChanged }
            return (nil, nil)
        }
        let shared = handoff.owners.map { owners in
            SharedOutput(baseline: handoff.baseline, requiresPairValidation: handoff.requiresPairValidation) { peer in
                try self.owners(of: handoff.defaults.output, activePeer: peer) == owners
            }
        }
        let credit = handoff.time.map {
            Credit(baseline: handoff.baseline, time: $0, shared: shared != nil)
        }
        return (shared, credit)
    }

    private struct OwnerAttribution {
        let owners: Set<pid_t>?
        let worker: Bool
        let unknown: Bool
        let other: Bool
    }

    private func ownerAttribution(
        of device: AudioObjectID, activePeer: AudioObjectID? = nil
    ) throws -> OwnerAttribution {
        guard let processes else {
            return OwnerAttribution(owners: nil, worker: false, unknown: true, other: false)
        }
        var ownSeen = false
        var ownRunning = false
        var others = Set<pid_t>()
        for observation in try processes() {
            if observation.pid == ownPID {
                if observation.runningOutput &&
                    !(activePeer != nil && !observation.devices.isEmpty &&
                      observation.devices.allSatisfy({ $0 == activePeer })) {
                    ownRunning = true
                }
                ownSeen = true
            } else if observation.pid > 0 && observation.runningOutput && observation.devices.contains(device) {
                others.insert(observation.pid)
            }
        }
        return OwnerAttribution(
            owners: ownSeen && !ownRunning && !others.isEmpty ? others : nil,
            worker: ownRunning, unknown: !ownSeen || others.isEmpty, other: !others.isEmpty)
    }

    private func owners(of device: AudioObjectID, activePeer: AudioObjectID? = nil) throws -> Set<pid_t>? {
        try ownerAttribution(of: device, activePeer: activePeer).owners
    }

    struct Context {
        let now: () -> Double
        let sleep: (Double) -> Void
        var defaultsFailed = false
        var canContinue = false
        var creditAllowed = true
        var onDefaultsFailure: (Error) -> Void = { _ in }
    }

    private enum State: Equatable {
        case idle
        case shared(Set<pid_t>)
    }

    private func observation(
        routes: SilentRoutes, baseline: SilentRoutes.Snapshot, context: inout Context,
        diagnostic: inout ReleaseDiagnostic
    ) throws -> State? {
        do {
            try routes.checkReleaseDefaults()
        } catch {
            if routes.playback == nil || error is SilentEventError { throw error }
            if !context.defaultsFailed { context.onDefaultsFailure(error) }
            context.defaultsFailed = true
        }
        let current = routes.playback?.committed.output ?? routes.initialDefaults.output
        diagnostic.currentDefault = context.defaultsFailed ? "unknown"
            : current == routes.endpoints[2].deviceID ? "aOutput"
            : current == routes.endpoints[3].deviceID ? "bOutput" : "other"
        let busy: [Bool]
        do {
            busy = try routes.releaseObservations(baseline: baseline)
        } catch {
            if routes.routeFailure == "format", let index = routes.releaseFailureIndex {
                diagnostic.format[index] = true
            }
            if case SilentRoutes.Blocked.formatChanged = error { return nil }
            throw error
        }
        for index in busy.indices where busy[index] { diagnostic.busy[index] = true }
        diagnostic.defaultsFailed = context.defaultsFailed
        diagnostic.moved = routes.playback?.observedDrift == true
        return try sharedObservation(
            busy: busy, routes: routes, baseline: baseline, context: context, diagnostic: &diagnostic)
    }

    private func sharedObservation(
        busy: [Bool], routes: SilentRoutes, baseline: SilentRoutes.Snapshot, context: Context,
        diagnostic: inout ReleaseDiagnostic
    ) throws -> State? {
        guard !busy[0], !busy[1] else { return nil }
        guard busy[2] || busy[3] else { return .idle }
        guard busy[2] != busy[3], !context.defaultsFailed else { return nil }
        let playback = routes.playback
        let moved = playback?.observedDrift == true || playback.map { $0.committed != routes.initialDefaults } == true
        let current = playback?.committed.output ?? routes.initialDefaults.output
        if moved {
            guard context.canContinue, playback?.matchedReleaseMove == true else {
                diagnostic.reason = "unsafeDrift"
                return nil
            }
            guard inputFormatsMatch(routes: routes, baseline: baseline, diagnostic: &diagnostic) else { return nil }
        }
        let device = routes.endpoints[busy[2] ? 2 : 3].deviceID
        let expected = moved ? current : routes.initialDefaults.output
        guard device == expected else {
            diagnostic.reason = moved ? "oldOutputAfterMatchedMove" : "nonDefaultOutput"
            return nil
        }
        let attribution = try ownerAttribution(of: device)
        diagnostic.worker = diagnostic.worker || attribution.worker
        diagnostic.unknown = diagnostic.unknown || attribution.unknown
        diagnostic.other = diagnostic.other || attribution.other
        guard let owners = attribution.owners else { return nil }
        if moved && owners.count != 1 {
            diagnostic.reason = "multipleOwners"
            return nil
        }
        return .shared(owners)
    }

    private func inputFormatsMatch(
        routes: SilentRoutes, baseline: SilentRoutes.Snapshot, diagnostic: inout ReleaseDiagnostic
    ) -> Bool {
        let expected = [baseline.aInput, baseline.bInput]
        for index in 0..<2 {
            let endpoint = routes.endpoints[index]
            guard let value = try? routes.observe(endpoint, true), value.alive, !value.busy,
                  value.uid == endpoint.uid, value.transport == endpoint.transport else { return false }
            guard SilentRoutes.Format(rate: value.rate, channels: value.channels) == expected[index] else {
                diagnostic.format[index] = true
                return false
            }
        }
        return true
    }

}

extension ListeningRelease {
    private struct Inputs {
        let routes: SilentRoutes
        let baseline: SilentRoutes.Snapshot
    }
    private struct Boundary {
        let state: State?
        let time: Double
        let before: Double
    }
    private struct Completion {
        let state: State?
        let moved: Bool
        let creditTime: Double?
    }
    private struct Poll {
        let start: Double
        var last: Double
        var stagnant = 0
        var stableSince: Double?
        var previous: State?

        init(start: Double) {
            self.start = start
            last = start
        }

        func validate(_ time: Double) throws {
            guard time.isFinite, time >= last else { throw Problem.invalidClock }
            guard time - start < 8 else { throw SilentRoutes.Blocked.busy }
        }

        mutating func observe(_ state: State?, at time: Double) throws -> Bool {
            try validate(time)
            stagnant = time == last ? stagnant + 1 : 0
            guard stagnant < 100 else { throw Problem.invalidClock }
            let gap = time - last
            last = time
            guard let state else {
                stableSince = nil
                previous = nil
                return false
            }
            if stableSince == nil || previous != state || gap > 0.25 { stableSince = time }
            previous = state
            return time - stableSince! >= 0.5
        }
    }

    private func validateBoundary(
        _ boundary: Boundary, inputs: Inputs, context: inout Context,
        poll: inout Poll, diagnostic: inout ReleaseDiagnostic
    ) throws -> Bool {
        let validPair = (try? inputs.routes.playbackValidateEndpoints()) != nil
        let finalState = validPair ? try observation(
            routes: inputs.routes, baseline: inputs.baseline, context: &context, diagnostic: &diagnostic) : nil
        let finalTime = context.now()
        guard finalTime.isFinite, finalTime >= boundary.time else { throw Problem.invalidClock }
        diagnostic.maxRead = max(diagnostic.maxRead, finalTime - boundary.before)
        try poll.validate(finalTime)
        guard finalState == boundary.state, !context.defaultsFailed, finalTime - boundary.time <= 0.25 else {
            diagnostic.pairFailed = true
            _ = try poll.observe(nil, at: finalTime)
            context.sleep(min(0.125, 8 - (finalTime - poll.start)))
            return false
        }
        return true
    }

    private func complete(
        _ result: Completion, inputs: Inputs, context: Context, event: (String, String) throws -> Void
    ) throws {
        let owners: Set<pid_t>?
        if case .shared(let value) = result.state {
            owners = value
            let output = result.moved ? "committed" : "original"
            try event("released", "Selected routes released; the \(output) default output remains in use "
                + "by another process.")
        } else {
            owners = nil
            try event("released", "Selected routes are idle.")
        }
        let routes = inputs.routes
        guard context.canContinue, !context.defaultsFailed, isMacAudio else { return }
        let defaults: AudioDefaults
        if result.moved {
            guard let playback = routes.playback, playback.matchedReleaseMove else { return }
            defaults = playback.committed
        } else {
            defaults = routes.initialDefaults
        }
        handoff = Handoff(defaults: defaults,
                          endpoints: routes.endpoints, baseline: inputs.baseline, owners: owners,
                          time: result.moved ? nil : result.creditTime, requiresPairValidation: result.moved)
    }

    private func recordFailure(_ error: Error, diagnostic: inout ReleaseDiagnostic) {
        if let blocked = error as? SilentRoutes.Blocked {
            switch blocked {
            case .busy:
                if diagnostic.reason == "unknown" { diagnostic.reason = "timeout" }
            case .formatChanged: diagnostic.reason = "format"
            case .deviceChanged: diagnostic.reason = "device"
            case .defaultsChanged: diagnostic.reason = "defaults"
            default: diagnostic.reason = "route"
            }
        } else if error is Problem {
            diagnostic.reason = "clock"
        } else {
            diagnostic.reason = "error"
        }
    }

    private func recordTiming(
        _ diagnostic: inout ReleaseDiagnostic, poll: Poll, state: State?, before: Double, time: Double
    ) {
        diagnostic.maxRead = max(diagnostic.maxRead, time - before)
        diagnostic.maxGap = max(diagnostic.maxGap, time - poll.last)
        if let previous = poll.previous, previous != state { diagnostic.unstable = true }
    }

    private func recordSample(_ diagnostic: inout ReleaseDiagnostic, poll: Poll, before: Double) {
        diagnostic.maxGap = max(diagnostic.maxGap, before - poll.last)
        diagnostic.samples += 1
    }

    private func reportFailure(
        _ error: Error, diagnostic: inout ReleaseDiagnostic, context: Context, routes: SilentRoutes,
        event: (String, String) throws -> Void
    ) {
        recordFailure(error, diagnostic: &diagnostic)
        diagnostic.defaultsFailed = diagnostic.defaultsFailed || context.defaultsFailed
        diagnostic.moved = diagnostic.moved || routes.playback?.observedDrift == true
        try? event("releaseDiagnostic", diagnostic.message)
    }

    func wait(
        routes: SilentRoutes, baseline: SilentRoutes.Snapshot, context: inout Context,
        event: (String, String) throws -> Void
    ) throws {
        handoff = nil
        let inputs = Inputs(routes: routes, baseline: baseline)
        var diagnostic = ReleaseDiagnostic()
        do {
            let start = context.now()
            guard start.isFinite, start >= 0 else { throw Problem.invalidClock }
            var poll = Poll(start: start)
            var creditPoll = Poll(start: start)
            var nextProgress = start + 1
            var pairRejected = false
            try event("releasing", "Waiting for selected routes to release.")
            while true {
                let before = context.now()
                try poll.validate(before)
                recordSample(&diagnostic, poll: poll, before: before)
                var state = try observation(
                    routes: routes, baseline: baseline, context: &context, diagnostic: &diagnostic)
                if pairRejected, routes.playback?.observedDrift == true, case .shared = state {
                    state = nil
                }
                let formatsMatch = state != nil && context.canContinue && context.creditAllowed && isMacAudio &&
                    !context.defaultsFailed && routes.playback?.observedDrift != true &&
                    inputFormatsMatch(routes: routes, baseline: baseline, diagnostic: &diagnostic)
                let time = context.now()
                guard time.isFinite, time >= before else { throw Problem.invalidClock }
                recordTiming(&diagnostic, poll: poll, state: state, before: before, time: time)
                let creditStable = try creditPoll.observe(formatsMatch ? state : nil, at: time)
                if try poll.observe(state, at: time) {
                    let moved = routes.playback?.observedDrift == true
                    if moved, case .shared = state,
                       try !validateBoundary(Boundary(state: state, time: time, before: before), inputs: inputs,
                                             context: &context, poll: &poll, diagnostic: &diagnostic) {
                        pairRejected = true
                        continue
                    }
                    let result = Completion(state: state, moved: moved,
                                            creditTime: creditStable && time - before <= 0.25 ? time : nil)
                    try complete(result, inputs: inputs, context: context, event: event)
                    return
                }
                if time >= nextProgress {
                    try event("releasing", "Still waiting for selected routes to release.")
                    nextProgress = time + 1
                }
                context.sleep(min(0.125, 8 - (time - start)))
            }
        } catch {
            reportFailure(error, diagnostic: &diagnostic, context: context, routes: routes, event: event)
            throw error
        }
    }
}
