import Foundation

struct ConnectBSummary: Codable, Equatable, Sendable {
    let inputChanged: Bool
    let outputChanged: Bool
    let systemOutputChanged: Bool
    let routesStable: Bool
    let defaultsStable: Bool

    var defaultsChanged: Bool { inputChanged || outputChanged || systemOutputChanged }
}

struct ConnectBResult {
    let outcome: RunOutcome
    let reason: ConnectBReason
    let observation: ConnectBSummary?

    init(_ outcome: RunOutcome, _ reason: ConnectBReason, observation: ConnectBSummary? = nil) {
        self.outcome = outcome
        self.reason = reason
        self.observation = observation
    }
}

struct ConnectBPreflight: Equatable {
    let input: Endpoint
    let output: Endpoint
    let defaults: AudioDefaults

    static func capture(selection: Selection, environment: ConnectBEnvironment) throws -> Self? {
        let routes = try environment.routes()
        let selected = selection.participantA
        guard
            let input = try ConnectBRoutes.find(
                selected.inputUID, input: true, routes: routes, environment: environment),
            let output = try ConnectBRoutes.find(
                selected.outputUID, input: false, routes: routes, environment: environment),
            input.deviceID != output.deviceID,
            !routes.contains(where: {
                $0.uid == selection.participantB.inputUID || $0.uid == selection.participantB.outputUID
            })
        else { return nil }
        let defaults = try environment.defaults()
        guard defaults.input > 1, defaults.output > 1, defaults.systemOutput > 1 else { return nil }
        return Self(input: input, output: output, defaults: defaults)
    }
}

enum ConnectBRoutes {
    struct Invalid: Error {}

    static func find(
        _ uid: String, input: Bool, routes: [Endpoint], environment: ConnectBEnvironment
    ) throws -> Endpoint? {
        let matches = routes.filter { $0.uid == uid }
        guard matches.count <= 1 else { throw Invalid() }
        guard let route = matches.first else { return nil }
        guard route.isBluetooth, route.deviceID > 1, (input ? route.inputChannels : route.outputChannels) > 0,
            try environment.idle(route)
        else { throw Invalid() }
        return route
    }

    static func same(_ first: Endpoint, _ second: Endpoint) -> Bool {
        first.deviceID == second.deviceID && first.transport == second.transport
    }
}

struct ConnectBObservation {
    let selection: Selection
    let initial: ConnectBPreflight
    let environment: ConnectBEnvironment
    let end: TimeInterval
    let deadline: TimeInterval
    let cancelled: () -> Bool
    let event: (String, String) throws -> Void

    func run() throws -> ConnectBResult {
        var tracker = Tracker()
        while true {
            if cancelled() { return tracker.failure(.cancelled, .cancelled) }
            let now = environment.now()
            if now >= deadline { return tracker.failure(.timedOut, .deadline) }
            if let previous = tracker.lastSample, now - previous > 0.25 {
                return tracker.failure(.timedOut, .instability)
            }
            if now >= end { return tracker.result() }
            if let failure = try sample(now: now, tracker: &tracker) { return failure }
            if cancelled() { return tracker.failure(.cancelled, .cancelled) }
            let after = environment.now()
            if after >= deadline || after >= end { return tracker.failure(.timedOut, .deadline) }
            environment.pump(min(0.1, end - after))
        }
    }

    private func sample(now: TimeInterval, tracker: inout Tracker) throws -> ConnectBResult? {
        let state = environment.state()
        if state != tracker.state {
            try event("callback", "B completion: \(state).")
            tracker.state = state
        }
        switch state {
        case .failure, .invalid: return tracker.failure(.failed, .callbackFailure)
        case .waiting, .success: break
        }
        let routes: [Endpoint]
        let defaults: AudioDefaults
        do {
            routes = try environment.routes()
            defaults = try environment.defaults()
        } catch { return tracker.failure(.failed, .inspection) }
        if let failure = checkSampleTime(now: now, tracker: tracker) { return failure }
        tracker.trackChanges(defaults, initial: initial.defaults)
        let connected = environment.connected()
        try record(routes: routes, defaults: defaults, connected: connected, tracker: &tracker)
        if let failure = validate(routes: routes, connected: connected, tracker: &tracker) { return failure }
        if let failure = checkSampleTime(now: now, tracker: tracker) { return failure }
        tracker.connected = connected
        tracker.update(now: now, defaults: defaults, ready: state == .success && connected)
        tracker.lastSample = now
        let stability = "routesStable=\(tracker.routesStable) defaultsStable=\(tracker.defaultsStable)"
        if stability != tracker.stability {
            try event("stability", stability)
            tracker.stability = stability
        }
        if now - tracker.lastProgress >= 1 {
            try event("progress", "Observing B connection and audio publication.")
            tracker.lastProgress = now
        }
        return nil
    }

    private func validate(routes: [Endpoint], connected: Bool, tracker: inout Tracker) -> ConnectBResult? {
        if tracker.connected && !connected { return tracker.failure(.failed, .instability) }
        do {
            guard try inspect(routes: routes, tracker: &tracker) else {
                return tracker.failure(.failed, .instability)
            }
        } catch is ConnectBRoutes.Invalid { return tracker.failure(.failed, .instability) } catch {
            return tracker.failure(.failed, .inspection)
        }
        return nil
    }

    private func checkSampleTime(now: TimeInterval, tracker: Tracker) -> ConnectBResult? {
        if cancelled() { return tracker.failure(.cancelled, .cancelled) }
        let after = environment.now()
        if after >= deadline || after >= end { return tracker.failure(.timedOut, .deadline) }
        if after - now > 0.25 { return tracker.failure(.timedOut, .instability) }
        return nil
    }

