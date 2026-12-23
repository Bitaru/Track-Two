import ConversationCore
import Foundation

struct OutputStart: Codable, Sendable {
    let destinationA: Bool
    let routes: SilentRoutes.Snapshot
    let seconds: Double
    let frames: UInt64
    let callbacks: UInt64
}

struct OutputPreflight: Codable, Sendable {
    let synthetic: Bool
    let starts: [OutputStart]
    let issue: SilentIssue?
    let recovered: Bool
    var inputStages: [OutputInputStage]?
    var localStopSucceeded: Bool?
    var inputFailure: InputFailure?
}

struct OutputInputStage: Codable, Sendable {
    let withA: Bool
    let routes: SilentRoutes.Snapshot
    let seconds: Double
    let bFrames: UInt64
    let bNonzeroSamples: UInt64
    let aFrames: UInt64?
    let aNonzeroSamples: UInt64?
    let outputFrames: UInt64
    let outputCallbacks: UInt64
}

struct OutputTransport {
    struct Listening {
        let conversation: Bool
        let readiness: ListeningReadiness
        let release: ListeningRelease
    }

    let endpoints: [String: Endpoint]
    let isolation: RouteIsolation
    let routes: SilentRoutes
    let makeSink: (UInt32) throws -> any SilentSink
    let now: () -> Double
    let sleep: (Double) -> Void
    let synthetic: Bool
    var inputAdapter: (any IndependentAdapter)?
    var recoveryShutdown: RecoveryShutdown?

    static func withOutputs(
        endpoints: [String: Endpoint], mode: OutputMode,
        event: (String, String) throws -> Void, cancelled: () -> Bool,
        body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight {
        guard mode != .baMics else { throw RunContractError.invalidIdentity }
        return try live(endpoints: endpoints).run(mode: mode, event: event, cancelled: cancelled, body: body)
    }

    static func withListening(
        endpoints: [String: Endpoint], options: Listening,
        event: (String, String) throws -> Void, cancelled: () -> Bool,
        body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight {
        try live(endpoints: endpoints).runListening(
            options: options, event: event, cancelled: cancelled, body: body)
    }

    static func withBridge(
        endpoints: [String: Endpoint], event: (String, String) throws -> Void, cancelled: () -> Bool,
        body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight {
        try live(endpoints: endpoints).runBridge(event: event, cancelled: cancelled, body: body)
    }

    static func recovery(
        endpoints: [String: Endpoint], routes: SilentRoutes, shutdown: RecoveryShutdown
    ) throws -> OutputTransport {
        var transport = try live(endpoints: endpoints, routes: routes)
        transport.recoveryShutdown = shutdown
        return transport
    }

    private static func live(
        endpoints: [String: Endpoint], routes: SilentRoutes? = nil
    ) throws -> OutputTransport {
        guard let isolation = RouteIsolation.bluetoothPair(endpoints) else {
            throw RunContractError.invalidIdentity
        }
        let adapter = IndependentLiveAdapter()
        let liveRoutes = try routes ?? SilentRoutes(endpoints: endpoints)
        if routes == nil {
            liveRoutes.startupProbe = .live
            liveRoutes.playbackHidden = routeHidden
        }
        return OutputTransport(
            endpoints: endpoints, isolation: isolation, routes: liveRoutes,
            makeSink: { try HALSilentSink(deviceID: $0) }, now: adapter.now, sleep: adapter.sleep,
            synthetic: false, inputAdapter: adapter)
    }

    func run(
        mode: OutputMode, event: (String, String) throws -> Void, cancelled: () -> Bool,
        body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight {
        guard mode != .baMics, endpoints["aOutput"] != nil, endpoints["bOutput"] != nil,
            !mode.usesMicrophones || (inputAdapter != nil && endpoints["aInput"] != nil && endpoints["bInput"] != nil)
        else {
            throw RunContractError.invalidIdentity
        }
        return try execute(mode: mode, purpose: .control, event: event, cancelled: cancelled, body: body)
    }

    func runBridge(
        event: (String, String) throws -> Void, cancelled: () -> Bool,
        body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight {
        guard inputAdapter != nil, endpoints["aInput"] != nil, endpoints["bInput"] != nil,
            endpoints["aOutput"] != nil, endpoints["bOutput"] != nil
        else { throw RunContractError.invalidIdentity }
        return try execute(mode: .bAddOutputA, purpose: .bridge, event: event, cancelled: cancelled, body: body)
    }

    func runListening(
        options: Listening, event: (String, String) throws -> Void, cancelled: () -> Bool,
        body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight {
        guard endpoints["aOutput"] != nil, endpoints["bOutput"] != nil,
            !options.conversation || (inputAdapter != nil && endpoints["aInput"] != nil && endpoints["bInput"] != nil)
        else { throw RunContractError.invalidIdentity }
        return try withoutActuallyEscaping(event) { event in
            try withoutActuallyEscaping(cancelled) { cancelled in
                let state = OutputMonitor(
                    transport: self, event: event, cancelled: cancelled, bridge: options.conversation,
                    options: options)
                return try state.run(mode: options.conversation ? .bAddOutputA : .abNoMics, body: body)
            }
        }
    }

    func runRecovery(
        event: (String, String) throws -> Void, cancelled: () -> Bool,
        body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight {
        guard inputAdapter != nil, endpoints["aInput"] != nil, endpoints["bInput"] != nil,
            endpoints["aOutput"] != nil, endpoints["bOutput"] != nil
        else { throw RunContractError.invalidIdentity }
        return try execute(mode: .bAddOutputA, purpose: .recovery, event: event, cancelled: cancelled, body: body)
    }

    private func execute(
        mode: OutputMode, purpose: OutputMonitor.Purpose, event: (String, String) throws -> Void,
        cancelled: () -> Bool, body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight {
        return try withoutActuallyEscaping(event) { event in
            try withoutActuallyEscaping(cancelled) { cancelled in
                try withoutActuallyEscaping(body) { body in
                    let state = OutputMonitor(
                        transport: self, event: event, cancelled: cancelled,
                        bridge: purpose == .bridge, recovery: purpose == .recovery)
                    return try state.run(mode: mode, body: body)
                }
            }
        }
    }
}
