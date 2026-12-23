import ConversationCore
import Testing

@testable import LabControl

@Test func stagedIdentitySimulationScoresOnlyAfterDelayedJointSignal() throws {
    let simulation = try StagedSimulation.run(scenario: "staged-identity")
    let report = simulation.report
    #expect(simulation.matchedExpectation)
    #expect(report.synthetic && report.outcome == .pending && report.finding == .sustained)
    let solo = report.windows.prefix { $0.second == nil }
    #expect(solo.reduce(0) { $0 + $1.seconds } >= 3)
    let paired = report.windows.dropFirst(solo.count)
    #expect(paired.first?.second?.frames ?? 0 > 0)
    #expect(paired.first?.second?.nonzeroSamples == 0)
    #expect(paired.contains { ($0.second?.nonzeroSamples ?? 0) > 0 })
    #expect(report.windows.allSatisfy { $0.first.rms != nil && ($0.second == nil || $0.second?.rms != nil) })
    #expect(paired.contains { ($0.first.rms ?? 0) > 3 * ($0.second?.rms ?? 0.0) && ($0.second?.rms ?? 0) > 0 })
    #expect(paired.contains { ($0.second?.rms ?? 0) > 3 * ($0.first.rms ?? 0) && ($0.first.rms ?? 0) > 0 })

    let identity = try #require(report.identity)
    #expect(identity.finding == .separated)
    #expect(identity.segments.map(\.cue) == ["quiet", "a", "b", "both", "b", "a"])
    let segments = identity.segments
    try #require(segments.count == 6)
    for (segment, onset) in zip(segments, [0.0, 2, 9, 16, 23, 30]) {
        #expect(segment.start >= onset + 0.5 && segment.start < onset + 1)
    }
    #expect(segments[0].firstRMS > 0 && segments[0].firstRMS < 0.02)
    #expect(segments[0].secondRMS > 0 && segments[0].secondRMS < 0.02)
    #expect(segments[1].firstRMS > 3 * segments[1].secondRMS)
    #expect(segments[2].secondRMS > 3 * segments[2].firstRMS)
    // Late speech in the preceding handoffs must not enter the measured turns.
    #expect(segments[2].firstRMS < 0.03)
    #expect(segments[4].firstRMS < 0.03)
    #expect(segments[5].secondRMS < 0.03)
    #expect(segments[3].firstRMS > segments[0].firstRMS * 3)
    #expect(segments[3].secondRMS > segments[0].secondRMS * 3)
    #expect(segments[4].secondRMS > 3 * segments[4].firstRMS)
    #expect(segments[5].firstRMS > 3 * segments[5].secondRMS)
}

@Test func stagedIdentityHandoffKeepsBothStreamsLiveWhileLateSpeechStops() throws {
    let adapter = SimulatedAdapter(scenario: "staged-identity", leakLevel: 0)
    _ = try adapter.makeSession(uid: SimulatedAdapter.firstUID)
    _ = try adapter.makeSession(uid: SimulatedAdapter.secondUID)
    for session in adapter.sessions { try session.start() }
    defer { for session in adapter.sessions { session.stop() } }

    struct Snapshot {
        let frames: UInt64
        let nonzero: UInt64
        let energy: Double
    }
    func snapshot() -> [Snapshot] {
        adapter.sessions.map { session in
            let report = session.report(uid: session.uid, elapsed: adapter.now())
            let rms = report.rms
            return Snapshot(frames: report.frames, nonzero: report.nonzeroSamples,
                            energy: rms * rms * Double(report.frames))
        }
    }
    func rms(_ before: Snapshot, _ after: Snapshot) -> Double {
        ((after.energy - before.energy) / Double(after.frames - before.frames)).squareRoot()
    }

    adapter.identityCue = "quiet"
    adapter.sleep(1)
    adapter.identityCue = "a"
    adapter.sleep(1)
    adapter.identityCue = "pause-b"
    let before = snapshot()
    adapter.sleep(0.8)
    let lingering = snapshot()
    adapter.sleep(0.8)
    let quiet = snapshot()

    for index in 0..<2 {
        #expect(lingering[index].frames > before[index].frames)
        #expect(lingering[index].nonzero > before[index].nonzero)
        #expect(quiet[index].frames > lingering[index].frames)
        #expect(quiet[index].nonzero > lingering[index].nonzero)
    }
    #expect(rms(before[0], lingering[0]) > 0.4)
    #expect(rms(lingering[0], quiet[0]) < 0.3)
    #expect(rms(lingering[1], quiet[1]) < 0.02)

    adapter.sleep(0.4)
    adapter.identityCue = "b"
    let start = snapshot()
    adapter.sleep(0.2)
    let delayed = snapshot()
    adapter.sleep(0.6)
    let speaking = snapshot()
    #expect(rms(start[1], delayed[1]) < 0.02)
    #expect(rms(delayed[1], speaking[1]) > 0.2)
}

