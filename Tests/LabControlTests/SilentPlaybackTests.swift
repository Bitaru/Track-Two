import ConversationCore
import Testing

private let silentSound = StagedPair.Input(frames: 4000, nonzeroSamples: 3000, rms: 0.1)
private let silentQuiet = StagedPair.Input(frames: 4000, nonzeroSamples: 0, rms: 0)
private let silentGap = StagedPair.Input(frames: 0, nonzeroSamples: 0, rms: 0)
private let silentProgress = SilentPlayback.Output(callbacks: 1, frames: 4000)
private let silentStall = SilentPlayback.Output(callbacks: 0, frames: 0)

private func silentWindow(
    _ stage: SilentPlayback.Stage, order: StagedOrder = .ab,
    seconds: Double = 0.25, aInput: StagedPair.Input = silentSound,
    bInput: StagedPair.Input? = silentSound,
    aOutput: SilentPlayback.Output? = nil,
    bOutput: SilentPlayback.Output? = nil
) -> SilentPlayback.Window {
    .init(
        stage: stage, seconds: seconds, aInput: aInput, bInput: stage == .anchor ? nil : bInput,
        aOutput: aOutput, bOutput: bOutput)
}

private func silentAdvance(
    _ playback: inout SilentPlayback, order: StagedOrder,
    stage: SilentPlayback.Stage, count: Int, seconds: Double = 0.25
) throws {
    let aActive = stage == .both || (stage == .first && order == .ab) || (stage == .second && order == .ba)
    let bActive = stage == .both || (stage == .first && order == .ba) || (stage == .second && order == .ab)
    for _ in 0..<count {
        try playback.observe(
            silentWindow(
                stage, order: order, seconds: seconds,
                aOutput: aActive ? silentProgress : nil,
                bOutput: bActive ? silentProgress : nil))
    }
}

private func silentReady(_ order: StagedOrder) throws -> SilentPlayback {
    var playback = SilentPlayback(order: order)
    try silentAdvance(&playback, order: order, stage: .anchor, count: 12)
    try silentAdvance(&playback, order: order, stage: .baseline, count: 41)
    return playback
}

@Test func silentBothOrdersSustainAndRejectTail() throws {
    for order in [StagedOrder.ab, .ba] {
        var playback = try silentReady(order)
        #expect(playback.stage == .first && playback.stageSeconds == 0)
        #expect(playback.wantsAOutput == (order == .ab) && playback.wantsBOutput == (order == .ba))
        try silentAdvance(&playback, order: order, stage: .first, count: 12)
        #expect(playback.wantsAOutput && playback.wantsBOutput)
        try silentAdvance(&playback, order: order, stage: .both, count: 40)
        #expect(playback.wantsAOutput == (order == .ba) && playback.wantsBOutput == (order == .ab))
        try silentAdvance(&playback, order: order, stage: .second, count: 12)
        #expect(!playback.wantsAOutput && !playback.wantsBOutput)
        try silentAdvance(&playback, order: order, stage: .recovery, count: 12)
        #expect(playback.stage == .recovery && playback.stageSeconds == 3 && playback.finding == .sustained)
        #expect(throws: SilentPlayback.Problem.invalidWindow) {
            try playback.observe(silentWindow(.recovery))
        }
    }
}

@Test func silentJitterAndStartupWindowAreExcluded() throws {
    var playback = SilentPlayback(order: .ba)
    try silentAdvance(&playback, order: .ba, stage: .anchor, count: 6, seconds: 0.5)
    try playback.observe(silentWindow(.baseline, seconds: 0.5))
    #expect(playback.stageSeconds == 0)
    for _ in 0..<13 {
        try silentAdvance(&playback, order: .ba, stage: .baseline, count: 1, seconds: 0.25)
        try silentAdvance(&playback, order: .ba, stage: .baseline, count: 1, seconds: 0.5)
    }
    #expect(playback.stage == .baseline && playback.stageSeconds == 9.75)
    try silentAdvance(&playback, order: .ba, stage: .baseline, count: 1)
    #expect(playback.stage == .first && playback.stageSeconds == 0)
}

@Test func silentOutputMustProgressImmediatelyAndContinuously() throws {
    for order in [StagedOrder.ab, .ba] {
        var first = try silentReady(order)
        let firstA = order == .ab
        try first.observe(
            silentWindow(
                .first, aOutput: firstA ? silentStall : nil,
                bOutput: firstA ? nil : silentStall))
        #expect(first.finding == (firstA ? .stalledAOutput : .stalledBOutput))
        #expect(first.stage == .first && first.stageSeconds == 0)
        #expect(throws: SilentPlayback.Problem.invalidWindow) {
            try first.observe(
                silentWindow(
                    .first, aOutput: firstA ? silentProgress : nil,
                    bOutput: firstA ? nil : silentProgress))
        }
        var both = try silentReady(order)
        try silentAdvance(&both, order: order, stage: .first, count: 12)
        try both.observe(
            silentWindow(
                .both, aOutput: silentProgress,
                bOutput: .init(callbacks: 1, frames: 0)))
        #expect(both.finding == .stalledBOutput && both.stage == .both)
        var second = try silentReady(order)
        try silentAdvance(&second, order: order, stage: .first, count: 12)
        try silentAdvance(&second, order: order, stage: .both, count: 40)
        try second.observe(
            silentWindow(
                .second, aOutput: firstA ? nil : silentStall,
                bOutput: firstA ? silentStall : nil))
        #expect(second.finding == (firstA ? .stalledBOutput : .stalledAOutput))
    }
}

