import Dispatch
import Foundation
import Testing

@testable import LabControl

private final class ShutdownFixture: @unchecked Sendable {
    var time = 10.0
    var limit: Double?
    var job: (@Sendable () -> Void)?
    var onPause: (() -> Void)?
    var releases = 0
    var executions = 0
    let fence = RecoveryShutdownFence()

    func shutdown() -> RecoveryShutdown {
        RecoveryShutdown(
            now: { self.time }, pause: { seconds in
                self.time += seconds
                self.onPause?()
            }, deadline: { self.limit }, fence: fence, launch: { self.job = $0 })
    }

    func execute() {
        let pending = job
        job = nil
        pending?()
    }
}

@Test func t40ShutdownActualThread() throws {
    let shutdown = RecoveryShutdown(
        now: { ProcessInfo.processInfo.systemUptime }, pause: { Thread.sleep(forTimeInterval: $0) },
        deadline: { nil }, fence: RecoveryShutdownFence())
    let caller = Thread.current
    let distinct = try shutdown.run(cancelled: { false }, work: { _ in Thread.current !== caller })
    #expect(distinct)
}

@Test func t40ShutdownTimelyCompletionAndNextGeneration() throws {
    let fixture = ShutdownFixture()
    fixture.onPause = { fixture.execute() }
    let first = try fixture.shutdown().run(cancelled: { false }, work: { phase in
        phase(.outputA)
        return 17
    })
    let second = try fixture.shutdown().run(cancelled: { false }, work: { _ in 23 })
    #expect(first == 17)
    #expect(second == 23)
}

@Test func t40ShutdownCutoffWinsOverCompletion() throws {
    let fixture = ShutdownFixture()
    fixture.limit = 10.02
    fixture.onPause = { fixture.execute() }
    do {
        _ = try fixture.shutdown().run(cancelled: { false }, work: { phase in
            phase(.inputB)
            return 17
        })
        Issue.record("Expected cutoff")
    } catch let evidence as RecoveryShutdownEvidence {
        #expect(evidence.phase == .inputB)
        #expect(evidence.elapsedSeconds >= 0.02 - 0.000_001)
    }
    #expect(throws: RecoveryFailure.self) {
        try fixture.shutdown().run(cancelled: { false }, work: { _ in 99 })
    }
}

@Test func t40ShutdownAlreadyExpiredStillStartsAndDefersRelease() throws {
    let fixture = ShutdownFixture()
    fixture.limit = 9
    do {
        _ = try fixture.shutdown().run(cancelled: { false }, work: { _ in
            fixture.executions += 1
            return 1
        })
        Issue.record("Expected cutoff")
    } catch let evidence as RecoveryShutdownEvidence {
        #expect(evidence.phase == .queued)
        #expect(evidence.elapsedSeconds == 0)
    }
    fixture.fence.releaseWhenFinished { fixture.releases += 1 }
    #expect(fixture.releases == 0)
    fixture.execute()
    #expect(fixture.executions == 1)
    #expect(fixture.releases == 1)
    #expect(throws: RecoveryFailure.self) {
        try fixture.shutdown().run(cancelled: { false }, work: { _ in 2 })
    }
}

@Test func t40ShutdownCancellationRetainsFenceUntilExit() throws {
    let fixture = ShutdownFixture()
    do {
        _ = try fixture.shutdown().run(cancelled: { true }, work: { _ in
            fixture.executions += 1
            return 1
        })
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {
        // Cancellation must still hand off the work.
    }
    fixture.fence.releaseWhenFinished { fixture.releases += 1 }
    #expect(fixture.releases == 0)
    #expect(throws: RecoveryFailure.self) {
        try fixture.shutdown().run(cancelled: { false }, work: { _ in 2 })
    }
    fixture.execute()
    #expect(fixture.executions == 1)
    #expect(fixture.releases == 1)
    fixture.fence.releaseWhenFinished { fixture.releases += 1 }
    #expect(fixture.releases == 2)
}