@Test func stagedIdentitySimulationRejectsDuplicateSilentAndDroppedInputs() throws {
    let duplicate = try StagedSimulation.run(scenario: "staged-identity-duplicate")
    #expect(duplicate.matchedExpectation && duplicate.report.finding == .sustained)
    #expect(duplicate.report.identity?.finding == .inconclusive)
    let silent = try StagedSimulation.run(scenario: "staged-identity-silent")
    #expect(silent.matchedExpectation && silent.report.finding == .silentPeer)
    #expect(silent.report.identity?.finding == .incomplete)
    #expect(silent.report.windows.compactMap(\.second).allSatisfy { $0.frames > 0 && $0.nonzeroSamples == 0 })
    let dropped = try StagedSimulation.run(scenario: "staged-identity-drop")
    #expect(dropped.matchedExpectation && dropped.report.finding == .lostPeer)
    #expect(dropped.report.identity?.finding == .incomplete)
    let peer = dropped.report.windows.compactMap(\.second)
    #expect(peer.contains { $0.nonzeroSamples > 0 })
    #expect(peer.last?.frames ?? 0 > 0 && peer.last?.nonzeroSamples == 0)
}

@Test func stagedIdentityCancellationDuringHandoffStopsBoth() throws {
    let adapter = SimulatedAdapter(scenario: "staged-identity", leakLevel: 0)
    let output = RouteIsolation.Output(rate: 48_000, channels: 2)
    let isolation = RouteIsolation { .init(first: output, second: output) }
    let trial = StagedCapture(
        first: SimulatedAdapter.firstUID, second: SimulatedAdapter.secondUID,
        adapter: adapter, isolation: isolation
    ) { _ in }
    var cancelled = false
    var cues: [String] = []
    #expect(throws: IndependentCapture.Problem.self) {
        try trial.run(
            identity: true,
            event: { kind, value in
                if kind == "identityCue" {
                    cues.append(value)
                    adapter.identityCue = value
                    if value == "pause-b" { cancelled = true }
                }
            }, cancelled: { cancelled })
    }
    #expect(cues == ["quiet", "a", "pause-b"])
    #expect(adapter.sessions.map(\.uid) == [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID])
    #expect(adapter.sessions.allSatisfy { !$0.running })
}

@Test func stagedIdentityCancellationStopsBothWithoutReverseOpening() throws {
    let adapter = SimulatedAdapter(scenario: "staged-identity", leakLevel: 0)
    let output = RouteIsolation.Output(rate: 48_000, channels: 2)
    let isolation = RouteIsolation { .init(first: output, second: output) }
    let trial = StagedCapture(
        first: SimulatedAdapter.firstUID, second: SimulatedAdapter.secondUID,
        adapter: adapter, isolation: isolation
    ) { _ in }
    var cancelled = false
    var cues: [String] = []
    #expect(throws: IndependentCapture.Problem.self) {
        try trial.run(
            identity: true,
            event: { kind, value in
                if kind == "identityCue" {
                    cues.append(value)
                    adapter.identityCue = value
                    if value == "a" { cancelled = true }
                }
            }, cancelled: { cancelled })
    }
    #expect(cues == ["quiet", "a"])
    #expect(adapter.sessions.map(\.uid) == [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID])
    #expect(adapter.sessions.allSatisfy { !$0.running })
}
