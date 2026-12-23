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
        let stillOwned: (_ activePeer: AudioObjectID?) throws -> Bool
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
    }
    private var handoff: Handoff?

    func takeSharedOutput(for routes: SilentRoutes) -> (SharedOutput?, Credit?) {
        defer { handoff = nil }
        guard let handoff, handoff.defaults == routes.initialDefaults,
              handoff.endpoints.count == routes.endpoints.count,
              zip(handoff.endpoints, routes.endpoints).allSatisfy({
                  $0.uid == $1.uid && $0.deviceID == $1.deviceID &&
                      $0.transport == $1.transport && $0.inputChannels == $1.inputChannels &&
                      $0.outputChannels == $1.outputChannels
              }) else { return (nil, nil) }
        let shared = handoff.owners.map { owners in
            SharedOutput(baseline: handoff.baseline) { peer in
                try self.owners(of: handoff.defaults.output, activePeer: peer) == owners
            }
        }
        let credit = handoff.time.map {
            Credit(baseline: handoff.baseline, time: $0, shared: shared != nil)
        }
        return (shared, credit)
    }

    private func owners(of device: AudioObjectID, activePeer: AudioObjectID? = nil) throws -> Set<pid_t>? {
        guard let processes else { return nil }
        var ownSeen = false
        var others = Set<pid_t>()
        for observation in try processes() {
            if observation.pid == ownPID {
                // In Conversation, B may already be playing while A is still unopened.
                if observation.runningOutput {
                    guard let activePeer, !observation.devices.isEmpty,
                          observation.devices.allSatisfy({ $0 == activePeer }) else { return nil }
                }
                ownSeen = true
            } else if observation.pid > 0 && observation.runningOutput && observation.devices.contains(device) {
                others.insert(observation.pid)
            }
        }
        return ownSeen && !others.isEmpty ? others : nil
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
        routes: SilentRoutes, baseline: SilentRoutes.Snapshot, context: inout Context
    ) throws -> State? {
        do {
            try routes.checkReleaseDefaults()
        } catch {
            if routes.playback == nil || error is SilentEventError { throw error }
            if !context.defaultsFailed { context.onDefaultsFailure(error) }
            context.defaultsFailed = true
        }
        let busy: [Bool]
        do {
            busy = try routes.releaseObservations(baseline: baseline)
        } catch SilentRoutes.Blocked.formatChanged {
            return nil
        }
        guard !busy[0], !busy[1] else { return nil }
        guard busy[2] || busy[3] else { return .idle }
        guard busy[2] != busy[3], !context.defaultsFailed else { return nil }
        if let playback = routes.playback,
           playback.observedDrift || playback.committed != routes.initialDefaults { return nil }
        let device = routes.endpoints[busy[2] ? 2 : 3].deviceID
        guard device == routes.initialDefaults.output, let owners = try owners(of: device) else { return nil }
        return .shared(owners)
    }

    private func inputFormatsMatch(routes: SilentRoutes, baseline: SilentRoutes.Snapshot) -> Bool {
        let expected = [baseline.aInput, baseline.bInput]
        for index in 0..<2 {
            let endpoint = routes.endpoints[index]
            guard let value = try? routes.observe(endpoint, true), value.alive, !value.busy,
                  value.uid == endpoint.uid, value.transport == endpoint.transport,
                  SilentRoutes.Format(rate: value.rate, channels: value.channels) == expected[index] else {
                return false
            }
        }
        return true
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

    func wait(
        routes: SilentRoutes, baseline: SilentRoutes.Snapshot, context: inout Context,
        event: (String, String) throws -> Void
    ) throws {
        handoff = nil
        let start = context.now()
        guard start.isFinite, start >= 0 else { throw Problem.invalidClock }
        var poll = Poll(start: start)
        var creditPoll = Poll(start: start)
        var nextProgress = start + 1
        try event("releasing", "Waiting for selected routes to release.")
        while true {
            let before = context.now()
            try poll.validate(before)
            let state = try observation(routes: routes, baseline: baseline, context: &context)
            let formatsMatch = context.canContinue && context.creditAllowed && isMacAudio && !context.defaultsFailed &&
                inputFormatsMatch(routes: routes, baseline: baseline)
            let time = context.now()
            guard time.isFinite, time >= before else { throw Problem.invalidClock }
            let creditStable = try creditPoll.observe(formatsMatch ? state : nil, at: time)
            if try poll.observe(state, at: time) {
                let owners: Set<pid_t>?
                if case .shared(let value) = state {
                    owners = value
                    try event("released", "Selected routes released; the original default output remains in use "
                        + "by another process.")
                } else {
                    owners = nil
                    try event("released", "Selected routes are idle.")
                }
                if context.canContinue && !context.defaultsFailed && isMacAudio {
                    handoff = Handoff(defaults: routes.initialDefaults, endpoints: routes.endpoints,
                                      baseline: baseline, owners: owners,
                                      time: creditStable && time - before <= 0.25 ? time : nil)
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
