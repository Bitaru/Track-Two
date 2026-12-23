import Foundation

/// Passive observations contain only the selected routes and never open audio.
struct ListeningReadiness {
    private struct Identity: Equatable {
        let uid: String
        let id: UInt32
        let transport: UInt32
        let inputChannels: Int
        let outputChannels: Int

        init(_ endpoint: Endpoint) {
            uid = endpoint.uid
            id = endpoint.deviceID
            transport = endpoint.transport
            inputChannels = endpoint.inputChannels
            outputChannels = endpoint.outputChannels
        }
    }

    private struct Reading: Equatable {
        let identities: [Identity]
        let defaults: AudioDefaults
        let snapshot: SilentRoutes.Snapshot
        let sharedOutput: Bool
    }

    private var reading: Reading?
    private var since = 0.0
    private var last = 0.0
    private var lastAttempt: Double?
    private static let interval = 0.125
    private static let stable = 0.5
    private static let maxGap = 0.25

    init() {}

    mutating func sample(endpoints: [String: Endpoint], at time: Double) {
        invalidateChangedSelection(endpoints)
        guard prepare(time) else { return }
        do {
            let routes = try SilentRoutes(endpoints: endpoints)
            try record(routes: routes, endpoints: endpoints, at: time)
        } catch {
            reading = nil
        }
    }

    // Injection keeps passive tests independent of the live audio system.
    mutating func sample(routes: SilentRoutes, endpoints: [String: Endpoint], at time: Double) {
        invalidateChangedSelection(endpoints)
        guard prepare(time) else { return }
        do {
            try record(routes: routes, endpoints: endpoints, at: time)
        } catch {
            reading = nil
        }
    }

    private mutating func invalidateChangedSelection(_ endpoints: [String: Endpoint]) {
        guard let selected = try? SilentRoutes.validateSelection(endpoints),
              let reading,
              reading.identities.elementsEqual(selected.lazy.map(Identity.init)) else {
            reading = nil
            return
        }
    }

    private mutating func prepare(_ time: Double) -> Bool {
        guard time.isFinite, time >= 0 else { reading = nil; return false }
        if let attempt = lastAttempt {
            let gap = time - attempt
            if gap < 0 {
                reading = nil
            } else if gap < Self.interval {
                return false
            }
        }
        if reading != nil && (time < last || time - last > Self.maxGap) {
            reading = nil
        }
        lastAttempt = time
        return true
    }

    private mutating func record(routes: SilentRoutes, endpoints: [String: Endpoint], at time: Double) throws {
        let identities = try SilentRoutes.validateSelection(endpoints).map(Identity.init)
        let snapshot = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
        let next = Reading(identities: identities, defaults: routes.initialDefaults, snapshot: snapshot,
                           sharedOutput: routes.sharedOutput != nil)
        if next != reading { since = time }
        reading = next
        last = time
    }

    private struct Poll {
        let start: Double
        var previous: Double
        var stalled = 0
        var baseline: Reading?
        var stableSince: Double

        init(start: Double) {
            self.start = start
            previous = start
            stableSince = start
        }

        mutating func validate(_ time: Double) throws {
            guard time.isFinite, time >= previous else {
                throw IndependentCapture.Problem.unavailable("Invalid readiness clock")
            }
            guard time - start <= 8 else {
                throw IndependentCapture.Problem.unavailable("Readiness timed out")
            }
        }

        mutating func observe(_ current: Reading, at time: Double, credit: Double?) throws -> Bool {
            try validate(time)
            stalled = time == previous ? stalled + 1 : 0
            guard stalled < 80 else {
                throw IndependentCapture.Problem.unavailable("Readiness timed out")
            }
            if baseline == nil {
                stableSince = credit ?? time
            } else if current != baseline || time - previous > ListeningReadiness.maxGap {
                stableSince = time
            }
            baseline = current
            previous = time
            return time - stableSince >= ListeningReadiness.stable
        }
    }

    private func selection(_ binding: (routes: SilentRoutes, endpoints: [String: Endpoint])) throws -> [Identity] {
        let selected = try SilentRoutes.validateSelection(binding.endpoints)
        guard selected.count == binding.routes.endpoints.count,
              zip(selected, binding.routes.endpoints).allSatisfy({ pair in
                  pair.0.uid == pair.1.uid && pair.0.deviceID == pair.1.deviceID
              }) else {
            throw SilentRoutes.Blocked.deviceChanged
        }
        return selected.map(Identity.init)
    }

    func wait(
        binding: (routes: SilentRoutes, endpoints: [String: Endpoint]), now: () -> Double,
        sleep: (Double) -> Void, cancelled: () -> Bool, event: (String, String) throws -> Void,
        releaseCredit: ListeningRelease.Credit? = nil, credited: () -> Void = {}
    ) throws -> SilentRoutes.Snapshot {
        let identities = try selection(binding)
        let start = now()
        guard start.isFinite, start >= 0 else {
            throw IndependentCapture.Problem.unavailable("Invalid readiness clock")
        }
        var poll = Poll(start: start)
        let freshRequired = binding.routes.sharedOutput?.requiresPairValidation == true
        var nextHeartbeat = start
        while true {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            let before = now()
            try poll.validate(before)
            let snapshot = try binding.routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
            let time = now()
            guard time.isFinite, time >= before else {
                throw IndependentCapture.Problem.unavailable("Invalid readiness clock")
            }
            let current = Reading(identities: identities, defaults: binding.routes.initialDefaults, snapshot: snapshot,
                                  sharedOutput: binding.routes.sharedOutput != nil)
            let releaseReady = !freshRequired && poll.baseline == nil && releaseCredit.map {
                start >= $0.time && time >= start && time - $0.time <= Self.maxGap &&
                    snapshot == $0.baseline && (binding.routes.sharedOutput != nil) == $0.shared
            } == true
            let credit: Double? = releaseReady ? time - Self.stable :
                (!freshRequired && reading == current && start >= last && time - last <= Self.maxGap
                    ? max(since, start - Self.stable) : nil)
            let ready = try poll.observe(current, at: time, credit: credit)
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            if ready {
                if releaseReady { credited() }
                return snapshot
            }
            if time >= nextHeartbeat {
                try event("readiness", "waiting")
                nextHeartbeat = time + 0.5
            }
            sleep(Self.interval)
        }
    }
}
