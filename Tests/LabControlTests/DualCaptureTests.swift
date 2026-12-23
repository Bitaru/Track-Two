import Foundation
import Testing
@testable import LabControl

private final class PairAdapter: IndependentAdapter {
    enum Mode {
        case normal, silence, disjointSignal, sequential, startFailure, slowStart
        case delayedStart, delayedStall, stalledTail, disappear, wrongUID, drainCancel
    }
    let mode: Mode
    var time = 0.0
    var sessions: [PairSession] = []
    var cancel = false
    init(_ mode: Mode) { self.mode = mode }
    func makeSession(uid: String) throws -> any IndependentSession {
        let session = PairSession(owner: self, uid: uid, index: sessions.count)
        sessions.append(session)
        return session
    }
    func now() -> Double { time }
    func sleep(_ seconds: Double) { time += seconds }
}

private final class PairSession: IndependentSession {
    unowned let owner: PairAdapter
    let uid: String
    let index: Int
    var startedAt = 0.0
    var stoppedAt: Double?
    var stops = 0
    init(owner: PairAdapter, uid: String, index: Int) {
        self.owner = owner; self.uid = uid; self.index = index
    }
    func start() throws {
        startedAt = owner.time
        if owner.mode == .slowStart && index == 0 { owner.time += 4 }
        if owner.mode == .startFailure && index == 1 {
            throw IndependentCapture.Problem.unavailable("start failed")
        }
    }
    func stop() {
        stops += 1
        stoppedAt = owner.time
        if owner.mode == .drainCancel { owner.cancel = true }
    }
    func check() throws {
        if owner.mode == .disappear && index == 0 && owner.time - startedAt >= 0.25 {
            throw IndependentCapture.Problem.unavailable("disappeared")
        }
    }
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport {
        let time = (stoppedAt ?? owner.time) - startedAt
        let ticks = UInt64(max(0, (time * 100).rounded()))
        let frames: UInt64
        if owner.mode == .sequential {
            frames = self.uid == "A" ? min(ticks, 10) : (ticks > 50 ? ticks - 50 : 0)
        } else if owner.mode == .delayedStart || owner.mode == .delayedStall {
            let progressed = ticks > 30 ? ticks - 30 : 0
            frames = owner.mode == .delayedStall ? min(progressed, 80) : progressed
        } else if owner.mode == .stalledTail {
            frames = min(ticks, 50)
        } else {
            frames = ticks
        }
        let nonzero: UInt64
        if owner.mode == .silence {
            nonzero = 0
        } else if owner.mode == .disjointSignal {
            let cycles = frames / 50
            let remainder = frames % 50
            nonzero = cycles * 25 + (self.uid == "A" ? min(remainder, 25) : (remainder > 25 ? remainder - 25 : 0))
        } else {
            nonzero = frames
        }
        return IndependentCaptureReport(requestedUID: uid,
            resolvedUniqueID: owner.mode == .wrongUID && index == 0 ? "wrong" : uid,
            resolvedName: uid, backend: "fake", sampleBuffers: frames, frames: frames,
            zeroSamples: frames - nonzero, nonzeroSamples: nonzero,
            rms: frames == 0 ? 0 : 0.5 * sqrt(Double(nonzero) / Double(frames)),
            peak: nonzero == 0 ? 0 : 0.5, observedFormat: "fake", completedSeconds: elapsed,
            disposition: "inconclusive", limitations: [])
    }
}

private func runPair(_ adapter: PairAdapter) throws -> DualCaptureReport {
    try DualCapture.run(firstUID: "A", secondUID: "B", duration: 1, adapter: adapter,
                        onEvent: { _, _ in }, cancelled: { adapter.cancel })
}

@Test func dualCaptureShowsSustainedOverlapWithoutClaimingIdentity() throws {
    let adapter = PairAdapter(.normal)
    let report = try runPair(adapter)
    #expect(report.synthetic && report.outcome == .pending && report.microphoneIndependence == .notTested)
    #expect(report.orders.map(\.order) == ["A->B", "B->A"])
    #expect(report.orders.allSatisfy { $0.status == .pass && $0.overlapSeconds >= 1 && $0.signal == .pass })
    #expect(report.orders.allSatisfy { !$0.windows.isEmpty && $0.first != nil && $0.second != nil })
    #expect(adapter.sessions.allSatisfy { $0.stops == 1 })
}

@Test func dualCaptureRejectsSequentialAndAcceptsSilentTransport() throws {
    let sequential = try runPair(PairAdapter(.sequential))
    #expect(sequential.outcome == .failed)
    #expect(sequential.orders.allSatisfy { $0.status == .fail })
    let silent = try runPair(PairAdapter(.silence))
    #expect(silent.outcome == .pending)
    #expect(silent.orders.allSatisfy { $0.status == .pass && $0.signal == .inconclusive })
    let disjoint = try runPair(PairAdapter(.disjointSignal))
    #expect(disjoint.orders.allSatisfy { $0.status == .pass && $0.signal == .inconclusive })
}

@Test func dualCaptureCleansPartialStartAndAttemptsReverse() throws {
    let adapter = PairAdapter(.startFailure)
    let report = try runPair(adapter)
    #expect(report.orders[0].status == .fail && report.orders[1].status == .pass)
    #expect(adapter.sessions.count == 4 && adapter.sessions.allSatisfy { $0.stops == 1 })
}

