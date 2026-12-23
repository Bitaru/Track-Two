import Foundation
import Testing
@testable import LabControl

private final class TransitionAdapter: IndependentAdapter {
    enum Mode { case persistent, baselineSilent, recovered, lost, intermittent, silentPeer, gap, startFailure, wrongIdentity }
    let mode: Mode
    var time = 0.0
    var sessions: [TransitionSession] = []
    var cancelled = false
    init(_ mode: Mode) { self.mode = mode }
    func makeSession(uid: String) throws -> any IndependentSession {
        let session = TransitionSession(owner: self, uid: uid)
        sessions.append(session)
        return session
    }
    func now() -> Double { time }
    func sleep(_ seconds: Double) {
        time += seconds
        for session in sessions where session.running { session.advance(seconds) }
    }
    var firstSession: TransitionSession? { sessions.first { $0.uid == "A" } }
}

private final class TransitionSession: IndependentSession {
    unowned let owner: TransitionAdapter
    let uid: String
    var running = false
    var stops = 0
    var frames: UInt64 = 0
    var nonzero: UInt64 = 0
    var remainder = 0.0
    var bWindows = 0
    init(owner: TransitionAdapter, uid: String) { self.owner = owner; self.uid = uid }
    func start() throws {
        running = true
        if uid == "A" && owner.mode == .startFailure {
            throw IndependentCapture.Problem.unavailable("private UID A")
        }
    }
    func stop() { stops += 1; running = false }
    func check() throws {}
    func advance(_ seconds: Double) {
        remainder += seconds * 1000
        let count = UInt64(remainder.rounded(.down))
        remainder -= Double(count)
        guard count > 0 else { return }
        if uid == "B" && owner.mode == .gap && owner.firstSession?.running == true { return }
        frames += count
        let together = owner.firstSession?.running == true
        let after = owner.firstSession != nil && !together
        var signal = true
        if uid == "A" && owner.mode == .silentPeer { signal = false }
        if uid == "B" {
            if owner.mode == .baselineSilent { signal = false }
            if together && (owner.mode == .recovered || owner.mode == .lost) { signal = false }
            if after && owner.mode == .lost { signal = false }
            if together && owner.mode == .intermittent {
                // One 250 ms silent interval amid otherwise nonzero audio.
                bWindows += Int(count)
                if bWindows > 200 && bWindows <= 550 { signal = false }
            }
        }
        if signal { nonzero += count }
    }
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport {
        IndependentCaptureReport(requestedUID: uid,
            resolvedUniqueID: owner.mode == .wrongIdentity && uid == "B" ? "wrong" : uid,
            resolvedName: uid, backend: "fake", sampleBuffers: frames, frames: frames,
            zeroSamples: frames - nonzero, nonzeroSamples: nonzero,
            rms: frames == 0 ? 0 : 0.5 * sqrt(Double(nonzero) / Double(frames)),
            peak: nonzero == 0 ? 0 : 0.5, observedFormat: "Float32", completedSeconds: elapsed,
            disposition: "inconclusive", limitations: [])
    }
}

private func runTransition(_ adapter: TransitionAdapter) throws -> TransitionReport {
    try TransitionCapture.run(firstUID: "A", secondUID: "B", duration: 2, adapter: adapter,
                              onEvent: { _, _ in }, cancelled: { adapter.cancelled })
}

@Test func transitionKeepsOneBSessionAndMeasuresStages() throws {
    let adapter = TransitionAdapter(.persistent)
    let report = try runTransition(adapter)
    #expect(report.finding == "persistent" && report.outcome == .pending && report.synthetic)
    #expect(report.microphoneIndependence == .notTested)
    #expect(report.stages.map(\.name) == ["before", "together", "after"])
    #expect(adapter.sessions.map(\.uid) == ["B", "A"])
    #expect(adapter.sessions.allSatisfy { $0.stops == 1 })
    #expect(report.stages[0].windows.allSatisfy { $0.first == nil && $0.second.frames > 0 })
    #expect(report.stages[1].windows.allSatisfy { $0.first != nil && $0.second.rms > 0 })
    #expect(report.stages[2].windows.allSatisfy { $0.first == nil && $0.second.frames > 0 })
    #expect((report.firstStartSeconds ?? 0) >= 2 && (report.firstStopSeconds ?? 0) >= 4)
}

@Test func transitionSeparatesLossSilenceAndTransport() throws {
    for (mode, finding) in [(TransitionAdapter.Mode.baselineSilent, "silent-baseline"),
                            (.recovered, "recovered"), (.lost, "not-recovered"),
                            (.intermittent, "intermittent"),
                            (.silentPeer, "silent-peer"), (.gap, "transport-failure"),
                            (.wrongIdentity, "transport-failure")] {
        let adapter = TransitionAdapter(mode)
        let report = try runTransition(adapter)
        #expect(report.finding == finding)
        #expect(report.outcome == (finding == "transport-failure" ? .failed : .pending))
        #expect(adapter.sessions.allSatisfy { $0.stops == 1 })
        if mode == .baselineSilent { #expect(adapter.sessions.count == 1) }
        if mode == .gap { #expect(report.stages.last?.windows.last?.second.frames == 0) }
    }
}

@Test func transitionSignalLossDoesNotHideMissingTransport() throws {
    let report = try runTransition(TransitionAdapter(.gap))
    #expect(report.finding == "transport-failure")
    #expect(report.stages[0].windows.contains { $0.second.nonzeroSamples > 0 })
    #expect(report.stages[1].windows.last?.second.frames == 0)
}

@Test func transitionStartupFailurePreservesBaselineAndCleansUp() throws {
    let adapter = TransitionAdapter(.startFailure)
    let report = try runTransition(adapter)
    #expect(report.finding == "transport-failure" && report.stages.map(\.name) == ["before"])
    #expect(adapter.sessions.allSatisfy { $0.stops == 1 })
    #expect(!report.limitations.joined().contains("private UID"))
}

@Test func transitionCancellationStopsBothSessions() {
    let adapter = TransitionAdapter(.persistent)
    #expect(throws: IndependentCapture.Problem.self) {
        try TransitionCapture.run(firstUID: "A", secondUID: "B", duration: 2, adapter: adapter,
                                  onEvent: { stage, _ in if stage == "together" { adapter.cancelled = true } },
                                  cancelled: { adapter.cancelled })
    }
    #expect(adapter.sessions.count == 2 && adapter.sessions.allSatisfy { $0.stops == 1 })
}
