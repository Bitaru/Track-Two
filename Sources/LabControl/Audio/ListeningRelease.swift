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

    let processes: (() throws -> [ProcessObservation])?
    let ownPID: pid_t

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

    private var handoff: Handoff?

    func takeSharedOutput(
        for routes: SilentRoutes, resumingMedia: Bool = false
    ) throws -> (SharedOutput?, Credit?) {
        guard let handoff else { return (nil, nil) }
        self.handoff = nil
        return try handoff.resolve(for: routes, resumingMedia: resumingMedia, release: self) { device, peer in
            try self.owners(of: device, activePeer: peer)
        }
    }

    struct Context {
        let now: () -> Double
        let sleep: (Double) -> Void
        var defaultsFailed = false
        var canContinue = false
        var creditAllowed = true
        var onDefaultsFailure: (Error) -> Void = { _ in }
        var leavingConversation = false
    }

    enum State: Equatable {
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
        guard !busy[0], !busy[1] else {
            diagnostic.reason = "inputBusy"
            return nil
        }
        guard busy[2] || busy[3] else { return .idle }
        guard busy[2] != busy[3], !context.defaultsFailed else {
            diagnostic.reason = context.defaultsFailed ? "defaults" : "peerBusy"
            return nil
        }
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
        return try sharedOwners(device: device, moved: moved, diagnostic: &diagnostic)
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
    private struct Sample {
        let state: State?
        let time: Double
        let formatsMatch: Bool
        let pairValid: Bool

        func completion(before: Double, creditStable: Bool, moved: Bool,
                        defaultsFailed: Bool, player: PlayerProof?) -> Completion {
            let fresh = time - before <= 0.25
            let idlePlayer = state == .idle && !moved && !defaultsFailed &&
                pairValid && formatsMatch && fresh ? player : nil
            return Completion(state: state, moved: moved, creditTime: creditStable && fresh ? time : nil,
                              idleOwners: idlePlayer?.owners, idleReleaseTime: idlePlayer == nil ? nil : time)
        }

        func mediaReason(before: Double, completion: Completion, diagnostic: ReleaseDiagnostic) -> String {
            if completion.idleOwners != nil { return "armed" }
            if let reason = diagnostic.mediaReason { return reason }
            if state != .idle { return "notIdle" }
            if time - before > 0.25 { return "lateObservation" }
            if !pairValid { return "identity" }
            return "format"
        }
    }
    private struct SampleTiming {
        let poll: Poll
        let pairRejected: Bool
        let before: Double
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
        let idleOwners: Set<pid_t>?
        let idleReleaseTime: Double?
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
                          endpoints: routes.endpoints, baseline: inputs.baseline,
                          owners: result.idleOwners ?? owners,
                          time: result.idleOwners == nil && !result.moved ? result.creditTime : nil,
                          requiresPairValidation: result.moved || result.idleOwners != nil,
                          idleReleaseTime: result.idleReleaseTime)
    }

    private func recordFailure(_ error: Error, diagnostic: inout ReleaseDiagnostic) {
        guard diagnostic.reason == "unknown" else { return }
        if let blocked = error as? SilentRoutes.Blocked {
            switch blocked {
            case .busy: diagnostic.reason = "timeout"
            case .formatChanged: diagnostic.reason = "format"
            case .deviceChanged: diagnostic.reason = "device"
            case .defaultsChanged: diagnostic.reason = "defaults"
            default: diagnostic.reason = "route"
            }
        } else {
            diagnostic.reason = error is Problem ? "clock" : "error"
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

    private func sample(
        inputs: Inputs, context: inout Context, diagnostic: inout ReleaseDiagnostic,
        timing: SampleTiming, player: inout PlayerProof?
    ) throws -> Sample {
        let routes = inputs.routes
        diagnostic.processObservations = nil
        let pairValid = player != nil && timing.poll.previous == .idle &&
            (try? routes.playbackValidateEndpoints()) != nil
        var state = try observation(routes: routes, baseline: inputs.baseline,
                                    context: &context, diagnostic: &diagnostic)
        if timing.pairRejected, routes.playback?.observedDrift == true, case .shared = state { state = nil }
        updatePlayerProof(&player, state: state, routes: routes, context: context, diagnostic: &diagnostic)
        diagnostic.processObservations = nil
        let needsFormats = state != nil && context.canContinue && isMacAudio &&
            !context.defaultsFailed && routes.playback?.observedDrift != true &&
            (context.creditAllowed || player != nil)
        let formatsMatch = needsFormats &&
            inputFormatsMatch(routes: routes, baseline: inputs.baseline, diagnostic: &diagnostic)
        let time = context.now()
        guard time.isFinite, time >= timing.before else { throw Problem.invalidClock }
        recordTiming(&diagnostic, poll: timing.poll, state: state, before: timing.before, time: time)
        return Sample(state: state, time: time, formatsMatch: formatsMatch, pairValid: pairValid)
    }

    func wait(
        routes: SilentRoutes, baseline: SilentRoutes.Snapshot, context: inout Context,
        event: (String, String) throws -> Void
    ) throws {
        handoff = nil
        let inputs = Inputs(routes: routes, baseline: baseline)
        var diagnostic = ReleaseDiagnostic()
        do {
            try pollRelease(inputs: inputs, context: &context, diagnostic: &diagnostic, event: event)
        } catch {
            reportFailure(error, diagnostic: &diagnostic, context: context, routes: routes, event: event)
            if context.leavingConversation && isMacAudio {
                try? event("mediaReturnDiagnostic",
                           "stage=release reason=\(diagnostic.mediaReason ?? diagnostic.reason)")
            }
            throw error
        }
    }

    private func pollRelease(
        inputs: Inputs, context: inout Context, diagnostic: inout ReleaseDiagnostic,
        event: (String, String) throws -> Void
    ) throws {
        let start = context.now()
        guard start.isFinite, start >= 0 else { throw Problem.invalidClock }
        var poll = Poll(start: start)
        var creditPoll = Poll(start: start)
        var nextProgress = start + 1
        var pairRejected = false
        try event("releasing", "Waiting for selected routes to release.")
        let eligible = context.leavingConversation && isMacAudio
        var player = initialPlayerProof(eligible: eligible, routes: inputs.routes,
                                        context: context, diagnostic: &diagnostic)
        while true {
            let before = context.now()
            try poll.validate(before)
            recordSample(&diagnostic, poll: poll, before: before)
            let timing = SampleTiming(poll: poll, pairRejected: pairRejected, before: before)
            let sample = try sample(inputs: inputs, context: &context, diagnostic: &diagnostic,
                                    timing: timing, player: &player)
            let state = sample.state, time = sample.time
            let creditStable = try creditPoll.observe(
                sample.formatsMatch && context.creditAllowed ? state : nil, at: time)
            if try poll.observe(state, at: time) {
                let moved = inputs.routes.playback?.observedDrift == true
                if moved, case .shared = state,
                   try !validateBoundary(Boundary(state: state, time: time, before: before), inputs: inputs,
                                         context: &context, poll: &poll, diagnostic: &diagnostic) {
                    pairRejected = true
                    continue
                }
                let result = sample.completion(before: before, creditStable: creditStable, moved: moved,
                                               defaultsFailed: context.defaultsFailed, player: player)
                try complete(result, inputs: inputs, context: context, event: event)
                if eligible {
                    let reason = sample.mediaReason(before: before, completion: result, diagnostic: diagnostic)
                    try? event("mediaReturnDiagnostic", "stage=release reason=\(reason)")
                }
                return
            }
            if time >= nextProgress {
                try event("releasing", "Still waiting for selected routes to release.")
                nextProgress = time + 1
            }
            context.sleep(min(0.125, 8 - (time - start)))
        }
    }
}
