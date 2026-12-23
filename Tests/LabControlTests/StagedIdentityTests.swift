import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func identityInput(_ level: Double) -> StagedPair.Input {
    .init(frames: 4000, nonzeroSamples: level == 0 ? 0 : 4000, rms: level)
}

private func identityPair() throws -> StagedPair {
    var pair = StagedPair(identity: .paced)
    let input = identityInput(0.1)
    for _ in 0..<12 { try pair.observe(.init(seconds: 0.25, first: input, second: nil)) }
    try pair.observe(.init(seconds: 0.25, first: input, second: input))
    return pair
}

private func identityRun(_ levels: (String) -> (Double, Double), step: Double = 0.25) throws -> StagedPair {
    var pair = try identityPair()
    while pair.finding == nil {
        let cue = StagedIdentity.cue(at: pair.sustainedSeconds)!
        let (first, second) = levels(cue)
        try pair.observe(.init(seconds: step, first: identityInput(first), second: identityInput(second)))
    }
    return pair
}

private func distinctLevels(_ cue: String) -> (Double, Double) {
    switch cue {
    case "a": return (0.1, 0.01)
    case "b": return (0.01, 0.1)
    case "both": return (0.1, 0.1)
    default: return (0.001, 0.001)
    }
}

@Test func stagedIdentityCuesHaveExactBoundaries() {
    #expect(StagedIdentity.cue(at: -0.01) == nil)
    for (start, end, cue) in [
        (0.0, 2.0, "quiet"), (2, 7, "a"), (7, 9, "pause-b"), (9, 14, "b"),
        (14, 16, "pause-both"), (16, 21, "both"), (21, 23, "pause-b"),
        (23, 28, "b"), (28, 30, "pause-a"), (30, 35, "a"),
    ] {
        #expect(StagedIdentity.cue(at: start) == cue)
        #expect(StagedIdentity.cue(at: end.nextDown) == cue)
    }
    #expect(StagedIdentity.cue(at: 35) == nil)
    #expect(StagedIdentity.cue(at: .nan) == nil)
}

@Test func stagedIdentitySeparatesBothPassesWithJitter() throws {
    for step in [0.25, 0.3, 0.5] {
        let pair = try identityRun(distinctLevels, step: step)
        let identity = try #require(pair.identity)
        #expect(identity.finding == .separated)
        #expect(identity.segments.map(\.cue) == ["quiet", "a", "b", "both", "b", "a"])
        #expect(identity.segments.allSatisfy { $0.duration >= 1 })
        #expect(identity.segments[0].start >= 0.5)
        #expect(pair.finding == .sustained)
    }
}

@Test func stagedIdentityHandoffsExcludeLateSpeechButNotSpeechInTheNextTurn() throws {
    let pair = try identityRun { cue in
        cue.hasPrefix("pause-") ? (0.9, 0.9) : distinctLevels(cue)
    }
    let identity = try #require(pair.identity)
    #expect(identity.finding == .separated)
    #expect(identity.segments.map(\.start) == [0.5, 2.5, 9.5, 16.5, 23.5, 30.5])
    #expect(identity.segments.map(\.duration) == [1.5, 4.5, 4.5, 4.5, 4.5, 4.5])
    var late = try identityPair()
    while late.finding == nil {
        let time = late.sustainedSeconds
        let cue = try #require(StagedIdentity.cue(at: time))
        let (firstLevel, secondLevel) = (23..<25).contains(time) ? (0.2, 0.1) : distinctLevels(cue)
        try late.observe(.init(seconds: 0.25, first: identityInput(firstLevel), second: identityInput(secondLevel)))
    }
    #expect(late.identity?.finding == .inconclusive)
}

