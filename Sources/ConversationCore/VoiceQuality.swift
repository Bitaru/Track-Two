/// Anonymous listener answers for one side-by-side conversation review.
public enum VoiceQuality {
    public enum Mode: String, Codable, Sendable { case anc, transparency, off, other }
    public enum Noise: String, Codable, Sendable { case quiet, moderate, loud }
    public enum SelfVoice: String, Codable, Sendable { case none, noticeable, distracting }
    public enum Finding: String, Codable, Sendable { case incomplete, concerns, clear }

    public struct Answers: Codable, Sendable {
        public let mode: Mode?
        public let heardInHeadphones: Bool?
        public let clearOneWay: Bool?
        public let clearTogether: Bool?
        public let couldInterrupt: Bool?
        public let fatigue: Bool?
        public let acceptsDelay: Bool?
        public let delayedSelfVoice: SelfVoice?
    }

    public struct Listener: Encodable, Sendable {
        public let answers: Answers?
        public let concerns: [String]
        public let missing: [String]
    }

    public struct Review: Encodable, Sendable {
        public let sideBySide: Bool?
        public let noise: Noise?
        public let listenerA: Listener
        public let listenerB: Listener
        public let complete: Bool
        public let finding: Finding
        public let bothAcceptDelay: Bool
        public let productDecisionRequired: Bool
    }

    public static func evaluate(
        sideBySide: Bool?, noise: Noise?, listenerA: Answers?, listenerB: Answers?
    ) -> Review {
        let first = evaluate(listenerA)
        let second = evaluate(listenerB)
        let complete = sideBySide == true && noise != nil && first.missing.isEmpty && second.missing.isEmpty
        let finding: Finding =
            !complete ? .incomplete : (first.concerns.isEmpty && second.concerns.isEmpty ? .clear : .concerns)
        return Review(
            sideBySide: sideBySide, noise: noise, listenerA: first, listenerB: second,
            complete: complete, finding: finding,
            bothAcceptDelay: complete && listenerA?.acceptsDelay == true && listenerB?.acceptsDelay == true,
            productDecisionRequired: listenerA?.delayedSelfVoice == .distracting
                || listenerB?.delayedSelfVoice == .distracting
        )
    }

    private static func evaluate(_ answers: Answers?) -> Listener {
        var concerns: [String] = []
        var missing: [String] = []
        if answers?.mode == nil { missing.append("mode") }
        assess(
            answers?.heardInHeadphones, adverse: false, name: "heardInHeadphones",
            concerns: &concerns, missing: &missing)
        assess(answers?.clearOneWay, adverse: false, name: "clearOneWay", concerns: &concerns, missing: &missing)
        assess(answers?.clearTogether, adverse: false, name: "clearTogether", concerns: &concerns, missing: &missing)
        assess(answers?.couldInterrupt, adverse: false, name: "couldInterrupt", concerns: &concerns, missing: &missing)
        assess(answers?.fatigue, adverse: true, name: "fatigue", concerns: &concerns, missing: &missing)
        assess(answers?.acceptsDelay, adverse: false, name: "acceptsDelay", concerns: &concerns, missing: &missing)
        if let voice = answers?.delayedSelfVoice {
            if voice != .none { concerns.append("delayedSelfVoice") }
        } else {
            missing.append("delayedSelfVoice")
        }
        return Listener(answers: answers, concerns: concerns, missing: missing)
    }

    private static func assess(
        _ value: Bool?, adverse: Bool, name: String, concerns: inout [String], missing: inout [String]
    ) {
        guard let value else {
            missing.append(name)
            return
        }
        if value == adverse { concerns.append(name) }
    }
}
