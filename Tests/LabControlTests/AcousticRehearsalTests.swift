import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func t50AcousticRehearsalMeasuresProductionShift() throws {
    let rehearsal = try AcousticRehearsal.run()
    #expect(rehearsal.matchedExpectation)
    for report in [rehearsal.aToB, rehearsal.bToA] {
        #expect(report.provenance == "synthetic")
        #expect(report.calibrated)
        #expect(report.series == .pilot)
        #expect(report.attempts.count == 12)
        let estimates = try #require(report.estimates)
        #expect((140...250).contains(estimates.normalMedianMilliseconds))
        #expect((90...110).contains(estimates.shiftMilliseconds))
        #expect(estimates.p95Milliseconds == nil)
        for attempt in report.attempts {
            let source = try #require(attempt.sourceFrame)
            let expected = (1 + attempt.index * 3) * report.sampleRateHz
            #expect(abs(source - expected) < report.sampleRateHz / 10)
            if attempt.block == .muted {
                #expect(attempt.exclusion == "missingReturn")
                #expect(attempt.returnFrame == nil)
            } else {
                let received = try #require(attempt.returnFrame)
                let delay = Double(received - source) * 1_000 / Double(report.sampleRateHz)
                let range: ClosedRange<Double> = attempt.block == .normal ? 140...250 : 230...360
                #expect(range.contains(delay))
                #expect(attempt.exclusion == nil)
            }
        }
    }
}

@Test func t50AcousticRehearsalJSONIsSyntheticAndPrivate() throws {
    let data = try JSONEncoder().encode(AcousticRehearsal.run())
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(json["scenario"] as? String == "acoustic")
    #expect(json["synthetic"] as? Bool == true)
    #expect(json["h4"] as? String == "NOT_TESTED")
    #expect(json["latency"] as? String == "NOT_TESTED")
    for key in ["aToB", "bToA"] {
        let report = try #require(json[key] as? [String: Any])
        #expect(report["provenance"] as? String == "synthetic")
        #expect(report["samples"] == nil)
        #expect(report["recording"] == nil)
        #expect(report["channel"] == nil)
    }
}
