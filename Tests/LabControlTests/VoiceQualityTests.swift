import Foundation
import Testing

@testable import LabControl

private let qualityGood =
    #"{"mode":"anc","heardInHeadphones":true,"clearOneWay":true,"clearTogether":true,"#
    + #""couldInterrupt":true,"fatigue":false,"acceptsDelay":true,"delayedSelfVoice":"none"}"#

private func qualityDocument(
    method: String = "listenerAttestation", seating: String = "true", noise: String = #""quiet""#,
    first: String = qualityGood, second: String = qualityGood, extra: String = ""
) -> Data {
    let json =
        #"{"schemaVersion":1,"method":"\#(method)","sideBySide":\#(seating),"noise":\#(noise),"#
        + #""listenerA":\#(first),"listenerB":\#(second)\#(extra)}"#
    return Data(json.utf8)
}

@Test func t50QualityClearAndProvenance() throws {
    let report = try VoiceQualityDiagnostic.analyze(qualityDocument())
    #expect(report.complete && report.finding == .clear && report.bothAcceptDelay)
    #expect(!report.synthetic && !report.productDecisionRequired)
    #expect(report.voiceQuality == .notTested && report.conversationGate == .notTested)
    let synthetic = try VoiceQualityDiagnostic.analyze(qualityDocument(method: "syntheticAnswers"))
    #expect(synthetic.synthetic && synthetic.complete)
    #expect(synthetic.voiceQuality == .notTested && synthetic.conversationGate == .notTested)
}