@Test func stagedIdentityReplaysTheOriginalContinuousTurns() throws {
    var pair = StagedPair(identity: .original)
    let signal = identityInput(0.1)
    for _ in 0..<12 { try pair.observe(.init(seconds: 0.25, first: signal, second: nil)) }
    try pair.observe(.init(seconds: 0.25, first: signal, second: signal))
    for (cue, windows) in [("quiet", 8), ("a", 12), ("b", 12), ("both", 8), ("b", 12), ("a", 12)] {
        let (firstLevel, secondLevel) = distinctLevels(cue)
        for _ in 0..<windows {
            try pair.observe(.init(seconds: 0.25, first: identityInput(firstLevel), second: identityInput(secondLevel)))
        }
    }
    #expect(pair.finding == .sustained)
    #expect(pair.identity?.finding == .separated)
    #expect(pair.identity?.segments.map(\.start) == [0.5, 2.5, 5.5, 8.5, 10.5, 13.5])
}

@Test func stagedIdentityWeightsEnergyByEachInputFrameCount() throws {
    var pair = try identityPair()
    for _ in 0..<2 {
        try pair.observe(.init(seconds: 0.25, first: identityInput(0.1), second: identityInput(0.1)))
    }
    try pair.observe(
        .init(
            seconds: 0.25, first: .init(frames: 1, nonzeroSamples: 1, rms: 0.1),
            second: .init(frames: 3, nonzeroSamples: 3, rms: 0.2)))
    try pair.observe(
        .init(
            seconds: 0.25, first: .init(frames: 3, nonzeroSamples: 3, rms: 0.3),
            second: .init(frames: 1, nonzeroSamples: 1, rms: 0.4)))
    let segment = try #require(pair.identity?.segments.first)
    #expect(abs(segment.firstRMS - sqrt(0.07)) < 1e-12)
    #expect(abs(segment.secondRMS - sqrt(0.07)) < 1e-12)
}

@Test func stagedIdentityUsesObservedCueBoundaryForReactionMargin() throws {
    let pair = try identityRun(distinctLevels, step: 0.3)
    let segments = try #require(pair.identity?.segments)
    #expect(segments.count == 6)
    #expect(segments[1].start >= 2.6 - 1e-9)
    #expect(segments[1].start < 3)
    #expect(segments[0].start + segments[0].duration <= 2.1 + 1e-9)
}

@Test func stagedIdentityRejectsAmbiguousMirroredSwappedAndSilentEvidence() throws {
    let patterns: [(String) -> (Double, Double)] = [
        { _ in (0.1, 0.1) },
        { cue in
            let (first, second) = distinctLevels(cue)
            return (second, first)
        },
        { cue in cue == "both" ? (0.1, 0.001) : distinctLevels(cue) },
    ]
    for pattern in patterns {
        let pair = try identityRun(pattern)
        #expect(pair.identity?.finding == .inconclusive)
        let measurement = StagedCapture.Measurement(
            synthetic: false, windows: [], finding: .sustained,
            sustainedSeconds: pair.sustainedSeconds, recovered: true, identity: pair.identity)
        #expect(measurement.outcome == .pending)
    }
}

@Test func stagedIdentityEarlyStopAndInvalidLevels() throws {
    var pair = try identityPair()
    #expect(pair.firstJoint)
    #expect(pair.identity?.finding == .incomplete)
    let invalid = [
        StagedPair.Input(frames: 1, nonzeroSamples: 1),
        .init(frames: 1, nonzeroSamples: 1, rms: 0),
        .init(frames: 1, nonzeroSamples: 0, rms: 0.1),
        .init(frames: 1, nonzeroSamples: 1, rms: .infinity),
        .init(frames: 1, nonzeroSamples: 1, rms: -1),
    ]
    for input in invalid {
        #expect(throws: StagedPair.Problem.invalidWindow) {
            try pair.observe(.init(seconds: 0.25, first: input, second: identityInput(0.1)))
        }
    }
    var dropped = pair
    try dropped.observe(.init(seconds: 0.25, first: identityInput(0.1), second: identityInput(0)))
    #expect(dropped.finding == .lostPeer)
    #expect(dropped.identity?.finding == .incomplete)
    try pair.observe(
        .init(
            seconds: 0.25, first: identityInput(0),
            second: .init(frames: 0, nonzeroSamples: 0, rms: 0)))
    #expect(pair.finding == .stalled)
    #expect(pair.identity?.finding == .incomplete)
}