@Test func t40ShutdownRejectsOverlapWithoutPoisoningOwner() throws {
    let fixture = ShutdownFixture()
    var rejected = false
    fixture.onPause = {
        do {
            _ = try fixture.shutdown().run(cancelled: { false }, work: { _ in 2 })
        } catch is RecoveryFailure {
            rejected = true
        } catch {
            Issue.record("Unexpected overlap error: \(error)")
        }
        fixture.execute()
    }
    #expect(try fixture.shutdown().run(cancelled: { false }, work: { _ in 1 }) == 1)
    #expect(rejected)
    fixture.onPause = { fixture.execute() }
    #expect(try fixture.shutdown().run(cancelled: { false }, work: { _ in 3 }) == 3)
}

@Test func t40ShutdownInvalidAndStalledClocksPoison() throws {
    for invalid in [Double.nan, Double.infinity, -1] {
        let fixture = ShutdownFixture()
        fixture.time = invalid
        #expect(throws: RecoveryFailure.self) {
            try fixture.shutdown().run(cancelled: { false }, work: { _ in 1 })
        }
        fixture.execute()
        #expect(throws: RecoveryFailure.self) {
            try fixture.shutdown().run(cancelled: { false }, work: { _ in 2 })
        }
    }
    let fence = RecoveryShutdownFence()
    var job: (@Sendable () -> Void)?
    let stalled = RecoveryShutdown(
        now: { 10 }, pause: { _ in }, deadline: { nil }, fence: fence, launch: { job = $0 })
    #expect(throws: RecoveryFailure.self) { try stalled.run(cancelled: { false }, work: { _ in 1 }) }
    job?()
    #expect(throws: RecoveryFailure.self) { try stalled.run(cancelled: { false }, work: { _ in 2 }) }
}

@Test func t40ShutdownRegressingClockAndInvalidDeadline() throws {
    let fence = RecoveryShutdownFence()
    var time = 10.0
    var job: (@Sendable () -> Void)?
    let regression = RecoveryShutdown(
        now: { defer { time -= 1 }; return time }, pause: { _ in },
        deadline: { nil }, fence: fence, launch: { job = $0 })
    #expect(throws: RecoveryFailure.self) { try regression.run(cancelled: { false }, work: { _ in 1 }) }
    job?()
    let fixture = ShutdownFixture()
    fixture.limit = .nan
    #expect(throws: RecoveryFailure.self) {
        try fixture.shutdown().run(cancelled: { false }, work: { _ in 1 })
    }
    fixture.execute()
}

@Test func t40ShutdownDeadlineNeverExtendsAndDefaultIsBounded() throws {
    let fixture = ShutdownFixture()
    fixture.limit = 10.02
    fixture.onPause = { fixture.limit = 100 }
    #expect(throws: RecoveryShutdownEvidence.self) {
        try fixture.shutdown().run(cancelled: { false }, work: { _ in 1 })
    }
    fixture.execute()
    let defaultLimit = ShutdownFixture()
    defaultLimit.onPause = { defaultLimit.time = 55 }
    do {
        _ = try defaultLimit.shutdown().run(cancelled: { false }, work: { _ in 1 })
        Issue.record("Expected default cutoff")
    } catch let evidence as RecoveryShutdownEvidence {
        #expect(evidence.elapsedSeconds == 45)
    }
    defaultLimit.execute()
}

@Test func t40ShutdownReportsRunningPhaseAndWaitsForExit() throws {
    let started = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let released = DispatchSemaphore(value: 0)
    let fence = RecoveryShutdownFence()
    var time = 10.0
    let shutdown = RecoveryShutdown(
        now: { time }, pause: { _ in
            _ = started.wait(timeout: .now() + 2)
            time = 11
        }, deadline: { 11 }, fence: fence)
    defer { proceed.signal() }
    do {
        _ = try shutdown.run(cancelled: { false }, work: { phase in
            phase(.outputA)
            started.signal()
            proceed.wait()
            return 1
        })
        Issue.record("Expected cutoff")
    } catch let evidence as RecoveryShutdownEvidence {
        #expect(evidence.phase == .outputA)
    }
    fence.releaseWhenFinished { released.signal() }
    #expect(released.wait(timeout: .now()) == .timedOut)
    proceed.signal()
    #expect(released.wait(timeout: .now() + 2) == .success)
    #expect(released.wait(timeout: .now()) == .timedOut)
}
