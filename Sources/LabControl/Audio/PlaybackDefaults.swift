import CoreAudio

final class PlaybackDefaults {
    private unowned let routes: SilentRoutes
    private let now: () -> Double
    private let event: (String, String) throws -> Void
    private var phase = "readiness"
    private var window: Window?
    private var lastReported: AudioDefaults
    private var reportedBaseline = false
    private var activeBaseline: [ActiveRoute]?
    private var activeMove: Window?
    private var activeMoveUsed = false
    private var releaseMoveEligible = true
    private var releaseMoveObservation: AudioDefaults?
    private var releaseMoveTarget: AudioDefaults?
    private(set) var observedDrift = false
    private(set) var committed: AudioDefaults

    var matchedReleaseMove: Bool {
        releaseMoveEligible && releaseMoveTarget == committed && releaseMoveTarget != nil
            && window == nil && activeMove == nil
    }

    private struct ActiveRoute: Equatable {
        let format: SilentRoutes.Format
        let busy: Bool
    }

    private struct Window {
        let started: Double
        var candidate: AudioDefaults?
        var since: Double
        var observed: Double?
    }

    init(routes: SilentRoutes, now: @escaping () -> Double, event: @escaping (String, String) throws -> Void) {
        self.routes = routes
        self.now = now
        self.event = event
        committed = routes.initialDefaults
        lastReported = routes.initialDefaults
    }

    private func invalidatingOnFailure(_ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch {
            releaseMoveEligible = false
            throw error
        }
    }

    func begin(destinationA: Bool) throws {
        try invalidatingOnFailure {
            try stage(destinationA ? "prepareA" : "prepareB")
            let time = now()
            guard time.isFinite else { try fail("timeout") }
            window = Window(started: time, since: time)
        }
    }

    var ready: Bool {
        guard let window, window.candidate != nil, let observed = window.observed else { return false }
        return observed - window.since >= 0.5
    }

    func finish() throws {
        try invalidatingOnFailure { try finishWindow() }
    }

    private func finishWindow() throws {
        guard window != nil else { return }
        try routes.checkReleaseDefaults()
        guard let current = window, ready, let candidate = current.candidate, let observed = current.observed else {
            try fail("timeout")
        }
        let time = now()
        guard time.isFinite, time >= observed, time - observed <= 0.25, time - current.started <= 3 else {
            try fail("timeout")
        }
        try validate(candidate)
        let fresh = try readFresh()
        guard fresh == candidate else {
            try check(fresh)
            try fail("unsettled")
        }
        let finalTime = now()
        guard finalTime.isFinite, finalTime >= time, finalTime - observed <= 0.25,
            finalTime - current.started <= 3 else { try fail("timeout") }
        if candidate != committed {
            try report(committed, candidate, reason: "accepted")
        }
        committed = candidate
        window = nil
    }

    func stage(_ name: String) throws {
        try invalidatingOnFailure { try performStage(name) }
    }

    private func performStage(_ name: String) throws {
        if name != "active" { phase = name }
        try event("playbackStage", name)
        try routes.checkReleaseDefaults()
        if name == "active" {
            activeBaseline = try activeRoutes()
            try routes.checkReleaseDefaults()
            phase = name
        }
        guard !reportedBaseline else { return }
        let endpoints = routes.endpoints
        let input = role(committed.input, endpoints[0].deviceID, endpoints[1].deviceID)
        let output = role(committed.output, endpoints[2].deviceID, endpoints[3].deviceID)
        let alerts = role(committed.systemOutput, endpoints[2].deviceID, endpoints[3].deviceID)
        let baseline = "stage=\(phase) status=baseline input=\(input) playback=\(output) alerts=\(alerts)"
        try event("playbackDefaults", baseline)
        reportedBaseline = true
    }

    func endWarmup() {
        if window != nil || activeMove != nil { releaseMoveEligible = false }
        window = nil
        phase = "cleanup"
    }

    func check(_ value: AudioDefaults) throws {
        trackReleaseMove(value)
        try invalidatingOnFailure { try checkValue(value) }
    }

    private func trackReleaseMove(_ value: AudioDefaults) {
        let previous = releaseMoveObservation ?? routes.initialDefaults
        guard value != previous else { return }
        if releaseMoveTarget == nil && matched(previous, value) && phase != "cleanup" {
            releaseMoveTarget = value
        } else {
            releaseMoveEligible = false
        }
        releaseMoveObservation = value
    }

    private func checkValue(_ value: AudioDefaults) throws {
        if value != committed { observedDrift = true }
        if activeMove != nil || (phase == "active" && value != committed) {
            try checkActive(value)
            return
        }
        guard var current = window else {
            guard value == committed else {
                if value != lastReported {
                    try report(committed, value, reason: "refused")
                    lastReported = value
                }
                throw SilentRoutes.Blocked.defaultsChanged
            }
            return
        }
        try checkWindow(value, current: &current)
    }

    private func checkWindow(_ value: AudioDefaults, current: inout Window) throws {
        let time = now()
        guard time.isFinite, time >= current.started, time - current.started <= 3,
            current.observed.map({ time >= $0 }) ?? true else { try fail("timeout") }
        guard allowed(value) else {
            if value != lastReported {
                try report(committed, value, reason: "refused")
                lastReported = value
            }
            throw SilentRoutes.Blocked.defaultsChanged
        }
        if value != lastReported {
            try report(lastReported, value, reason: value == committed ? "restored" : "changing")
            lastReported = value
        }
        if current.candidate != value || current.observed.map({ time - $0 > 0.25 }) == true {
            current.candidate = value
            current.since = time
        }
        current.observed = time
        window = current
    }