@Test func dualCaptureRejectsSlowStartupAndStalledTail() throws {
    let slow = PairAdapter(.slowStart)
    let slowReport = try runPair(slow)
    #expect(slowReport.orders[0].status == .fail && slowReport.orders[1].status == .pass)
    #expect(slow.sessions.allSatisfy { $0.stops == 1 })
    let stalled = try runPair(PairAdapter(.stalledTail))
    #expect(stalled.orders.allSatisfy { $0.status == .fail })
}

@Test func dualCaptureMeasuresFullDurationAfterDelayedFreshBaseline() throws {
    let report = try runPair(PairAdapter(.delayedStart))
    #expect(report.orders.allSatisfy { $0.status == .pass && $0.overlapSeconds >= 1 })
    #expect(report.orders.allSatisfy { ($0.first?.completedSeconds ?? 0) >= 1.5 })
    let stalled = try runPair(PairAdapter(.delayedStall))
    #expect(stalled.orders.allSatisfy { $0.status == .fail })
}

@Test func dualCaptureMeasuresFractionalDuration() throws {
    let adapter = PairAdapter(.normal)
    let report = try DualCapture.run(firstUID: "A", secondUID: "B", duration: 1.01, adapter: adapter,
                                     onEvent: { _, _ in }, cancelled: { false })
    #expect(report.orders.allSatisfy { $0.status == .pass && $0.overlapSeconds >= 1.01 })
}

@Test func dualCaptureClassifiesLiveEvidenceWithoutDevices() throws {
    func live(_ mode: PairAdapter.Mode) throws -> DualCaptureReport {
        let adapter = PairAdapter(mode)
        return try DualCapture.run(firstUID: "A", secondUID: "B", duration: 1, adapter: adapter,
                                   synthetic: false, onEvent: { _, _ in }, cancelled: { adapter.cancel })
    }
    let positive = try live(.normal)
    #expect(positive.outcome == .passed && positive.microphoneIndependence == .notTested)
    for mode in [PairAdapter.Mode.silence, .disjointSignal] {
        let report = try live(mode)
        #expect(report.outcome == .pending)
        #expect(report.limitations.contains { $0.contains("A->B") && $0.contains("co-occurrence") })
        #expect(report.limitations.contains { $0.contains("B->A") && $0.contains("co-occurrence") })
    }
    let failed = try live(.startFailure)
    #expect(failed.outcome == .failed)
    #expect(failed.limitations.contains { $0.contains("A->B") && $0.contains("start failed") })
}

@Test func dualCaptureHandlesDisappearanceAndExactIdentity() throws {
    for mode in [PairAdapter.Mode.disappear, .wrongUID] {
        let adapter = PairAdapter(mode)
        let report = try runPair(adapter)
        #expect(report.orders[0].status == .fail && report.orders[1].status == .pass)
        #expect(adapter.sessions.allSatisfy { $0.stops == 1 })
    }
    let adapter = PairAdapter(.normal)
    #expect(throws: IndependentCapture.Problem.self) {
        try DualCapture.run(firstUID: "A", secondUID: "A", duration: 1, adapter: adapter,
                            onEvent: { _, _ in }, cancelled: { false })
    }
    #expect(adapter.sessions.isEmpty)
}

@Test func dualCaptureDoesNotReverseWhileVoiceProfilePersists() throws {
    let adapter = PairAdapter(.normal)
    let idle = RouteIsolation.Output(rate: 48_000, channels: 2)
    let voice = RouteIsolation.Output(rate: 16_000, channels: 1)
    let isolation = RouteIsolation {
        .init(first: adapter.sessions.isEmpty ? idle : voice, second: idle)
    }
    let report = try DualCapture.run(firstUID: "A", secondUID: "B", duration: 1,
        adapter: adapter, synthetic: false, isolation: isolation, onEvent: { _, _ in }, cancelled: { false })
    #expect(report.outcome == .pending)
    #expect(report.orders.map(\.status) == [.pass, .notTested])
    #expect(report.orders.last?.windows.isEmpty == true)
    #expect(adapter.sessions.map(\.uid) == ["A", "B"])
    #expect(adapter.sessions.allSatisfy { $0.stops == 1 })
}

@Test func dualCaptureSeparatesOrdersEvenWhenTheSystemReportsIdleEarly() throws {
    let adapter = PairAdapter(.normal)
    let output = RouteIsolation.Output(rate: 48_000, channels: 2)
    let isolation = RouteIsolation { .init(first: output, second: output) }
    let report = try DualCapture.run(firstUID: "A", secondUID: "B", duration: 1,
        adapter: adapter, isolation: isolation, onEvent: { _, _ in }, cancelled: { false })
    #expect(report.orders.allSatisfy { $0.signal == .pass })
    let stop = try #require(adapter.sessions.first?.stoppedAt)
    let restart = try #require(adapter.sessions.dropFirst(2).first?.startedAt)
    #expect(restart - stop >= 3)
}

@Test func dualCaptureCancellationDuringDrainStopsBoth() {
    let adapter = PairAdapter(.drainCancel)
    #expect(throws: IndependentCapture.Problem.self) { try runPair(adapter) }
    #expect(adapter.sessions.count == 2 && adapter.sessions.allSatisfy { $0.stops == 1 })
}
