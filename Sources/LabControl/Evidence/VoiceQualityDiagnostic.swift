import ConversationCore
import Foundation

private enum QualityReportKeys: String, CodingKey {
    case method, synthetic, sideBySide, noise, listenerA, listenerB, complete, finding
    case bothAcceptDelay, productDecisionRequired, voiceQuality
    case conversationGate = "h4"
}

private enum QualityRehearsalKeys: String, CodingKey {
    case scenario, synthetic, matchedExpectation, cases, voiceQuality
    case conversationGate = "h4"
}

public enum VoiceQualityDiagnostic {
    public enum Problem: Error { case invalidInput }
    public enum Method: String, Decodable, Encodable, Sendable { case listenerAttestation, syntheticAnswers }

    private struct Input: Decodable {
        let schemaVersion: Int
        let method: Method
        let sideBySide: Bool?
        let noise: VoiceQuality.Noise?
        let listenerA: VoiceQuality.Answers?
        let listenerB: VoiceQuality.Answers?
    }

    public struct Report: Encodable, Sendable {
        public let method: Method
        public let synthetic: Bool
        public let sideBySide: Bool?
        public let noise: VoiceQuality.Noise?
        public let listenerA: VoiceQuality.Listener
        public let listenerB: VoiceQuality.Listener
        public let complete: Bool
        public let finding: VoiceQuality.Finding
        public let bothAcceptDelay: Bool
        public let productDecisionRequired: Bool
        public let voiceQuality: GateStatus = .notTested
        public let conversationGate: GateStatus = .notTested

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: QualityReportKeys.self)
            try container.encode(method, forKey: .method)
            try container.encode(synthetic, forKey: .synthetic)
            try container.encode(sideBySide, forKey: .sideBySide)
            try container.encode(noise, forKey: .noise)
            try container.encode(listenerA, forKey: .listenerA)
            try container.encode(listenerB, forKey: .listenerB)
            try container.encode(complete, forKey: .complete)
            try container.encode(finding, forKey: .finding)
            try container.encode(bothAcceptDelay, forKey: .bothAcceptDelay)
            try container.encode(productDecisionRequired, forKey: .productDecisionRequired)
            try container.encode(voiceQuality, forKey: .voiceQuality)
            try container.encode(conversationGate, forKey: .conversationGate)
        }
    }

    public struct Rehearsal: Encodable, Sendable {
        public let scenario: String = "voice-quality"
        public let synthetic: Bool = true
        public let matchedExpectation: Bool
        public let cases: [Report]
        public let voiceQuality: GateStatus = .notTested
        public let conversationGate: GateStatus = .notTested

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: QualityRehearsalKeys.self)
            try container.encode(scenario, forKey: .scenario)
            try container.encode(synthetic, forKey: .synthetic)
            try container.encode(matchedExpectation, forKey: .matchedExpectation)
            try container.encode(cases, forKey: .cases)
            try container.encode(voiceQuality, forKey: .voiceQuality)
            try container.encode(conversationGate, forKey: .conversationGate)
        }
    }

    public static func analyze(_ data: Data) throws -> Report {
        guard data.count <= 262_144,
            let input = try? JSONDecoder().decode(Input.self, from: data), input.schemaVersion == 1
        else { throw Problem.invalidInput }
        let review = VoiceQuality.evaluate(
            sideBySide: input.sideBySide, noise: input.noise,
            listenerA: input.listenerA, listenerB: input.listenerB
        )
        return Report(
            method: input.method, synthetic: input.method == .syntheticAnswers,
            sideBySide: review.sideBySide, noise: review.noise,
            listenerA: review.listenerA, listenerB: review.listenerB, complete: review.complete,
            finding: review.finding, bothAcceptDelay: review.bothAcceptDelay,
            productDecisionRequired: review.productDecisionRequired
        )
    }

    public static func rehearse() throws -> Rehearsal {
        let good =
            #"{"mode":"anc","heardInHeadphones":true,"clearOneWay":true,"clearTogether":true,"#
            + #""couldInterrupt":true,"fatigue":false,"acceptsDelay":true,"delayedSelfVoice":"none"}"#
        let adverse =
            #"{"mode":"off","heardInHeadphones":false,"clearOneWay":true,"clearTogether":false,"#
            + #""couldInterrupt":true,"fatigue":false,"acceptsDelay":false,"delayedSelfVoice":"distracting"}"#
        let absent = #"{"mode":"other","fatigue":true}"#
        let cases = try [good, adverse, absent].map { answer in
            let json =
                #"{"schemaVersion":1,"method":"syntheticAnswers","sideBySide":true,"noise":"quiet","#
                + #""listenerA":\#(good),"listenerB":\#(answer)}"#
            return try analyze(Data(json.utf8))
        }
        let matched =
            cases[0].finding == .clear && cases[0].bothAcceptDelay && cases[1].finding == .concerns
            && cases[1].listenerA.concerns.isEmpty && cases[1].listenerB.concerns.contains("heardInHeadphones")
            && cases[1].productDecisionRequired && !cases[1].bothAcceptDelay && cases[2].finding == .incomplete
            && cases[2].listenerB.concerns.contains("fatigue") && cases[2].listenerB.missing.contains("acceptsDelay")
            && !cases[2].bothAcceptDelay
        return Rehearsal(matchedExpectation: matched, cases: cases)
    }
}
