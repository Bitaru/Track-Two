import ConversationCore

/// Owns the two cross-routes. Selection changes only lanes whose state changes.
final class VoicePatch {
    let aToB: VoiceLane
    let bToA: VoiceLane
    private var direction: VoiceDirection = .silent
    private var invalidated = false
    enum SelectionError: Error { case invalidSelection }

    init(routes: SilentRoutes.Snapshot, limitSeconds: Double) throws {
        aToB = try VoiceLane(inputRate: routes.aInput.rate, outputRate: routes.bOutput.rate, limitSeconds: limitSeconds)
        bToA = try VoiceLane(inputRate: routes.bInput.rate, outputRate: routes.aOutput.rate, limitSeconds: limitSeconds)
    }

    func select(_ direction: VoiceDirection) {
        guard !invalidated else { return }
        if self.direction.sendsA != direction.sendsA { aToB.enable(direction.sendsA) }
        if self.direction.sendsB != direction.sendsB { bToA.enable(direction.sendsB) }
        self.direction = direction
    }

    func selectShifted(_ direction: VoiceDirection) throws -> Int {
        guard !invalidated, self.direction == .silent else { throw SelectionError.invalidSelection }
        let lane: VoiceLane
        switch direction {
        case .aToB: lane = aToB
        case .bToA: lane = bToA
        default: throw SelectionError.invalidSelection
        }
        let frames = lane.enableShifted()
        guard frames > 0 else { throw SelectionError.invalidSelection }
        self.direction = direction
        return frames
    }

    func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        aToB.invalidate()
        bToA.invalidate()
    }

    func input(sourceA: Bool) -> VoiceLane { sourceA ? aToB : bToA }
    func output(destinationA: Bool) -> VoiceLane { destinationA ? bToA : aToB }
}
