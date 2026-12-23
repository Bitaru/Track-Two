import CoreAudio

final class PlaybackDefaults {
    private unowned let routes: SilentRoutes
    private let now: () -> Double
    private let event: (String, String) throws -> Void
    private var phase = "readiness"
    private var window: Window?
    private var lastReported: AudioDefaults
    private var reportedBaseline = false
    private(set) var observedDrift = false
    private(set) var committed: AudioDefaults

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

    func begin(destinationA: Bool) throws {
        try stage(destinationA ? "prepareA" : "prepareB")
        let time = now()
        guard time.isFinite else { try fail("timeout") }
        window = Window(started: time, since: time)
    }

    var ready: Bool {
        guard let window, window.candidate != nil, let observed = window.observed else { return false }
        return observed - window.since >= 0.5
    }

    func finish() throws {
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
        phase = name
        try event("playbackStage", name)
        try routes.checkReleaseDefaults()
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
        window = nil
        phase = "cleanup"
    }

    func check(_ value: AudioDefaults) throws {
        if value != committed { observedDrift = true }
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
        if error is SilentRoutes.Blocked { return }
        try event("playbackDefaults", "stage=\(phase) status=unavailable")
    }

    private func fail(_ reason: String) throws -> Never {
        try event("playbackDefaults", "stage=\(phase) status=\(reason)")
        throw SilentRoutes.Blocked.defaultsChanged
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
