import Foundation

enum ConnectBReason: String {
    case restored = "Connection and audio routes remained stable; audio was not tested."
    case authorization = "Bluetooth authorization is required; audio was not tested."
    case defaultsChanged = "Audio defaults changed; audio was not tested."
    case inspection = "Audio conditions could not be inspected; audio was not tested."
    case preconditions = "Connection preconditions were not met; audio was not tested."
    case cancelled = "Connection diagnostic cancelled; audio was not tested."
    case deadline = "Connection diagnostic timed out; audio was not tested."
    case rejected = "Connection request was rejected; audio was not tested."
    case callbackFailure = "Connection completion failed or was ambiguous; audio was not tested."
    case missingCallback = "Connection completion was not observed; audio was not tested."
    case missingBaseband = "Baseband connection was not observed; audio was not tested."
    case missingAudio = "Both audio routes were not observed; audio was not tested."
    case instability = "Connection or audio routes were unstable; audio was not tested."
    case defaultsUnstable = "Audio defaults were unstable; audio was not tested."
}

struct ConnectBEnvironment {
    var now: () -> TimeInterval
    var pump: (TimeInterval) -> Void
    var authorized: () -> Bool
    var routes: () throws -> [Endpoint]
    var defaults: () throws -> AudioDefaults
    var idle: (Endpoint) throws -> Bool
    var prepare: (String) -> Bool
    var ready: (String) -> Bool
    var start: () -> Int32
    var state: () -> ConnectBCompletion
    var connected: () -> Bool
}

enum ConnectBDiagnostic {
    static func run(
        selection: Selection, deadline: TimeInterval, cancelled: () -> Bool,
        event: (String, String) throws -> Void
    ) throws -> ConnectBResult {
        let link = ConnectBLink()
        let environment = ConnectBEnvironment(
            now: { ProcessInfo.processInfo.systemUptime },
            pump: { _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: $0)) },
            authorized: { BluetoothAccess.authorized }, routes: { try inventory() },
            defaults: { try audioDefaults() }, idle: { try $0.isIdle() },
            prepare: { link.prepare(address: $0) }, ready: { link.ready(address: $0) },
            start: { link.start() }, state: { link.state }, connected: { link.connected })
        return try run(
            selection: selection, deadline: deadline, cancelled: cancelled, event: event, environment: environment)
    }

    static func run(
        selection: Selection, deadline: TimeInterval, cancelled: () -> Bool,
        event: (String, String) throws -> Void, environment: ConnectBEnvironment
    ) throws -> ConnectBResult {
        try AACPDiagnostic.validate(selection)
        let end = min(deadline, environment.now() + 20)
        if let result = stop(environment: environment, end: end, cancelled: cancelled) { return result }
        guard environment.authorized() else { return ConnectBResult(.pending, .authorization) }
        let address = String(selection.participantB.inputUID.dropLast(":input".count))
        let initial: ConnectBPreflight
        do {
            guard let snapshot = try ConnectBPreflight.capture(selection: selection, environment: environment) else {
                return ConnectBResult(.pending, .preconditions)
            }
            initial = snapshot
        } catch { return ConnectBResult(.pending, .inspection) }
        guard environment.prepare(address) else { return ConnectBResult(.pending, .preconditions) }
        do {
            guard let current = try ConnectBPreflight.capture(selection: selection, environment: environment),
                current == initial, environment.authorized(), environment.ready(address)
            else { return ConnectBResult(.pending, .preconditions) }
        } catch { return ConnectBResult(.pending, .inspection) }
        if let result = stop(environment: environment, end: end, cancelled: cancelled) { return result }
        let status = environment.start()
        let budgetEnd = environment.now() + 10
        let observationEnd = min(end, budgetEnd)
        try event("submission", "B connection request status: \(status).")
        guard status == 0 else { return ConnectBResult(.failed, .rejected) }
        return try withoutActuallyEscaping(cancelled) { cancel in
            try withoutActuallyEscaping(event) { emit in
                try ConnectBObservation(
                    selection: selection, initial: initial, environment: environment, end: observationEnd,
                    deadline: end, cancelled: cancel, event: emit
                ).run()
            }
        }
    }

    private static func stop(
        environment: ConnectBEnvironment, end: TimeInterval, cancelled: () -> Bool
    ) -> ConnectBResult? {
        if cancelled() { return ConnectBResult(.cancelled, .cancelled) }
        if environment.now() >= end { return ConnectBResult(.timedOut, .deadline) }
        return nil
    }
}
