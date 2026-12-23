import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func t60MovieSoakRunsBothModesAndDetectsLateFaults() throws {
    for scenario in ["movie-soak", "movie-soak-conversation", "movie-soak-stall", "movie-soak-stop"] {
        let report = try MovieSoakSimulation.run(scenario: scenario, duration: 30)
        #expect(report.synthetic && report.matchedExpectation && report.stopped)
        switch scenario {
        case "movie-soak-stall":
            #expect(!report.stable && report.incident == "stalled" && report.measurement == nil)
        case "movie-soak-stop":
            #expect(!report.stable && report.incident == "cancelled" && report.measurement == nil)
        default:
            let measurement = try #require(report.measurement)
            #expect(report.stable && report.incident == nil)
            #expect(measurement.captureSignalFrames > 0 && measurement.outputAConsumed > 0)
            #expect(measurement.outputBConsumed > 0 && measurement.progressSkewSeconds <= 0.08)
            if scenario == "movie-soak-conversation" {
                #expect(measurement.outputADucked > 0 && measurement.outputBDucked > 0)
            }
        }
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any]
        #expect(json?["synthetic"] as? Bool == true)
        #expect(json?["scenario"] as? String == scenario)
    }
}

@Test func t60MovieSoakFaultsUnwindAndRestart() throws {
    let duration = 30.0
    for (scenario, incident) in [("movie-soak-disconnect", "deviceChanged"),
                                 ("movie-soak-format", "formatChanged")] {
        let report = try MovieSoakSimulation.run(scenario: scenario, duration: duration)
        let cleanup = report.cleanup
        let injectionTime = try #require(cleanup.injectionTime)
        #expect(report.synthetic && report.matchedExpectation && !report.stable && report.stopped)
        #expect(report.incident == incident && report.measurement == nil)
        #expect(injectionTime >= duration - 1.5 && injectionTime < duration)
        #expect(cleanup.injectionCount == 1 && cleanup.invalidations == 1)
        #expect(cleanup.captureStarts == 1 && cleanup.captureStops == 1)
        #expect(cleanup.captureStopsAtInvalidation == 0 && cleanup.observationsComplete)
        #expect(cleanup.voiceRouteA && cleanup.voiceRouteB)
        #expect(cleanup.silentA && cleanup.silentB && cleanup.quiescentA && cleanup.quiescentB)
        let restart = try MovieSoakSimulation.run(scenario: "movie-soak-conversation", duration: 30)
        #expect(restart.matchedExpectation && restart.stable && restart.incident == nil)
        #expect(restart.cleanup.captureStarts == 1 && restart.cleanup.captureStops == 1)
    }
}

@Test func t60MovieSoakLongDurationFaultSchedule() throws {
    for duration in [300.0, 1800.0] {
        for scenario in ["movie-soak", "movie-soak-conversation", "movie-soak-stall", "movie-soak-stop",
                         "movie-soak-disconnect", "movie-soak-format"] {
            _ = try MovieSoakSimulation.requestedDuration(scenario: scenario, duration: duration)
        }
        for scenario in ["movie-soak-disconnect", "movie-soak-format"] {
            let transport = MovieSoakTransport(capture: MovieSoakCapture(), scenario: scenario, duration: duration)
            let other = scenario == "movie-soak-disconnect" ? "movie-soak-format" : "movie-soak-disconnect"
            #expect(!transport.faultDue(for: scenario, at: duration - 1.52))
            #expect(transport.faultDue(for: scenario, at: duration - 1.5))
            #expect(transport.faultDue(for: scenario, at: duration - 0.02))
            #expect(!transport.faultDue(for: scenario, at: duration))
            #expect(!transport.faultDue(for: other, at: duration - 1.5))
            transport.tick = Int(duration * 50) - 75
            if scenario == "movie-soak-disconnect" {
                try transport.checkCapture()
                #expect(throws: (any Error).self) { try transport.poll() }
            } else {
                try transport.poll()
                #expect(throws: (any Error).self) { try transport.checkCapture() }
            }
            #expect(transport.injectionCount == 1 && transport.injectionTime == duration - 1.5)
        }
    }
}

#if TRACK_TWO_BETA
@Test func t62MovieSoakAcceptsMovieAndSchedulesLateFaults() throws {
    let duration = ListeningDuration.movie.rawValue
    for scenario in ["movie-soak", "movie-soak-conversation", "movie-soak-stall", "movie-soak-stop",
                     "movie-soak-disconnect", "movie-soak-format"] {
        #expect(try MovieSoakSimulation.requestedDuration(scenario: scenario, duration: duration) == .movie)
    }
    for scenario in ["movie-soak-disconnect", "movie-soak-format"] {
        let transport = MovieSoakTransport(capture: MovieSoakCapture(), scenario: scenario, duration: duration)
        #expect(!transport.faultDue(for: scenario, at: duration - 1.52))
        #expect(transport.faultDue(for: scenario, at: duration - 1.5))
        #expect(transport.faultDue(for: scenario, at: duration - 0.02))
        #expect(!transport.faultDue(for: scenario, at: duration))
    }
    #expect(throws: (any Error).self) {
        try MovieSoakSimulation.requestedDuration(scenario: "movie-soak", duration: duration + 1)
    }
}
#endif

@Test func t60MovieSoakRejectsInvalidInputs() {
    for duration in [0.0, 29, 31, 301, 1801, Double.nan, Double.infinity] {
        #expect(throws: (any Error).self) {
            try MovieSoakSimulation.run(scenario: "movie-soak", duration: duration)
        }
    }
    for scenario in ["movie-soak-disconnect", "movie-soak-format", "movie-soak-unknown"] {
        #expect(throws: (any Error).self) {
            try MovieSoakSimulation.run(scenario: scenario, duration: scenario == "movie-soak-unknown" ? 30 : 31)
        }
    }
}
