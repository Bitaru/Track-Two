import ConversationCore
import Foundation

struct OutputMeasurement: Codable, Sendable {
    let mode: OutputMode
    let microphonePreflight: SilentMeasurement?
    let outputPreflight: OutputPreflight?
    let phases: [VoicePhase]
    let rounds: [SoloRound]
    let issue: VoiceIssue?
}

enum OutputTrial {
    typealias Event = (String, String) throws -> Void
    typealias Body = (any VoiceTransport) throws -> Void
    typealias Microphones = (Event, () -> Bool, Body) throws -> SilentMeasurement
    typealias Outputs = (Event, () -> Bool, Body) throws -> OutputPreflight

    struct Dependencies {
        let now: () -> Double
        let sleep: (Double) -> Void
        let microphones: Microphones
        let outputs: Outputs
    }

    static func live(
        endpoints: [String: Endpoint], mode: OutputMode,
        event: (String, String) throws -> Void, cancelled: () -> Bool
    ) throws -> OutputMeasurement {
        let panel = try VoicePanel(outputMode: mode)
        return try run(
            mode: mode, prompts: panel, event: event, cancelled: cancelled,
            dependencies: Dependencies(
                now: { ProcessInfo.processInfo.systemUptime }, sleep: { Thread.sleep(forTimeInterval: $0) },
                microphones: { event, cancelled, body in
                    try SilentTrial.withVoice(
                        endpoints: endpoints, order: .ba, event: event, cancelled: cancelled, body: body)
                },
                outputs: { event, cancelled, body in
                    try OutputTransport.withOutputs(
                        endpoints: endpoints, mode: mode, event: event, cancelled: cancelled, body: body)
                }))
    }

    static func run(
        mode: OutputMode, prompts: any VoicePrompts, event: Event, cancelled: () -> Bool,
        dependencies: Dependencies
    ) throws -> OutputMeasurement {
        defer { prompts.close() }
        try VoiceTrial.awaitReady(
            prompts, event: event, cancelled: cancelled, now: dependencies.now, sleep: dependencies.sleep)
        try prompts.show(.warmup)
        return try withoutActuallyEscaping(event) { event in
            try withoutActuallyEscaping(cancelled) { cancelled in
                let stopped = { cancelled() || prompts.cancelled() }
                let driver = VoiceSession(prompts: prompts, cancelled: stopped)
                let report: Event = { kind, detail in
                    if kind == "stopped" { try? prompts.show(.stopped) }
                    try event(kind, detail)
                }
                let body: Body = { transport in
                    try driver.run(
                        transport: transport, command: mode.command, duration: mode.duration,
                        targets: mode.targets.shuffled())
                }
                let microphonePreflight: SilentMeasurement?
                let outputPreflight: OutputPreflight?
                if mode == .baMics {
                    microphonePreflight = try dependencies.microphones(report, stopped, body)
                    outputPreflight = nil
                } else {
                    microphonePreflight = nil
                    outputPreflight = try dependencies.outputs(report, stopped, body)
                }
                if stopped() { throw IndependentCapture.Problem.cancelled }
                return measurement(
                    OutputMeasurement(
                        mode: mode, microphonePreflight: microphonePreflight, outputPreflight: outputPreflight,
                        phases: driver.phases, rounds: driver.rounds, issue: driver.issue))
            }
        }
    }

    static func measurement(_ measurement: OutputMeasurement) -> OutputMeasurement {
        let mode = measurement.mode
        let microphonePreflight = measurement.microphonePreflight
        let outputPreflight = measurement.outputPreflight
        let phases = measurement.phases
        let rounds = measurement.rounds
        let issue = measurement.issue
        let result: VoiceIssue?
        if let preflight = microphonePreflight {
            result =
                preflight.issue == .cleanup
                ? .cleanup
                : VoiceTrial.measurement(preflight: preflight, phases: phases, rounds: rounds, issue: issue).issue
        } else if let preflight = outputPreflight {
            result = preflight.voiceIssue(mode: mode, issue: issue)
        } else {
            result = .preflight
        }
        return OutputMeasurement(
            mode: mode, microphonePreflight: microphonePreflight, outputPreflight: outputPreflight,
            phases: phases, rounds: rounds, issue: result)
    }
}

extension OutputPreflight {
    func voiceIssue(mode: OutputMode, issue: VoiceIssue?) -> VoiceIssue? {
        let incomplete =
            starts.count != (mode.onlyOutputB ? 1 : 2)
            || (mode.requiredInputStages > 0 && inputStages?.count != mode.requiredInputStages)
        if !recovered || self.issue == .cleanup { return .cleanup }
        if incomplete { return .preflight }
        if self.issue != nil && (issue == nil || issue == .responseTimeout) { return .transport }
        return issue
    }
}