    private func record(
        routes: [Endpoint], defaults: AudioDefaults, connected: Bool, tracker: inout Tracker
    ) throws {
        let changes =
            "input=\(defaults.input != initial.defaults.input) "
            + "output=\(defaults.output != initial.defaults.output) "
            + "systemOutput=\(defaults.systemOutput != initial.defaults.systemOutput)"
        if defaults != tracker.recordedDefaults {
            try event("defaults", changes)
            tracker.recordedDefaults = defaults
        }
        let uids = [
            selection.participantA.inputUID, selection.participantA.outputUID,
            selection.participantB.inputUID, selection.participantB.outputUID
        ]
        let present = uids.map { uid in routes.contains { $0.uid == uid } }
        let status =
            "baseband=\(connected) aInput=\(present[0]) aOutput=\(present[1]) "
            + "bInput=\(present[2]) bOutput=\(present[3])"
        if status != tracker.routes {
            try event("routes", status)
            tracker.routes = status
        }
    }

    private func inspect(routes: [Endpoint], tracker: inout Tracker) throws -> Bool {
        let pair = selection.participantA
        guard
            let input = try ConnectBRoutes.find(
                pair.inputUID, input: true, routes: routes, environment: environment),
            let output = try ConnectBRoutes.find(
                pair.outputUID, input: false, routes: routes, environment: environment),
            ConnectBRoutes.same(input, initial.input), ConnectBRoutes.same(output, initial.output)
        else { return false }
        let other = selection.participantB
        let bInput = try ConnectBRoutes.find(other.inputUID, input: true, routes: routes, environment: environment)
        let bOutput = try ConnectBRoutes.find(other.outputUID, input: false, routes: routes, environment: environment)
        for route in [bInput, bOutput].compactMap({ $0 }) {
            if route.deviceID == input.deviceID || route.deviceID == output.deviceID { return false }
        }
        if let bInput, let bOutput, bInput.deviceID == bOutput.deviceID { return false }
        if let pinned = tracker.input, bInput.map({ ConnectBRoutes.same(pinned, $0) }) != true { return false }
        if let pinned = tracker.output, bOutput.map({ ConnectBRoutes.same(pinned, $0) }) != true { return false }
        if tracker.input == nil { tracker.input = bInput }
        if tracker.output == nil { tracker.output = bOutput }
        return true
    }

    struct Tracker {
        var state: ConnectBCompletion = .waiting
        var recordedDefaults: AudioDefaults?
        var routes = ""
        var stability = ""
        var input: Endpoint?
        var output: Endpoint?
        var connected = false
        var routeStableAt: TimeInterval?
        var defaultStableAt: TimeInterval?
        var latestDefaults: AudioDefaults?
        var inputChanged = false
        var outputChanged = false
        var systemOutputChanged = false
        var routesStable = false
        var defaultsStable = false
        var lastSample: TimeInterval?
        var recordedObservation = false
        var lastProgress: TimeInterval = 0

        mutating func trackChanges(_ defaults: AudioDefaults, initial: AudioDefaults) {
            recordedObservation = true
            inputChanged = inputChanged || defaults.input != initial.input
            outputChanged = outputChanged || defaults.output != initial.output
            systemOutputChanged = systemOutputChanged || defaults.systemOutput != initial.systemOutput
        }

        mutating func update(now: TimeInterval, defaults: AudioDefaults, ready: Bool) {
            if defaults != latestDefaults {
                latestDefaults = defaults
                defaultStableAt = nil
            }
            let valid = defaults.input > 1 && defaults.output > 1 && defaults.systemOutput > 1
            if valid {
                if defaultStableAt == nil { defaultStableAt = now }
                defaultsStable = now - (defaultStableAt ?? now) >= 0.5
            } else {
                defaultStableAt = nil
                defaultsStable = false
            }
            if ready && input != nil && output != nil {
                if routeStableAt == nil { routeStableAt = now }
                routesStable = now - (routeStableAt ?? now) >= 0.5
            } else {
                routeStableAt = nil
                routesStable = false
            }
        }

        var summary: ConnectBSummary? {
            guard recordedObservation else { return nil }
            return ConnectBSummary(
                inputChanged: inputChanged, outputChanged: outputChanged, systemOutputChanged: systemOutputChanged,
                routesStable: routesStable, defaultsStable: defaultsStable)
        }

        func failure(_ outcome: RunOutcome, _ reason: ConnectBReason) -> ConnectBResult {
            let observation = summary.map {
                ConnectBSummary(
                    inputChanged: $0.inputChanged, outputChanged: $0.outputChanged,
                    systemOutputChanged: $0.systemOutputChanged, routesStable: false, defaultsStable: false)
            }
            return ConnectBResult(outcome, reason, observation: observation)
        }

        func result() -> ConnectBResult {
            if state != .success { return ConnectBResult(.timedOut, .missingCallback, observation: summary) }
            if !connected { return ConnectBResult(.timedOut, .missingBaseband, observation: summary) }
            if input == nil || output == nil {
                return ConnectBResult(.timedOut, .missingAudio, observation: summary)
            }
            if !routesStable { return ConnectBResult(.timedOut, .instability, observation: summary) }
            guard defaultsStable else { return ConnectBResult(.timedOut, .defaultsUnstable, observation: summary) }
            if summary?.defaultsChanged == true {
                return ConnectBResult(.failed, .defaultsChanged, observation: summary)
            }
            return ConnectBResult(.passed, .restored, observation: summary)
        }
    }
}
