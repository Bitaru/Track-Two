import Dispatch
import Foundation
import Testing

@testable import LabControl

private final class RecoveryAudioJob: @unchecked Sendable {
    var job: (@Sendable () -> Void)?
    let completed = DispatchSemaphore(value: 0)

    func start() {
        let job = job!
        Thread {
            job()
            self.completed.signal()
        }.start()
    }
}

private final class RecoveryAudioGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting = false
    private var destroyed = 0
    let proceed = DispatchSemaphore(value: 0)

    var blocked: Bool { lock.withLock { waiting } }
    var releaseCount: Int { lock.withLock { destroyed } }

    func stop() {
        let first = lock.withLock {
            if waiting { return false }
            waiting = true
            return true
        }
        if first { proceed.wait() }
    }

    func released() { lock.withLock { destroyed += 1 } }
}

private final class RecoveryAudioBlockingSink: SilentSink {
    let base: any SilentSink
    let gate: RecoveryAudioGate

    init(base: any SilentSink, gate: RecoveryAudioGate) {
        self.base = base
        self.gate = gate
    }

    deinit { gate.released() }
    func start() throws { try base.start() }
    func snapshot() throws -> SilentTotals { try base.snapshot() }
    func stop() throws {
        gate.stop()
        try base.stop()
    }
}

private final class RecoveryAudioSink: SilentSink {
    let base: any SilentSink
    let failStop: Bool

    init(base: any SilentSink, failStop: Bool) {
        self.base = base
        self.failStop = failStop
    }

    func start() throws { try base.start() }
    func snapshot() throws -> SilentTotals { try base.snapshot() }
    func stop() throws {
        try base.stop()
        if failStop { throw SilentInterruption(issue: .output) }
    }
}

@Test func t40ShutdownAudioCompletionBuffersEventsOnCaller() throws {
    let fixture = BridgeFixture()
    var transport = try fixture.transport()
    let makeSink = transport.makeSink
    transport = OutputTransport(
        endpoints: transport.endpoints, isolation: transport.isolation, routes: transport.routes,
        makeSink: { RecoveryAudioSink(base: try makeSink($0), failStop: true) },
        now: transport.now, sleep: transport.sleep, synthetic: true, inputAdapter: transport.inputAdapter)
    transport.recoveryShutdown = RecoveryShutdown(
        now: { ProcessInfo.processInfo.systemUptime }, pause: { Thread.sleep(forTimeInterval: $0) },
        deadline: { nil }, fence: RecoveryShutdownFence())
    let caller = Thread.current
    var events: [(String, String)] = []
    let preflight = try transport.runRecovery(event: { kind, detail in
        #expect(Thread.current === caller)
        events.append((kind, detail))
    }, cancelled: { false }, body: { _ in })
    #expect(preflight.localStopSucceeded == false)
    #expect(!preflight.recovered)
    #expect(events.contains { $0.0 == "recoveryStop" && $0.1 == "failed" })
    #expect(fixture.sessions.allSatisfy { $0.stops == 1 })
    #expect(fixture.silent.sinks.allSatisfy { $0.stops == 1 })
}

@Test func t40ShutdownAudioBlockedStopReleasesResourcesAfterReturn() throws {
    let fixture = BridgeFixture()
    var transport = try fixture.transport()
    let makeSink = transport.makeSink
    let gate = RecoveryAudioGate()
    transport = OutputTransport(
        endpoints: transport.endpoints, isolation: transport.isolation, routes: transport.routes,
        makeSink: { RecoveryAudioBlockingSink(base: try makeSink($0), gate: gate) },
        now: transport.now, sleep: transport.sleep, synthetic: true, inputAdapter: transport.inputAdapter)
    let fence = RecoveryShutdownFence()
    transport.recoveryShutdown = RecoveryShutdown(
        now: { ProcessInfo.processInfo.systemUptime }, pause: { Thread.sleep(forTimeInterval: $0) },
        deadline: { gate.blocked ? 0 : nil }, fence: fence)
    var events: [(String, String)] = []
    do {
        _ = try transport.runRecovery(
            event: { events.append(($0, $1)) }, cancelled: { false }, body: { _ in })
        Issue.record("Expected blocked shutdown")
    } catch let expired as RecoveryShutdownExpired {
        #expect(expired.shutdown.phase == .outputA)
        #expect(expired.preflight.localStopSucceeded == nil)
    }
    let count = events.count
    let released = DispatchSemaphore(value: 0)
    fence.releaseWhenFinished { released.signal() }
    gate.proceed.signal()
    #expect(released.wait(timeout: .now() + 5) == .success)
    #expect(gate.releaseCount == 2)
    #expect(events.count == count)
    #expect(fixture.sessions.allSatisfy { $0.stops == 1 })
    #expect(fixture.silent.sinks.allSatisfy { $0.stops == 1 })
}

@Test(arguments: [false, true]) func t40ShutdownAudioLateWorkCannotEmit(cancelled: Bool) throws {
    let fixture = BridgeFixture()
    var transport = try fixture.transport()
    let job = RecoveryAudioJob()
    let fence = RecoveryShutdownFence()
    transport.recoveryShutdown = RecoveryShutdown(
        now: { ProcessInfo.processInfo.systemUptime }, pause: { _ in }, deadline: { 0 }, fence: fence,
        launch: { job.job = $0 })
    var cancel = false
    var events: [(String, String)] = []
    do {
        _ = try transport.runRecovery(event: { events.append(($0, $1)) }, cancelled: { cancel }, body: { _ in
            cancel = cancelled
        })
        Issue.record("Expected interrupted shutdown")
    } catch let expired as RecoveryShutdownExpired {
        #expect(!cancelled)
        #expect(expired.shutdown.phase == .queued)
        #expect(expired.preflight.localStopSucceeded == nil)
        #expect(!expired.preflight.recovered)
        #expect(expired.preflight.inputStages?.count == 3)
    } catch IndependentCapture.Problem.cancelled {
        #expect(cancelled)
    }
    let count = events.count
    let released = DispatchSemaphore(value: 0)
    fence.releaseWhenFinished { released.signal() }
    job.start()
    #expect(job.completed.wait(timeout: .now() + 5) == .success)
    #expect(released.wait(timeout: .now() + 5) == .success)
    #expect(events.count == count)
    #expect(!events.contains { $0.0 == "recoveryStop" && $0.1 == "succeeded" })
    #expect(fixture.sessions.allSatisfy { $0.stops == 1 })
    #expect(fixture.silent.sinks.allSatisfy { $0.stops == 1 })
}
