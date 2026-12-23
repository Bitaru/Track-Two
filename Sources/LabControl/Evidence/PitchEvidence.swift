import ConversationCore

extension OutputMeasurement {
    func validateOutputStructure() throws {
        let pitch = mode == .pitchPairs
        let referenceCount = pitch ? min(phases.count, ToneCue.references.count) : 0
        let references = phases.prefix(referenceCount)
        let blind = phases.dropFirst(referenceCount)
        guard phases.count <= mode.roundCount + (pitch ? 2 : 0),
            phases.allSatisfy({ $0.timingAToB == nil && $0.timingBToA == nil }),
            !pitch || zip(references, ToneCue.references).allSatisfy({ $0.0.toneCue == $0.1 }),
            !pitch || phases.allSatisfy({ $0.toneCue != nil && $0.direction == $0.toneCue?.direction }),
            pitch || phases.allSatisfy({ $0.toneCue == nil }),
            pitch || rounds.allSatisfy({ $0.answer != .low && $0.answer != .high }),
            !pitch || rounds.allSatisfy({ $0.answer != .left && $0.answer != .right }),
            rounds.count <= blind.count, blind.count - rounds.count <= 1,
            zip(rounds, blind).allSatisfy({ $0.0.direction == $0.1.direction }),
            mode.acceptsPrefix(blind.map(\.direction)),
            !pitch || ToneCue.acceptsPrefix(blind.compactMap(\.toneCue)),
            issue != nil || (blind.count == mode.roundCount && rounds.count == mode.roundCount),
            issue != .responseTimeout || (rounds.count < mode.roundCount && blind.count == rounds.count + 1)
        else { throw RunContractError.invalidIdentity }
    }
}
