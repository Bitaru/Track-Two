import ConversationCore
import Foundation

struct DirectHiddenEnvironment {
    let now: () -> TimeInterval
    let pump: (TimeInterval) -> Void
    let authorized: () -> Bool
    let connected: (Selection) -> Bool
    let sample: (Selection) throws -> DirectRouteSnapshot
    let defaults: () throws -> AudioDefaults
    let makeSink: (UInt32) throws -> any DirectOutputSink

    static var live: DirectHiddenEnvironment {
        DirectHiddenEnvironment(
            now: { ProcessInfo.processInfo.systemUptime },
            pump: { _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: $0)) },
            authorized: { BluetoothAccess.authorized }, connected: { ArbiterLive.connected($0) },
            sample: { try DirectRouteProbe.live.sample($0) }, defaults: { try audioDefaults() },
            makeSink: { try HALSilentSink.direct(deviceID: $0) })
    }
}

enum DirectHiddenDiagnostic {
    static func run(
        selection: Selection, deadline: TimeInterval, cancelled: () -> Bool,
        event: (String, String) throws -> Void, environment: DirectHiddenEnvironment = .live
    ) throws -> (RunOutcome, String) {
        try withoutActuallyEscaping(cancelled) { cancel in
            try withoutActuallyEscaping(event) { emit in
                try DirectHiddenSession(selection: selection, deadline: deadline, cancelled: cancel,
                                        event: emit, environment: environment).run()
            }
        }
    }
}

final class DirectHiddenSession {
    struct Halt: Error {
        let outcome: RunOutcome
        let reason: String
    }
    let selection: Selection
    let deadline: TimeInterval
    let cancelled: () -> Bool
    let event: (String, String) throws -> Void
    let environment: DirectHiddenEnvironment
    var pins: DirectHiddenRoutes?
    var sink: (any DirectOutputSink)?
    var startAttempted = false
    var lastTotals: SilentTotals?
    var lastHeartbeat: TimeInterval = 0
    var activeEnd: TimeInterval = 0
    var cleanupEventError: Error?
    var lastRoutesReport: String?
    var lastDefaultsReport: String?
    var sampleTime: TimeInterval = 0

    init(selection: Selection, deadline: TimeInterval, cancelled: @escaping () -> Bool,
         event: @escaping (String, String) throws -> Void, environment: DirectHiddenEnvironment) {
        self.selection = selection
        self.deadline = min(deadline, environment.now() + 10)
        self.cancelled = cancelled
        self.event = event
        self.environment = environment
    }

    func check() throws {
        if cancelled() { throw Halt(outcome: .cancelled, reason: "The diagnostic was cancelled.") }
        if environment.now() >= deadline { throw Halt(outcome: .timedOut, reason: "The diagnostic deadline expired.") }
    }

    func emit(_ kind: String, _ value: String) throws {
        try check()
        try event(kind, value)
        try check()
    }

    func run() throws -> (RunOutcome, String) {
        var interrupted: Halt?
        var thrown: Error?
        do {
            try prepare()
            try activate()
            try monitor()
        } catch let halt as Halt {
            interrupted = halt
        } catch {
            thrown = error
        }
        let cleanupFailure = cleanup()
        if let thrown { throw thrown }
        if let cleanupEventError { throw cleanupEventError }
        if let cleanupFailure { return (.failed, cleanupFailure) }
        if let interrupted { return (interrupted.outcome, interrupted.reason) }
        do { return try settle() } catch let halt as Halt { return (halt.outcome, halt.reason) }
    }

    func prepare() throws {
        try check()
        guard environment.authorized(), environment.connected(selection) else {
            throw Halt(outcome: .failed, reason: "Authorization or a paired connection is unavailable.")
        }
        let sample = try readSample()
        let defaults = try readDefaults()
        guard let routes = DirectHiddenRoutes(sample, defaults: defaults) else {
            throw Halt(outcome: .failed, reason: "Selected routes are not eligible for direct output.")
        }
        pins = routes
        try report(sample, defaults: defaults)
        try emit("eligibility", "Target: \(routes.role); rate: \(routes.format.rate); "
                 + "channels: \(routes.format.channels); all routes idle.")
        _ = try observe(active: false)
    }

    func readSample() throws -> DirectRouteSnapshot {
        do { return try environment.sample(selection) } catch let problem as DirectRouteProbe.Problem {
            try emit("failure", "Route \(problem.stage.rawValue): \(problem.role.rawValue).")
            throw Halt(outcome: .failed, reason: "Selected route inspection failed.")
        } catch {
            try emit("failure", "Route inspection failed.")
            throw Halt(outcome: .failed, reason: "Selected route inspection failed.")
        }
    }

    func readDefaults() throws -> AudioDefaults {
        do { return try environment.defaults() } catch {
            try emit("failure", "Defaults inspection failed.")
            throw Halt(outcome: .failed, reason: "Audio defaults could not be inspected.")
        }
    }

    func observe(active: Bool) throws -> DirectRouteSnapshot {
        try check()
        guard environment.authorized(), environment.connected(selection), let pins else {
            throw Halt(outcome: .failed, reason: "Authorization or a paired connection was lost.")
        }
        let sample = try readSample()
        sampleTime = environment.now()
        let defaults = try readDefaults()
        try report(sample, defaults: defaults)
        guard pins.valid(sample, defaults: defaults, active: active) else {
            throw Halt(outcome: .failed, reason: "Selected routes, formats or defaults changed unsafely.")
        }
        try check()
        return sample
    }

    func report(_ sample: DirectRouteSnapshot, defaults: AudioDefaults) throws {
        let routes = sample.routes
        let states = ArbiterRoutes.endpoints(routes).map { $0.state.rawValue }.joined(separator: ", ")
        let routeReport = "A input, A output, B input, B output: \(states); "
            + "A profile: \(routes.aProfile.rawValue); B profile: \(routes.bProfile.rawValue)."
        let defaultsReport = ArbiterRoutes.defaultRoles(defaults, snapshot: routes)
        if routeReport != lastRoutesReport {
            try emit("routes", routeReport)
            lastRoutesReport = routeReport
        }
        if defaultsReport != lastDefaultsReport {
            try emit("defaults", defaultsReport)
            lastDefaultsReport = defaultsReport
        }
    }

    func settle() throws -> (RunOutcome, String) {
        var stableSince: TimeInterval?
        var stable: DirectRouteSnapshot?
        var lastSampleTime: TimeInterval?
        while true {
            let sample = try observe(active: false)
            let now = environment.now()
            if stable != sample || lastSampleTime.map({ sampleTime - $0 > 0.25 }) == true {
                stable = sample
                stableSince = sampleTime
            }
            lastSampleTime = sampleTime
            if let since = stableSince, sampleTime - since >= 0.5 {
                try emit("cleanup", "Selected routes remained idle after disposal.")
                if pins?.recovered(sample) == true {
                    return (.passed, "Visible physical recovery remained stable after clean teardown; "
                            + "audibility and ownership were not tested.")
                }
                return (.pending, "Routes remained idle, but visible physical recovery was not observed.")
            }
            environment.pump(min(0.1, max(0, deadline - now)))
            try check()
        }
    }
}
