import Foundation

extension RecoveryShutdownEvidence: Error {}

final class RecoveryShutdownFence: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    private var finished = false
    private var poisoned = false
    private var releases: [() -> Void] = []

    fileprivate func begin() -> Bool {
        lock.withLock {
            guard !active, !poisoned else { return false }
            active = true
            finished = false
            return true
        }
    }

    fileprivate func finish() {
        let pending: [() -> Void] = lock.withLock {
            finished = true
            let pending = releases
            releases.removeAll()
            return pending
        }
        for release in pending { release() }
    }

    fileprivate func accept() {
        lock.withLock { active = false }
    }

    fileprivate func poison() {
        lock.withLock { poisoned = true }
    }

    func releaseWhenFinished(_ release: @escaping () -> Void) {
        let immediate = lock.withLock {
            guard active && !finished else { return true }
            releases.append(release)
            return false
        }
        if immediate { release() }
    }
}

// The caller transfers the work and its owned resources to one worker. The lock protects
// the transfer and result; the caller must not access the transferred resources afterwards.
private final class ShutdownTransfer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var work: ((@escaping @Sendable (RecoveryStopPhase) -> Void) -> Value)?
    private var result: Value?
    private var phase: RecoveryStopPhase = .queued
    private var closed = false

    init(_ work: @escaping (@escaping @Sendable (RecoveryStopPhase) -> Void) -> Value) {
        self.work = work
    }

    private func perform() -> Value {
        let operation = lock.withLock {
            let operation = work!
            work = nil
            return operation
        }
        return operation { [self] phase in
            lock.withLock {
                if !closed { self.phase = phase }
            }
        }
    }

    func execute(fence: RecoveryShutdownFence) {
        let value = perform()
        fence.finish()
        lock.withLock {
            if !closed {
                closed = true
                result = value
            }
        }
    }

    func abandon() {
        lock.withLock {
            closed = true
            result = nil
        }
    }

    func snapshot() -> (RecoveryStopPhase, Value?) {
        lock.withLock { (phase, result) }
    }
}

struct RecoveryShutdown {
    private let now: () -> Double
    private let pause: (Double) -> Void
    private let deadline: () -> Double?
    private let fence: RecoveryShutdownFence
    private let launch: (@escaping @Sendable () -> Void) -> Void

    init(
        now: @escaping () -> Double, pause: @escaping (Double) -> Void,
        deadline: @escaping () -> Double?, fence: RecoveryShutdownFence,
        launch: @escaping (@escaping @Sendable () -> Void) -> Void = { job in Thread { job() }.start() }
    ) {
        self.now = now
        self.pause = pause
        self.deadline = deadline
        self.fence = fence
        self.launch = launch
    }

    func run<Value: Sendable>(
        cancelled: () -> Bool,
        work: @escaping (@escaping @Sendable (RecoveryStopPhase) -> Void) -> Value
    ) throws -> Value {
        guard fence.begin() else { throw RecoveryFailure.timing }
        let start = now()
        let transfer = ShutdownTransfer(work)
        let fence = fence
        launch { transfer.execute(fence: fence) }
        do {
            return try observe(start: start, transfer: transfer, cancelled: cancelled)
        } catch {
            transfer.abandon()
            fence.poison()
            throw error
        }
    }

    private func observe<Value: Sendable>(
        start: Double, transfer: ShutdownTransfer<Value>, cancelled: () -> Bool
    ) throws -> Value {
        guard start.isFinite, start >= 0, (start + 45).isFinite else { throw RecoveryFailure.timing }
        var cutoff = start + 45
        var last = start
        var stagnant = 0
        while true {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            let time = now()
            guard time.isFinite, time >= last else { throw RecoveryFailure.timing }
            if let limit = deadline() {
                guard limit.isFinite, limit >= 0 else { throw RecoveryFailure.timing }
                cutoff = min(cutoff, limit)
            }
            let (phase, value) = transfer.snapshot()
            if time >= cutoff {
                throw RecoveryShutdownEvidence(phase: phase, elapsedSeconds: time - start)
            }
            if let value {
                try confirm(start: start, last: time, cutoff: cutoff, phase: phase, cancelled: cancelled)
                fence.accept()
                return value
            }
            stagnant = time == last ? stagnant + 1 : 0
            guard stagnant < 100 else { throw RecoveryFailure.timing }
            last = time
            pause(min(0.02, cutoff - time))
        }
    }

    private func confirm(
        start: Double, last: Double, cutoff: Double, phase: RecoveryStopPhase, cancelled: () -> Bool
    ) throws {
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        let time = now()
        guard time.isFinite, time >= last else { throw RecoveryFailure.timing }
        var limit = cutoff
        if let deadline = deadline() {
            guard deadline.isFinite, deadline >= 0 else { throw RecoveryFailure.timing }
            limit = min(limit, deadline)
        }
        if time >= limit {
            throw RecoveryShutdownEvidence(phase: phase, elapsedSeconds: time - start)
        }
    }
}
