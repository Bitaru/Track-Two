import ConversationCore
import Foundation

/// Offline software evidence only. This does not establish a physical listening result.
public struct MovieSoakSimulation: Encodable, Sendable {
    public let matchedExpectation: Bool
    let synthetic: Bool
    let scenario: String
    let duration: Double
    let stable: Bool
    let stopped: Bool
    let measurement: Measurement?
    let incident: String?
    let cleanup: Cleanup

    struct Cleanup: Encodable, Sendable {
        let injectionTime: Double?
        let injectionCount, invalidations, captureStarts, captureStops, captureStopsAtInvalidation: Int
        let silentA, silentB, quiescentA, quiescentB: Bool
        let observationsComplete, voiceRouteA, voiceRouteB: Bool
    }

    struct Measurement: Encodable, Sendable {
        let seconds: Double
        let captureCallbacks, captureFrames, captureSignalFrames: UInt64
        let outputAFrames, outputBFrames, outputAConsumed, outputBConsumed: UInt64
        let outputADucked, outputBDucked: UInt64
        let invalidBlocks, underflows, overflows, droppedFrames, discontinuities: UInt64
        let progressSkewSeconds: Double
    }

    enum Problem: Error { case unknownScenario, invalidDuration }

    static func requestedDuration(scenario: String, duration: Double) throws -> ListeningDuration {
        guard ["movie-soak", "movie-soak-conversation", "movie-soak-stall", "movie-soak-stop",
               "movie-soak-disconnect", "movie-soak-format"].contains(scenario)
        else { throw Problem.unknownScenario }
        guard let requested = ListeningDuration(rawValue: duration) else { throw Problem.invalidDuration }
        return requested
    }

    public static func run(scenario: String, duration: Double) throws -> Self {
        let requested = try requestedDuration(scenario: scenario, duration: duration)
        let capture = MovieSoakCapture()
        let transport = MovieSoakTransport(capture: capture, scenario: scenario, duration: duration)
        let conversation = ["movie-soak-conversation", "movie-soak-disconnect", "movie-soak-format"]
            .contains(scenario)
        capture.checkFault = { [weak transport] in try transport?.checkCapture() }
        let outcome = execute(capture: capture, transport: transport, duration: requested, conversation: conversation)
        return report(conversation: conversation, transport: transport, outcome: outcome)
    }

    private struct Outcome {
        let measurement: MacAudioMeasurement?
        let incident: String?
    }

    private static func execute(
        capture: MovieSoakCapture, transport: MovieSoakTransport, duration: ListeningDuration, conversation: Bool
    ) -> Outcome {
        do {
            let measurement = try MacAudioSession(conversation: conversation, duration: duration).runCapture(
                capture, callbacks: .init(mix: {
                    var mix = ListeningMix()
                    mix.muted = transport.mute
                    return mix
                }, started: {}, cancelled: { transport.cancelled }), setup: { stop, body in
                    if stop() { throw IndependentCapture.Problem.cancelled }
                    defer { transport.invalidate() }
                    try body(transport)
                    return OutputPreflight(synthetic: true, starts: [], issue: nil, recovered: true)
                }, authorize: {})
            return Outcome(measurement: measurement, incident: nil)
        } catch MacAudioSession.Problem.stalled {
            return Outcome(measurement: nil, incident: "stalled")
        } catch IndependentCapture.Problem.cancelled {
            return Outcome(measurement: nil, incident: "cancelled")
        } catch SilentRoutes.Blocked.deviceChanged {
            return Outcome(measurement: nil, incident: "deviceChanged")
        } catch MacAudioCaptureError.formatChanged {
            return Outcome(measurement: nil, incident: "formatChanged")
        } catch {
            return Outcome(measurement: nil, incident: "unexpected: \(error)")
        }
    }

