import ConversationCore
import Foundation

enum VoiceTrial {
    enum Problem: Error { case notReady }

    struct BridgeDependencies {
        let now: () -> Double
        let sleep: (Double) -> Void
        let outputs: OutputTrial.Outputs
    }

    static func live(
        endpoints: [String: Endpoint], command: String, duration: Double,
        event: (String, String) throws -> Void, cancelled: () -> Bool
    ) throws -> VoiceMeasurement {
        if command == "bridge" || AcousticProgram(command: command) != nil {
            let panel =
                try AcousticProgram(command: command).map { try VoicePanel(acoustic: $0) }
                ?? VoicePanel(solo: false)
            return try withoutActuallyEscaping(event) { event in
                try withoutActuallyEscaping(cancelled) { cancelled in
                    try runBridge(
                        duration: duration, prompts: panel,
                        callbacks: BridgeCallbacks(event: event, cancelled: cancelled),
                        dependencies: BridgeDependencies(
                            now: { ProcessInfo.processInfo.systemUptime },
                            sleep: { Thread.sleep(forTimeInterval: $0) },
                            outputs: { event, cancelled, body in
                                try OutputTransport.withBridge(
                                    endpoints: endpoints, event: event, cancelled: cancelled, body: body)
                            }), command: command)
                }
            }
        }
        guard !command.hasPrefix("bridge-acoustic-") else { throw RunContractError.invalidDuration }
        let panel = try VoicePanel(solo: true)
        defer { panel.close() }
        try awaitReady(
            panel, event: event, cancelled: cancelled,
            now: { ProcessInfo.processInfo.systemUptime }, sleep: { Thread.sleep(forTimeInterval: $0) })
        try panel.show(.warmup)
        return try withoutActuallyEscaping(cancelled) { cancelled in
            let driver = VoiceSession(prompts: panel, cancelled: cancelled)
            let preflight = try SilentTrial.withVoice(
                endpoints: endpoints, order: command == "solo-ba" ? .ba : .ab,
                event: { kind, detail in
                    if kind == "stopped" { try? panel.show(.stopped) }
                    try event(kind, detail)
                }, cancelled: { cancelled() || panel.cancelled() },
                body: { transport in
                    try driver.run(
                        transport: transport, command: command, duration: duration,
                        targets: VoiceDirection.allCases.shuffled())
                })
            return measurement(
                preflight: preflight, phases: driver.phases, rounds: driver.rounds, issue: driver.issue)
        }
    }

    static func validateBridge(duration: Double, targets: [VoiceDirection]) throws {
        guard VoiceEvidence.validDuration(duration, command: "bridge"), targets.isEmpty else {
            throw RunContractError.invalidDuration
        }
    }

    struct BridgeCallbacks {
        let event: OutputTrial.Event
        let cancelled: () -> Bool
    }

    static func runBridge(
        duration: Double, prompts: any VoicePrompts, event: OutputTrial.Event, cancelled: () -> Bool,
        dependencies: BridgeDependencies
    ) throws -> VoiceMeasurement {
        try withoutActuallyEscaping(event) { event in
            try withoutActuallyEscaping(cancelled) { cancelled in
                try runBridge(
                    duration: duration, prompts: prompts,
                    callbacks: BridgeCallbacks(event: event, cancelled: cancelled),
                    dependencies: dependencies, command: "bridge")
            }
        }
    }

    static func runBridge(
        duration: Double, prompts: any VoicePrompts, callbacks: BridgeCallbacks,
        dependencies: BridgeDependencies, command: String
    ) throws -> VoiceMeasurement {
        let event = callbacks.event
        let cancelled = callbacks.cancelled
        defer { prompts.close() }
        guard command == "bridge" || AcousticProgram(command: command) != nil,
            VoiceEvidence.validDuration(duration, command: command)
        else { throw RunContractError.invalidDuration }
        try awaitReady(
            prompts, event: event, cancelled: cancelled, now: dependencies.now, sleep: dependencies.sleep)
        try prompts.show(.warmup)
        return try withoutActuallyEscaping(event) { event in
            try withoutActuallyEscaping(cancelled) { cancelled in
                let stopped = { cancelled() || prompts.cancelled() }
                let driver = VoiceSession(prompts: prompts, cancelled: stopped)
                let report: OutputTrial.Event = { kind, detail in
                    if kind == "stopped" { try? prompts.show(.stopped) }
                    try event(kind, detail)
                }
                let preflight = try dependencies.outputs(report, stopped) { transport in
                    try driver.run(transport: transport, command: command, duration: duration, targets: [])
                }
                if stopped() { throw IndependentCapture.Problem.cancelled }
                return VoiceMeasurement(
                    preflight: nil, phases: driver.phases, rounds: [],
                    issue: preflight.voiceIssue(
                        mode: .bAddOutputA, issue: driver.issue), outputPreflight: preflight)
            }
        }
    }

    static func measurement(
        preflight: SilentMeasurement, phases: [VoicePhase], rounds: [SoloRound], issue: VoiceIssue?
    ) -> VoiceMeasurement {
        let result: VoiceIssue?
        if !preflight.recovered {
            result = .cleanup
        } else if preflight.stage != .second || preflight.finding != nil {
            result = .preflight
        } else if preflight.issue != nil && (issue == nil || issue == .responseTimeout) {
            result = .transport
        } else {
            result = issue
        }
        return VoiceMeasurement(preflight: preflight, phases: phases, rounds: rounds, issue: result)
    }

    static func awaitReady(
        _ prompts: any VoicePrompts, event: (String, String) throws -> Void,
        cancelled: () -> Bool, now: () -> Double, sleep: (Double) -> Void
    ) throws {
        let start = now()
        var previous = start
        var heartbeat = start
        var stagnant = 0
        while true {
            if cancelled() || prompts.cancelled() { throw IndependentCapture.Problem.cancelled }
            let current = now()
            guard current.isFinite, current >= previous, current - start < 15 else { throw Problem.notReady }
            if prompts.ready() {
                if cancelled() || prompts.cancelled() { throw IndependentCapture.Problem.cancelled }
                let approvedAt = now()
                guard approvedAt.isFinite, approvedAt >= current, approvedAt - start < 15 else {
                    throw Problem.notReady
                }
                return
            }
            if current == previous { stagnant += 1 } else { stagnant = 0 }
            guard stagnant < 100 else { throw Problem.notReady }
            if current - heartbeat >= 1 {
                try event("progress", "Waiting for readiness.")
                heartbeat = current
            }
            previous = current
            sleep(0.02)
        }
    }
}