@Test func t50QualityNoticeableDelayedSelfVoiceIsAConcern() throws {
    let noticeable = qualityGood.replacingOccurrences(
        of: #""delayedSelfVoice":"none""#, with: #""delayedSelfVoice":"noticeable""#)
    let report = try VoiceQualityDiagnostic.analyze(qualityDocument(first: noticeable))
    #expect(report.complete && report.finding == .concerns)
    #expect(report.listenerA.concerns == ["delayedSelfVoice"])
    #expect(report.listenerA.missing.isEmpty && report.listenerB.concerns.isEmpty)
    #expect(report.bothAcceptDelay && !report.productDecisionRequired)
}

@Test func t50QualityListenerBConcernsRemainSeparate() throws {
    let adverse =
        #"{"mode":"transparency","heardInHeadphones":false,"clearOneWay":false,"clearTogether":false,"#
        + #""couldInterrupt":false,"fatigue":true,"acceptsDelay":false,"delayedSelfVoice":"distracting"}"#
    let report = try VoiceQualityDiagnostic.analyze(qualityDocument(second: adverse))
    #expect(report.complete && report.finding == .concerns)
    #expect(report.listenerA.concerns.isEmpty)
    #expect(
        report.listenerB.concerns == [
            "heardInHeadphones", "clearOneWay", "clearTogether", "couldInterrupt",
            "fatigue", "acceptsDelay", "delayedSelfVoice"
        ])
    #expect(!report.bothAcceptDelay && report.productDecisionRequired)
    let noticeable = adverse.replacingOccurrences(of: "distracting", with: "noticeable")
    #expect(try !VoiceQualityDiagnostic.analyze(qualityDocument(second: noticeable)).productDecisionRequired)
    let accepted = adverse.replacingOccurrences(of: #""acceptsDelay":false"#, with: #""acceptsDelay":true"#)
    let acceptedReport = try VoiceQualityDiagnostic.analyze(qualityDocument(second: accepted))
    #expect(acceptedReport.finding == .concerns && acceptedReport.bothAcceptDelay)
}

@Test func t50QualityIncompleteRetainsConcerns() throws {
    let partial = #"{"mode":"other","fatigue":true,"acceptsDelay":null,"delayedSelfVoice":"distracting"}"#
    let report = try VoiceQualityDiagnostic.analyze(qualityDocument(second: partial))
    #expect(!report.complete && report.finding == .incomplete && !report.bothAcceptDelay)
    #expect(report.listenerB.concerns == ["fatigue", "delayedSelfVoice"])
    #expect(report.listenerB.missing.contains("acceptsDelay"))
    #expect(report.listenerB.missing.contains("heardInHeadphones"))
    #expect(report.productDecisionRequired)
    let absent = try VoiceQualityDiagnostic.analyze(qualityDocument(first: "null", second: "{}"))
    #expect(!absent.complete && absent.listenerA.missing.count == 8 && absent.listenerB.missing.count == 8)
    #expect(!absent.bothAcceptDelay)
}

@Test func t50QualityContextMustBeKnownAndSideBySide() throws {
    for seating in ["false", "null"] {
        let report = try VoiceQualityDiagnostic.analyze(qualityDocument(seating: seating))
        #expect(!report.complete && report.finding == .incomplete && !report.bothAcceptDelay)
    }
    let unknown = try VoiceQualityDiagnostic.analyze(qualityDocument(noise: "null"))
    #expect(!unknown.complete && !unknown.bothAcceptDelay)
    for noise in [#""quiet""#, #""moderate""#, #""loud""#] {
        #expect(try VoiceQualityDiagnostic.analyze(qualityDocument(noise: noise)).complete)
    }
}

@Test func t50QualityRejectsMalformedInputs() {
    let invalid: [Data] = [
        qualityDocument(method: "transport"), qualityDocument(noise: #""unknown""#),
        qualityDocument(seating: "1"), qualityDocument(first: "[]"),
        qualityDocument(first: qualityGood.replacingOccurrences(of: #""anc""#, with: #""unknown""#)),
        qualityDocument(second: qualityGood.replacingOccurrences(of: #""none""#, with: #""unknown""#)),
        qualityDocument(second: qualityGood.replacingOccurrences(of: #""fatigue":false"#, with: #""fatigue":"false""#)),
        Data(#"{"schemaVersion":2,"method":"listenerAttestation"}"#.utf8),
        Data(#"{"schemaVersion":1,"method":null}"#.utf8), Data("[]".utf8),
        Data(repeating: 32, count: 262_145)
    ]
    for data in invalid {
        #expect(throws: VoiceQualityDiagnostic.Problem.self) { try VoiceQualityDiagnostic.analyze(data) }
    }
}

@Test func t50QualityRedactsUnrelatedFields() throws {
    let extra = #", "name":"private-name", "transport":{"acceptsDelay":true}, "path":"private-path""#
    let listener = qualityGood.replacingOccurrences(of: "}", with: #", "name":"private-listener"}"#)
    let input = qualityDocument(first: listener, extra: extra)
    let report = try VoiceQualityDiagnostic.analyze(input)
    let data = try JSONEncoder().encode(report)
    let encoded = try #require(String(data: data, encoding: .utf8))
    #expect(!encoded.contains("private-name") && !encoded.contains("private-path"))
    #expect(!encoded.contains("private-listener") && !encoded.contains("transport"))
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["h4"] as? String == "NOT_TESTED")
    #expect(object["conversationGate"] == nil)
    let missingInput = qualityDocument(second: "{}", extra: #", "transport":{"acceptsDelay":true}"#)
    let missing = try VoiceQualityDiagnostic.analyze(missingInput)
    #expect(!missing.complete && !missing.bothAcceptDelay)
}

@Test func t50QualitySyntheticRehearsal() throws {
    let rehearsal = try VoiceQualityDiagnostic.rehearse()
    #expect(rehearsal.matchedExpectation && rehearsal.synthetic && rehearsal.scenario == "voice-quality")
    #expect(rehearsal.voiceQuality == .notTested && rehearsal.conversationGate == .notTested)
    #expect(rehearsal.cases.map(\.finding) == [.clear, .concerns, .incomplete])
    #expect(rehearsal.cases.allSatisfy { $0.synthetic })
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let data = try encoder.encode(rehearsal)
    #expect(try data == encoder.encode(VoiceQualityDiagnostic.rehearse()))
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["h4"] as? String == "NOT_TESTED")
    #expect(object["conversationGate"] == nil)
    let cases = try #require(object["cases"] as? [[String: Any]])
    #expect(cases.allSatisfy { $0["h4"] as? String == "NOT_TESTED" && $0["conversationGate"] == nil })
}