    private func activeRoutes() throws -> [ActiveRoute] {
        try routes.endpoints.enumerated().map { index, endpoint in
            let value = try routes.observe(endpoint, index < 2)
            guard value.alive, value.uid == endpoint.uid, value.transport == endpoint.transport,
                  value.rate.isFinite, value.rate > 0,
                  index < 2 ? value.channels == 1 : value.channels > 0 else {
                routes.routeFailure = "identity"
                throw SilentRoutes.Blocked.deviceChanged
            }
            return ActiveRoute(format: .init(rate: value.rate, channels: value.channels), busy: value.busy)
        }
    }

    private func verifyActive(_ candidate: AudioDefaults) throws {
        try routes.playbackValidateEndpoints()
        guard try activeRoutes() == activeBaseline else {
            routes.routeFailure = "format"
            throw SilentRoutes.Blocked.formatChanged
        }
        guard try readFresh() == candidate else { try fail("unsettled") }
    }

    private func checkActive(_ value: AudioDefaults) throws {
        guard phase == "active", !activeMoveUsed else { try fail("unsettled") }
        guard matched(committed, value) else {
            try report(committed, value, reason: "refused")
            throw SilentRoutes.Blocked.defaultsChanged
        }
        let time = now()
        guard time.isFinite else { try fail("timeout") }
        if var current = activeMove {
            guard current.candidate == value, let observed = current.observed,
                  time >= observed, time - observed <= 0.25, time - current.started <= 3 else {
                try fail("unsettled")
            }
            current.observed = time
            activeMove = current
            if time - current.since >= 0.5 {
                try verifyActive(value)
                let finalTime = now()
                guard finalTime.isFinite, finalTime >= time, finalTime - time <= 0.25,
                      finalTime - current.started <= 3 else { try fail("timeout") }
                try report(committed, value, reason: "accepted")
                committed = value
                lastReported = value
                activeMove = nil
                activeMoveUsed = true
            }
        } else {
            try verifyActive(value)
            let verified = now()
            guard verified.isFinite, verified >= time, verified - time <= 0.25 else { try fail("timeout") }
            activeMove = Window(started: time, candidate: value, since: verified, observed: verified)
            try report(committed, value, reason: "changing")
        }
    }

    private func validate(_ candidate: AudioDefaults) throws {
        guard candidate != committed else { return }
        do {
            try routes.playbackValidateEndpoints()
        } catch {
            try report(committed, candidate, reason: "refused")
            throw error
        }
    }

    private func readFresh() throws -> AudioDefaults {
        do {
            return try routes.readDefaults()
        } catch {
            try readFailure(error)
            throw error
        }
    }

    func readFailure(_ error: Error) throws {
        releaseMoveEligible = false
        if error is SilentRoutes.Blocked { return }
        try event("playbackDefaults", "stage=\(phase) status=unavailable")
    }

    private func fail(_ reason: String) throws -> Never {
        try event("playbackDefaults", "stage=\(phase) status=\(reason)")
        throw SilentRoutes.Blocked.defaultsChanged
    }

}

extension PlaybackDefaults {
    private func matched(_ old: AudioDefaults, _ new: AudioDefaults) -> Bool {
        let endpoints = routes.endpoints
        return old.systemOutput == new.systemOutput
            && ((old.input == endpoints[0].deviceID && old.output == endpoints[2].deviceID
                 && new.input == endpoints[1].deviceID && new.output == endpoints[3].deviceID)
                || (old.input == endpoints[1].deviceID && old.output == endpoints[3].deviceID
                    && new.input == endpoints[0].deviceID && new.output == endpoints[2].deviceID))
    }

    private func allowed(_ value: AudioDefaults) -> Bool {
        let endpoints = routes.endpoints
        return move(committed.input, value.input, endpoints[0].deviceID, endpoints[1].deviceID)
            && move(committed.output, value.output, endpoints[2].deviceID, endpoints[3].deviceID)
            && move(committed.systemOutput, value.systemOutput, endpoints[2].deviceID, endpoints[3].deviceID)
    }

    private func move(_ old: UInt32, _ new: UInt32, _ first: UInt32, _ second: UInt32) -> Bool {
        old == new || (first != second && ((old == first && new == second) || (old == second && new == first)))
    }

    private func report(_ old: AudioDefaults, _ new: AudioDefaults, reason: String) throws {
        let ids = routes.endpoints.map(\.deviceID)
        let fields = [
            field("input", old.input, new.input, ids[0], ids[1]),
            field("playback", old.output, new.output, ids[2], ids[3]),
            field("alerts", old.systemOutput, new.systemOutput, ids[2], ids[3])
        ].compactMap { $0 }.joined(separator: " ")
        try event("playbackDefaults", "stage=\(phase) status=\(reason) \(fields)")
    }

    private func field(
        _ name: String, _ old: UInt32, _ new: UInt32, _ first: UInt32, _ second: UInt32
    ) -> String? {
        guard old != new else { return nil }
        return "\(name)=\(role(old, first, second))->\(role(new, first, second))"
    }

    private func role(_ id: UInt32, _ first: UInt32, _ second: UInt32) -> String {
        if id == kAudioObjectUnknown || id == kAudioObjectSystemObject { return "unavailable" }
        if id == first { return "A" }
        if id == second { return "B" }
        return "other"
    }
}