    private static func report(conversation: Bool, transport: MovieSoakTransport, outcome: Outcome) -> Self {
        let scenario = transport.scenario
        let duration = transport.duration
        let capture = transport.capture
        let measurement = outcome.measurement
        let incident = outcome.incident
        let stopped = transport.stopped && capture.starts == 1 && capture.stops == 1
        let exercised = transport.valid && transport.pauseA && transport.pauseB && transport.changedA
            && transport.changedB && transport.mutedA && transport.mutedB
            && transport.nearA && transport.nearB && transport.microphones == conversation
            && (!conversation || (transport.voiceRouteA && transport.voiceRouteB))
        let faultScenario = scenario == "movie-soak-disconnect" || scenario == "movie-soak-format"
        let stable = !faultScenario && incident == nil && stopped && exercised && measurement?.transportComplete == true
            && measurement?.silent == false
            && (!conversation || ((measurement?.outputA.duckedFrames ?? 0) > 0
                                   && (measurement?.outputB.duckedFrames ?? 0) > 0))
        let matched = matches(transport: transport, stable: stable, stopped: stopped,
                              exercised: exercised, incident: incident)
        let cleanup = Cleanup(injectionTime: transport.injectionTime, injectionCount: transport.injectionCount,
                              invalidations: transport.invalidations, captureStarts: capture.starts,
                              captureStops: capture.stops,
                              captureStopsAtInvalidation: transport.captureStopsAtInvalidation,
                              silentA: transport.silentA, silentB: transport.silentB,
                              quiescentA: transport.quiescentA, quiescentB: transport.quiescentB,
                              observationsComplete: exercised,
                              voiceRouteA: transport.voiceRouteA, voiceRouteB: transport.voiceRouteB)
        return Self(matchedExpectation: matched, synthetic: true, scenario: scenario, duration: duration,
                    stable: stable, stopped: stopped, measurement: measurement.map(summarize), incident: incident,
                    cleanup: cleanup)
    }

    private static func matches(
        transport: MovieSoakTransport, stable: Bool, stopped: Bool, exercised: Bool, incident: String?
    ) -> Bool {
        let scenario = transport.scenario
        let duration = transport.duration
        switch scenario {
        case "movie-soak-stall": return !stable && stopped && exercised && incident == "stalled"
        case "movie-soak-stop": return !stable && stopped && exercised && incident == "cancelled"
        case "movie-soak-disconnect", "movie-soak-format":
            let expected = scenario == "movie-soak-disconnect" ? "deviceChanged" : "formatChanged"
            return !stable && stopped && exercised && incident == expected
                && transport.injectionCount == 1 && (transport.injectionTime ?? duration) < duration
                && transport.invalidations == 1 && transport.captureStopsAtInvalidation == 0
        default: return stable
        }
    }

    private static func summarize(_ value: MacAudioMeasurement) -> Measurement {
        Measurement(seconds: value.seconds, captureCallbacks: value.capture.callbacks,
                    captureFrames: value.capture.frames, captureSignalFrames: value.capture.signalFrames,
                    outputAFrames: value.outputA.renderedFrames, outputBFrames: value.outputB.renderedFrames,
                    outputAConsumed: value.outputA.consumedFrames, outputBConsumed: value.outputB.consumedFrames,
                    outputADucked: value.outputA.duckedFrames, outputBDucked: value.outputB.duckedFrames,
                    invalidBlocks: value.capture.invalidBlocks,
                    underflows: value.outputA.underflows + value.outputB.underflows
                        + value.outputA.voiceUnderflows + value.outputB.voiceUnderflows,
                    overflows: value.outputA.overflows + value.outputB.overflows
                        + value.outputA.voiceOverflows + value.outputB.voiceOverflows,
                    droppedFrames: value.outputA.droppedFrames + value.outputB.droppedFrames
                        + value.outputA.voiceDroppedFrames + value.outputB.voiceDroppedFrames,
                    discontinuities: value.outputA.discontinuities + value.outputB.discontinuities,
                    progressSkewSeconds: value.progressSkewSeconds)
    }
}
