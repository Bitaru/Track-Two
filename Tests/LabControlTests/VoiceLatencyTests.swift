import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func latencyData(
    _ forward: [[String: Any]], _ reverse: [[String: Any]],
    method: String = "sharedClockAcoustic", rate: Int = 48_000
) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
        "schemaVersion": 1, "method": method, "sampleRateHz": rate,
        "aToB": forward, "bToA": reverse, "privateNote": "secret name /private/path"
    ])
}

private func latencyRows(_ count: Int, delay: Int64) -> [[String: Any]] {
    (0..<count).map { index in
        let source = Int64(index) * 100_000
        return ["sourceFrame": source, "receivedFrame": source + delay]
    }
}

@Test func t50LatencyCountsRanksAndIndependentTails() throws {
    var forward = latencyRows(30, delay: 4_800)
    forward[28]["receivedFrame"] = Int64(28 * 100_000 + 9_600)
    forward[29]["receivedFrame"] = Int64(29 * 100_000 + 20_000)
    var reverse = latencyRows(30, delay: 4_800)
    reverse[28]["receivedFrame"] = Int64(28 * 100_000 + 14_400)
    reverse[29]["receivedFrame"] = Int64(29 * 100_000 + 20_000)
    let report = try VoiceLatencyDiagnostic.analyze(latencyData(forward, reverse))
    #expect(report.complete && report.aToB.validCount == 30 && report.bToA.validCount == 30)
    #expect(report.aToB.p95Milliseconds == 200 && report.bToA.p95Milliseconds == 300)
    #expect(report.aToB.decision == "listenerAcceptanceRequired")
    #expect(report.bToA.decision == "productDecisionRequired")
    let incomplete = try VoiceLatencyDiagnostic.analyze(latencyData(Array(forward.prefix(29)), reverse))
    #expect(!incomplete.complete && incomplete.aToB.p95Milliseconds == nil)
    #expect(incomplete.aToB.decision == "insufficient" && incomplete.bToA.validCount == 30)
    var forty = latencyRows(40, delay: 4_800)
    forty[37]["receivedFrame"] = Int64(37 * 100_000 + 7_200)
    forty[38]["receivedFrame"] = Int64(38 * 100_000 + 9_600)
    forty[39]["receivedFrame"] = Int64(39 * 100_000 + 14_400)
    let fortyReport = try VoiceLatencyDiagnostic.analyze(latencyData(forty, forty))
    #expect(fortyReport.aToB.p95Milliseconds == 150)
}

@Test func t50LatencyThresholdEdgesAndLargePositions() throws {
    for (delay, decision) in [
        (7_200, "preferred"), (7_201, "listenerAcceptanceRequired"),
        (9_600, "listenerAcceptanceRequired"), (9_601, "productDecisionRequired"),
        (14_400, "productDecisionRequired"), (14_401, "rejectNaturalConversation")
    ] {
        let rows = latencyRows(30, delay: Int64(delay))
        let report = try VoiceLatencyDiagnostic.analyze(latencyData(rows, rows))
        #expect(report.aToB.decision == decision)
    }
    let base = Int64.max - 4_000_000
    let rows = (0..<30).map { index -> [String: Any] in
        let source = base + Int64(index * 100_000)
        return ["sourceFrame": source, "receivedFrame": source + 7_200]
    }
    let report = try VoiceLatencyDiagnostic.analyze(latencyData(rows, rows))
    #expect(report.aToB.p95Milliseconds == 150 && report.complete)
}

@Test func t50LatencyReportsNonDefaultRateAndOneSampleDifference() throws {
    let atThreshold = latencyRows(30, delay: 6_615)
    let aboveThreshold = latencyRows(30, delay: 6_616)
    let report = try VoiceLatencyDiagnostic.analyze(latencyData(atThreshold, aboveThreshold, rate: 44_100))
    let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
    #expect(object["sampleRateHz"] as? Int == 44_100)
    #expect(object["h4"] as? String == "NOT_TESTED")
    #expect(report.aToB.p95Milliseconds == 150 && report.aToB.decision == "preferred")
    #expect(report.bToA.p95Milliseconds == 6_616_000.0 / 44_100)
    #expect(report.bToA.decision == "listenerAcceptanceRequired")
}

