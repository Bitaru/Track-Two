import AppKit
import ConversationCore
import Foundation

enum RecoveryTrial {
    typealias Event = (String, String) throws -> Void
    typealias Body = (any VoiceTransport) throws -> Void
    typealias Transport = (RecoveryBinding, Event, () -> Bool, Body) throws -> OutputPreflight

    struct Dependencies {
        let now: () -> Double
        let pause: (Double) -> Void
        let sample: (RecoverySamplePurpose) throws -> RecoveryPresence
        let panel: (Bool) throws -> any RecoveryPrompts
        let power: () -> RecoveryPowerState
        let transport: Transport
        let synthetic: Bool
        var powerSnapshot: (() -> RecoveryPowerSnapshot)?
        var defaultRoles: (() -> RecoveryDefaultRoles?)?
        var verifiedBinding: ((RecoveryBinding) -> RecoveryBinding)?
        var pinWake: ((RecoveryBinding) -> Void)?
    }

    static func live(
        endpoints: [String: Endpoint], scenario: RecoveryScenario,
        event: (String, String) throws -> Void, cancelled: () -> Bool, fence: RecoveryShutdownFence
    ) throws -> RecoveryMeasurement {
        guard Thread.isMainThread else { throw VoicePanel.Problem.mainThreadRequired }
        let routes = try RecoveryRoutes(endpoints: endpoints, builtInUID: recoveryBuiltInUID)
        routes.verifyAlert = { try verifyRecoveryAlert($0, expectedUID: $1) }
        let power = RecoveryPower()
        defer { power.close() }
        var transportCount = 0
        let pause: (Double) -> Void = pump
        let dependencies = Dependencies(
            now: { ProcessInfo.processInfo.systemUptime },
            pause: pause,
            sample: routes.sample,
            panel: { try VoicePanel(recovery: scenario, verification: $0) },
            power: { power.state },
            transport: { binding, event, cancelled, body in
                transportCount += 1
                let reconnected = scenario == .reconnect && transportCount > 1
                do {
                    let returning = transportCount > 1
                    let transportRoutes: SilentRoutes
                    if returning {
                        transportRoutes = try routes.returningTransportRoutes(
                            for: binding, wake: !reconnected, restarting: transportCount > 2, probe: .live,
                            observe: { try $0.silentObservation(input: $1) })
                    } else {
                        transportRoutes = try routes.initialTransportRoutes(
                            endpoints: binding.endpoints, probe: .live, allowAlertFallback: scenario == .sleepWake)
                    }
                    let shutdown = RecoveryShutdown(
                        now: { ProcessInfo.processInfo.systemUptime }, pause: pause,
                        deadline: {
                            guard scenario == .sleepWake && !returning else { return nil }
                            return power.snapshot.sleepAt.map { $0 + 45 }
                        }, fence: fence)
                    return try OutputTransport.recovery(
                        endpoints: binding.endpoints, routes: transportRoutes, shutdown: shutdown
                    ).runRecovery(event: event, cancelled: cancelled, body: body)
                } catch SilentRoutes.Blocked.defaultsChanged {
                    try event("recoveryDefaults", "changed")
                    throw SilentRoutes.Blocked.defaultsChanged
                } catch RecoveryDefaultsError.unavailable {
                    try event("recoveryDefaults", "unavailable")
                    throw RecoveryDefaultsError.unavailable
                }
            }, synthetic: false, powerSnapshot: { power.snapshot }, defaultRoles: { routes.observedDefaults },
            verifiedBinding: routes.verifiedBinding, pinWake: routes.pinWake)
        return try run(scenario: scenario, event: event, cancelled: cancelled, dependencies: dependencies)
    }

    private static func pump(_ seconds: Double) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
        MainActor.assumeIsolated {
            for _ in 0..<32 {
                guard
                    let item = NSApplication.shared.nextEvent(
                        matching: .any, until: .distantPast, inMode: .default, dequeue: true
                    )
                else { break }
                NSApplication.shared.sendEvent(item)
            }
            NSApplication.shared.updateWindows()
        }
    }

    static func run(
        scenario: RecoveryScenario, event: Event, cancelled: () -> Bool,
        dependencies: Dependencies
    ) throws -> RecoveryMeasurement {
        try withoutActuallyEscaping(event) { event in
            try withoutActuallyEscaping(cancelled) { cancelled in
                try RecoverySession(
                    scenario: scenario, event: event, cancelled: cancelled, dependencies: dependencies
                ).run()
            }
        }
    }
}

extension RecoverySession {
    func healthy(_ result: OutputPreflight, initial: Bool) -> Bool {
        let allowed: Bool =
            initial
            ? result.issue == nil || result.issue == .route || result.issue == .input
                || result.issue == .output || result.issue == .cleanup
            : result.issue == nil
        guard allowed, result.localStopSucceeded == true,
            result.starts.map(\.destinationA) == [false, true], result.inputStages?.count == 3
        else { return false }
        if !initial && (!result.recovered || result.issue != nil) { return false }
        if result.synthetic {
            return result.starts.allSatisfy { $0.frames > 0 && $0.callbacks > 0 }
                && result.inputStages?.allSatisfy {
                    $0.bFrames > 0 && $0.bNonzeroSamples > 0 && $0.outputFrames > 0 && $0.outputCallbacks > 0
                        && (!$0.withA || (($0.aFrames ?? 0) > 0 && ($0.aNonzeroSamples ?? 0) > 0))
                } == true
        }
        let issue = result.issue == nil ? nil : result.voiceIssue(mode: .bAddOutputA, issue: nil)
        return (try? result.validate(mode: .bAddOutputA, issue: issue).ready) == true
    }
}