@Test func silentDistinguishesInputDropsAndMissingFrames() throws {
    struct Failure {
        let aInput: StagedPair.Input
        let bInput: StagedPair.Input
        let expected: SilentPlayback.Finding
    }
    let failures: [Failure] = [
        .init(aInput: silentQuiet, bInput: silentSound, expected: .lostA),
        .init(aInput: silentSound, bInput: silentQuiet, expected: .lostB),
        .init(aInput: silentQuiet, bInput: silentQuiet, expected: .lostBoth),
        .init(aInput: silentGap, bInput: silentSound, expected: .missingAFrames),
        .init(aInput: silentSound, bInput: silentGap, expected: .missingBFrames),
        .init(aInput: silentGap, bInput: silentGap, expected: .missingBothFrames)
    ]
    for failure in failures {
        var playback = try silentReady(.ab)
        try silentAdvance(&playback, order: .ab, stage: .first, count: 4)
        try playback.observe(
            silentWindow(
                .first, aInput: failure.aInput, bInput: failure.bInput,
                aOutput: silentProgress))
        #expect(playback.finding == failure.expected && playback.stageSeconds == 1 && playback.stage == .first)
    }
    var recovery = try silentReady(.ab)
    try silentAdvance(&recovery, order: .ab, stage: .first, count: 12)
    try silentAdvance(&recovery, order: .ab, stage: .both, count: 40)
    try silentAdvance(&recovery, order: .ab, stage: .second, count: 12)
    try recovery.observe(silentWindow(.recovery, bInput: silentQuiet))
    #expect(recovery.finding == .lostB && recovery.stage == .recovery)
}

@Test func silentRejectsMalformedReplayWithoutAdvancing() throws {
    var playback = try silentReady(.ab)
    let invalidInputs: [StagedPair.Input] = [
        .init(frames: 1, nonzeroSamples: 1), .init(frames: 1, nonzeroSamples: 1, rms: .nan),
        .init(frames: 1, nonzeroSamples: 1, rms: .infinity),
        .init(frames: 1, nonzeroSamples: 1, rms: -1),
        .init(frames: 1, nonzeroSamples: 1, rms: 0),
        .init(frames: 1, nonzeroSamples: 0, rms: 0.1),
        .init(frames: 1, nonzeroSamples: 2, rms: 0.1)
    ]
    for input in invalidInputs {
        #expect(throws: SilentPlayback.Problem.invalidWindow) {
            try playback.observe(silentWindow(.first, aInput: input, aOutput: silentProgress))
        }
        #expect(throws: SilentPlayback.Problem.invalidWindow) {
            try playback.observe(silentWindow(.first, bInput: input, aOutput: silentProgress))
        }
    }
    for seconds in [0.249, 0.501, .nan, .infinity] {
        #expect(throws: SilentPlayback.Problem.invalidWindow) {
            try playback.observe(silentWindow(.first, seconds: seconds, aOutput: silentProgress))
        }
    }
    let malformed: [SilentPlayback.Window] = [
        silentWindow(.both, aOutput: silentProgress, bOutput: silentProgress),
        silentWindow(.first, bInput: nil, aOutput: silentProgress),
        silentWindow(.first, bOutput: silentProgress),
        silentWindow(.first, aOutput: silentProgress, bOutput: silentProgress),
        silentWindow(.first, aOutput: .init(callbacks: 0, frames: 1)),
        silentWindow(.first, aOutput: .init(callbacks: 2, frames: 1))
    ]
    for window in malformed {
        #expect(throws: SilentPlayback.Problem.invalidWindow) { try playback.observe(window) }
    }
    #expect(playback.stage == .first && playback.stageSeconds == 0 && playback.finding == nil)
    try silentAdvance(&playback, order: .ab, stage: .first, count: 1)
    #expect(playback.stageSeconds == 0.25)
}

@Test func silentAnchorRequiresThreeContinuousSeconds() throws {
    var playback = SilentPlayback(order: .ab)
    for _ in 0..<4 { try playback.observe(silentWindow(.anchor, aInput: silentQuiet)) }
    try silentAdvance(&playback, order: .ab, stage: .anchor, count: 8)
    #expect(playback.stage == .anchor)
    try silentAdvance(&playback, order: .ab, stage: .anchor, count: 4)
    #expect(playback.stage == .baseline)
}

@Test func silentStartupUsesFixedInputOrderAndExistingTimeouts() throws {
    for order in [StagedOrder.ab, .ba] {
        var anchor = SilentPlayback(order: order)
        for _ in 0..<20 { try anchor.observe(silentWindow(.anchor, aInput: silentQuiet)) }
        #expect(anchor.finding == .silentA && anchor.stage == .anchor)
        var baseline = SilentPlayback(order: order)
        try silentAdvance(&baseline, order: order, stage: .anchor, count: 12)
        for _ in 0..<8 { try baseline.observe(silentWindow(.baseline, bInput: silentQuiet)) }
        #expect(baseline.finding == .silentB && baseline.stage == .baseline)
    }
}