@Test func stagedIdentityEvidenceReplaysAndRejectsTampering() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let selection = Data(
        #"{"schemaVersion":1,"a":{"inputUID":"a","outputUID":"ao"},"b":{"inputUID":"b","outputUID":"bo"}}"#.utf8)
    let endpoints = ["a", "ao", "b", "bo"].enumerated().map {
        Endpoint(uid: $1, deviceID: UInt32($0 + 1), name: $1, transport: 0, inputChannels: 1, outputChannels: 2)
    }
    let store = try RunStore.create(
        directory: directory, command: "capture-control-identity",
        selectionJSON: selection, inventory: endpoints, build: Data(), durationSeconds: StagedIdentity.duration)
    let result = RunResult(
        request: store.request, requestHash: store.manifest.requestHash,
        complete: true, outcome: .passed)
    var pair = StagedPair(identity: .paced)
    var windows: [StagedPair.Window] = []
    func add(_ window: StagedPair.Window) throws {
        try pair.observe(window)
        windows.append(window)
    }
    for _ in 0..<12 {
        try add(.init(seconds: 0.25, first: identityInput(0.1), second: nil))
    }
    try add(.init(seconds: 0.25, first: identityInput(0.1), second: identityInput(0.1)))
    while pair.finding == nil {
        let (first, second) = distinctLevels(StagedIdentity.cue(at: pair.sustainedSeconds)!)
        try add(.init(seconds: 0.25, first: identityInput(first), second: identityInput(second)))
    }
    let file = directory.appendingPathComponent("staged.json")
    func save(_ measurement: StagedCapture.Measurement, hash: String) throws {
        let evidence = StagedEvidence(runID: store.request.runID, requestHash: hash, measurement: measurement)
        try JSONEncoder().encode(evidence).write(to: file)
    }
    let valid = StagedCapture.Measurement(
        synthetic: false, windows: windows, finding: .sustained,
        sustainedSeconds: pair.sustainedSeconds, recovered: true,
        identity: pair.identity)
    try save(valid, hash: store.manifest.requestHash)
    #expect(try StagedEvidence.read(store: store, result: result) != nil)
    try save(valid, hash: "foreign")
    #expect(throws: RunContractError.invalidIdentity) { try StagedEvidence.read(store: store, result: result) }
    let truncated = StagedCapture.Measurement(
        synthetic: false, windows: Array(windows.dropLast()),
        finding: .sustained, sustainedSeconds: pair.sustainedSeconds, recovered: true, identity: pair.identity)
    try save(truncated, hash: store.manifest.requestHash)
    #expect(throws: RunContractError.invalidIdentity) { try StagedEvidence.read(store: store, result: result) }
    let wrongMode = StagedCapture.Measurement(
        synthetic: false, windows: windows, finding: .sustained,
        sustainedSeconds: pair.sustainedSeconds, recovered: true)
    try save(wrongMode, hash: store.manifest.requestHash)
    #expect(throws: RunContractError.invalidIdentity) { try StagedEvidence.read(store: store, result: result) }
}

@Test func stagedIdentitySyntheticAndRecoveryNeverPass() throws {
    let pair = try identityRun(distinctLevels)
    for (synthetic, recovered, expected) in [
        (true, true, RunOutcome.pending), (false, false, .failed),
        (false, true, .passed),
    ] {
        let result = StagedCapture.Measurement(
            synthetic: synthetic, windows: [], finding: .sustained,
            sustainedSeconds: pair.sustainedSeconds, recovered: recovered, identity: pair.identity)
        #expect(result.outcome == expected)
    }
}
