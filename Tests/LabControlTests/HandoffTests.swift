import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test func handoffWaitsForBothOriginalProfilesAndContinuousIdle() throws {
    var recovery = RouteRecovery<Int>()
    var clock = 0.0
    func wait(_ sample: (Double) -> Int?) throws -> RouteRecovery<Int>.Timing {
        let origin = clock
        return try recovery.wait(
            now: { clock }, sleep: { clock += $0 }, observe: { sample(clock - origin) },
            cancelled: { false }, progress: {})
    }
    let baseline = try wait { _ in 48_000 }
    #expect(baseline.waitSeconds >= 3)
    let delayed = try wait { elapsed in
        if elapsed < 2.2 { return 16_000 }
        if (2.8..<3.3).contains(elapsed) { return nil }
        return 48_000
    }
    #expect(delayed.stableSinceSeconds >= 3.3)
    #expect(delayed.waitSeconds >= 3.8)
    #expect(throws: RouteRecovery<Int>.Failure.self) { try wait { _ in 24_000 } }
}

@Test func handoffRejectsUnsampledGapAndClockRegression() throws {
    var recovery = RouteRecovery<Int>()
    var time = 0.0
    let observed = try recovery.wait(
        now: { time }, sleep: { time += time == 0 ? 3 : $0 },
        observe: { 1 }, cancelled: { false }, progress: {})
    #expect(observed.stableSinceSeconds == 3 && observed.waitSeconds >= 3.5)
    #expect(throws: RouteRecovery<Int>.Failure.self) {
        try recovery.wait(now: { time }, sleep: { time -= $0 }, observe: { 1 }, cancelled: { false }, progress: {})
    }
}

@Test func t40RecoveryRejectsBrokenClocksAndHonorsCancellation() throws {
    for mode in 0..<4 {
        var recovery = RouteRecovery<Int>()
        var time = 0.0
        var sleeps = 0
        #expect(throws: RouteRecovery<Int>.Failure.self) {
            try recovery.wait(
                now: { mode == 2 ? .nan : time },
                sleep: { step in
                    sleeps += 1
                    if sleeps > 1100 {
                        time += 20
                    } else if mode == 1 {
                        time -= step
                    } else if mode == 3 {
                        time += step * 0.000001
                    }
                }, observe: { 1 }, cancelled: { false }, progress: {})
        }
        #expect(sleeps <= 1100)
    }
    var recovery = RouteRecovery<Int>()
    var sleeps = 0
    #expect(throws: RouteRecovery<Int>.Failure.self) {
        try recovery.wait(
            now: { 0 }, sleep: { _ in sleeps += 1 }, observe: { 1 },
            cancelled: { sleeps == 4 }, progress: {})
    }
    #expect(sleeps == 4)
}

@Test func t40RecoveryRejectsEightSecondBoundaryAndResetsGaps() throws {
    var recovery = RouteRecovery<Int>()
    var clock = 0.0
    #expect(throws: RouteRecovery<Int>.Failure.self) {
        try recovery.wait(
            now: { clock }, sleep: { _ in clock = 8 }, observe: { 1 },
            cancelled: { false }, progress: {})
    }
    clock = 0
    var slept = false
    let result = try recovery.wait(
        now: { clock },
        sleep: { step in
            if !slept {
                clock = 3
                slept = true
            } else {
                clock += step
            }
        }, observe: { 1 }, cancelled: { false }, progress: {})
    #expect(result.stableSinceSeconds == 3 && result.waitSeconds >= 3.5)
}

@Test func handoffRecordsEachTurnAndDoesNotAdvanceOnSilenceOrStuckProfile() throws {
    let normal = try HandoffSimulation.run(scenario: "handoff-normal")
    let turns = try #require(normal.report?.turns)
    #expect(normal.synthetic && normal.matchedExpectation)
    #expect(turns.map(\.role) == [.first, .second, .first])
    #expect(turns.map(\.input.frames) == [240_000, 160_000, 240_000])
    #expect(turns.allSatisfy { $0.idleObservedSeconds >= 2.2 && $0.guardSeconds >= 3 })
    #expect(turns.allSatisfy { $0.input.nonzeroSamples > 0 && ($0.input.firstSignalSeconds ?? 1) <= 0.06 })
    let silent = try HandoffSimulation.run(scenario: "handoff-silent")
    #expect(silent.matchedExpectation && silent.report?.finding == .silent)
    let quiet = try #require(silent.report?.turns.last)
    #expect(quiet.role == .second && quiet.input.frames > 0 && quiet.input.firstSignalSeconds == nil)
    let stuck = try HandoffSimulation.run(scenario: "handoff-stuck")
    #expect(stuck.matchedExpectation && stuck.finding == "blocked" && stuck.report == nil)
}

@Test func handoffCancellationCannotStartTheNextInput() throws {
    let output = RouteIsolation.Output(rate: 44_100, channels: 2)
    for limit in [1.0, 3.5, 5.0] {
        let adapter = SimulatedAdapter(scenario: "normal", leakLevel: 0)
        let isolation = RouteIsolation { .init(first: output, second: output) }
        #expect(throws: IndependentCapture.Problem.self) {
            try HandoffCapture.run(
                first: SimulatedAdapter.firstUID, second: SimulatedAdapter.secondUID,
                duration: 1, adapter: adapter, isolation: isolation, event: { _, _ in },
                cancelled: { adapter.now() >= limit })
        }
        #expect(adapter.sessions.count == (limit == 1 ? 0 : 1))
        #expect(adapter.sessions.allSatisfy { !$0.running })
    }
}

@Test func handoffLosingSelectedRoutePreventsSecondSession() throws {
    let adapter = SimulatedAdapter(scenario: "normal", leakLevel: 0)
    let output = RouteIsolation.Output(rate: 44_100, channels: 2)
    let isolation = RouteIsolation {
        if !adapter.sessions.isEmpty { throw Selection.Problem.unavailable("fixture") }
        return .init(first: output, second: output)
    }
    #expect(throws: RouteIsolation.Blocked.deviceChanged) {
        try HandoffCapture.run(
            first: SimulatedAdapter.firstUID, second: SimulatedAdapter.secondUID,
            duration: 1, adapter: adapter, isolation: isolation, event: { _, _ in }, cancelled: { false })
    }
    #expect(adapter.sessions.map(\.uid) == [SimulatedAdapter.firstUID])
    #expect(adapter.sessions.first?.running == false)
}
