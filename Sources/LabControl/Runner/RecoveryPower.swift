import AppKit
import Foundation

enum RecoveryPowerState: Equatable, Sendable {
    case awake, sleeping, woke, invalid
}

struct RecoveryPowerSnapshot: Sendable {
    let state: RecoveryPowerState
    let sleepAt: Double?
    let wakeAt: Double?
}

final class RecoveryPower: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private let now: @Sendable () -> Double
    private var tokens: [NSObjectProtocol] = []
    private var current: RecoveryPowerState = .awake
    private var sleepAt: Double?
    private var wakeAt: Double?
    private var closed = false

    var snapshot: RecoveryPowerSnapshot {
        lock.withLock { RecoveryPowerSnapshot(state: current, sleepAt: sleepAt, wakeAt: wakeAt) }
    }

    var state: RecoveryPowerState { snapshot.state }

    init(
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.center = center
        self.now = now
        tokens = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
                self?.receiveSleep()
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.receiveWake()
            }
        ]
    }

    private func receiveSleep() {
        lock.withLock {
            guard !closed else { return }
            guard current == .awake else {
                current = .invalid
                return
            }
            let time = now()
            guard time.isFinite, time >= 0 else {
                current = .invalid
                return
            }
            sleepAt = time
            current = .sleeping
        }
    }

    private func receiveWake() {
        lock.withLock {
            guard !closed else { return }
            guard current == .sleeping, let sleepAt else {
                current = .invalid
                return
            }
            let time = now()
            guard time.isFinite, time >= sleepAt else {
                current = .invalid
                return
            }
            wakeAt = time
            current = .woke
        }
    }

    func close() {
        let removed = lock.withLock {
            closed = true
            let removed = tokens
            tokens = []
            return removed
        }
        for token in removed { center.removeObserver(token) }
    }

    deinit { close() }
}