@Test func t50LatencyExclusionsAndUnorderedRows() throws {
    var rows = latencyRows(30, delay: 100)
    rows.reverse()
    rows += [
        ["sourceFrame": 4_000_000, "exclusion": "clipped"],
        ["exclusion": "ambiguous"], ["exclusion": "directSound"], [:],
        ["sourceFrame": 4_100_000, "receivedFrame": 4_099_999],
        ["sourceFrame": -1, "receivedFrame": 1],
        ["sourceFrame": -2, "receivedFrame": -1],
        ["sourceFrame": 4_200_000, "receivedFrame": 4_200_100],
        ["sourceFrame": 4_200_000, "receivedFrame": 4_200_200],
        ["sourceFrame": 4_300_000, "receivedFrame": 4_300_100],
        ["sourceFrame": 4_299_000, "receivedFrame": 4_300_100]
    ]
    let result = try VoiceLatencyDiagnostic.analyze(latencyData(rows, rows)).aToB
    #expect(result.validCount == 30 && result.excludedCount == 11)
    #expect(
        result.exclusions == [
            "clipped": 1, "ambiguous": 1, "directSound": 1, "missing": 1,
            "noncausal": 3, "repeated": 4
        ])
}

@Test func t50LatencyMalformedAndPrivacy() throws {
    for method in ["callback", "softwareLoop", "other"] {
        #expect(throws: VoiceLatencyDiagnostic.Problem.self) {
            try VoiceLatencyDiagnostic.analyze(latencyData([], [], method: method))
        }
    }
    #expect(throws: VoiceLatencyDiagnostic.Problem.self) {
        try VoiceLatencyDiagnostic.analyze(latencyData([["exclusion": "private text"]], []))
    }
    #expect(throws: VoiceLatencyDiagnostic.Problem.self) {
        try VoiceLatencyDiagnostic.analyze(latencyData([], [], rate: 7_999))
    }
    #expect(throws: VoiceLatencyDiagnostic.Problem.self) {
        try VoiceLatencyDiagnostic.analyze(latencyData([["sourceFrame": 1.5, "receivedFrame": 10]], []))
    }
    #expect(throws: VoiceLatencyDiagnostic.Problem.self) {
        try VoiceLatencyDiagnostic.analyze(Data(repeating: 32, count: 262_145))
    }
    let rows = latencyRows(30, delay: 7_200)
    let report = try VoiceLatencyDiagnostic.analyze(latencyData(rows, rows, method: "syntheticMarkers"))
    let text = String(data: try JSONEncoder().encode(report), encoding: .utf8) ?? ""
    #expect(report.synthetic && !text.contains("secret") && !text.contains("sourceFrame"))
    #expect(text.contains("NOT_TESTED"))
}

@Test func t50LatencyRehearsalUsesActualTwoWayOutput() throws {
    let result = try VoiceLatencyDiagnostic.rehearse()
    #expect(result.matchedExpectation && result.synthetic && result.scenario == "voice-latency")
    #expect(result.method == .softwareLoop && result.sampleRateHz == 24_000)
    #expect(result.aToB.validCount == 32 && result.bToA.validCount == 32)
    #expect(result.aToB.decision == "softwareOnly" && result.bToA.decision == "softwareOnly")
    let data = try JSONEncoder().encode(result)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["sampleRateHz"] as? Int == 24_000 && object["h4"] as? String == "NOT_TESTED")
    let text = String(data: data, encoding: .utf8) ?? ""
    #expect(text.contains("NOT_TESTED") && !text.contains("sourceFrame"))
}
