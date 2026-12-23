import AppKit
import Foundation
import Testing

@testable import LabControl

private final class RecoveryPowerTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: Double = 0

    func set(_ value: Double) { lock.withLock { time = value } }
    func now() -> Double { lock.withLock { time } }
}

@Test func t40ShutdownPowerReceiptsAreCapturedBeforeFirstRead() {
    let center = NotificationCenter()
    let clock = RecoveryPowerTestClock()
    let power = RecoveryPower(center: center, now: { clock.now() })
    clock.set(12.5)
    center.post(name: NSWorkspace.willSleepNotification, object: nil)
    clock.set(18.75)
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
    clock.set(99)

    let snapshot = power.snapshot
    #expect(snapshot.state == .woke)
    #expect(snapshot.sleepAt == 12.5)
    #expect(snapshot.wakeAt == 18.75)
    #expect(power.state == .woke)
}

@Test func t40ShutdownPowerNoWakeAndUnrelatedNotifications() {
    let center = NotificationCenter()
    let clock = RecoveryPowerTestClock()
    let power = RecoveryPower(center: center, now: { clock.now() })
    center.post(name: Notification.Name("unrelated"), object: nil)
    #expect(power.snapshot.state == .awake)
    clock.set(3)
    center.post(name: NSWorkspace.willSleepNotification, object: nil)
    let snapshot = power.snapshot
    #expect(snapshot.state == .sleeping)
    #expect(snapshot.sleepAt == 3)
    #expect(snapshot.wakeAt == nil)
}

@Test func t40ShutdownPowerRejectsInvalidSleepTimes() {
    for time in [-1.0, Double.nan, Double.infinity, -Double.infinity] {
        let center = NotificationCenter()
        let clock = RecoveryPowerTestClock()
        let power = RecoveryPower(center: center, now: { clock.now() })
        clock.set(time)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        clock.set(4)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        let snapshot = power.snapshot
        #expect(snapshot.state == .invalid)
        #expect(snapshot.sleepAt == nil)
        #expect(snapshot.wakeAt == nil)
    }
}

@Test func t40ShutdownPowerRejectsInvalidWakeTimes() {
    for time in [-1.0, 4.0, Double.nan, Double.infinity, -Double.infinity] {
        let center = NotificationCenter()
        let clock = RecoveryPowerTestClock()
        let power = RecoveryPower(center: center, now: { clock.now() })
        clock.set(5)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        clock.set(time)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        let snapshot = power.snapshot
        #expect(snapshot.state == .invalid)
        #expect(snapshot.sleepAt == 5)
        #expect(snapshot.wakeAt == nil)
    }
}

@Test func t40ShutdownPowerAcceptsEqualNonnegativeTimes() {
    let center = NotificationCenter()
    let power = RecoveryPower(center: center, now: { 0 })
    center.post(name: NSWorkspace.willSleepNotification, object: nil)
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
    let snapshot = power.snapshot
    #expect(snapshot.state == .woke)
    #expect(snapshot.sleepAt == 0)
    #expect(snapshot.wakeAt == 0)
}

@Test func t40ShutdownPowerRejectsRepeatedAndReversedNotifications() {
    let sleep = NSWorkspace.willSleepNotification
    let wake = NSWorkspace.didWakeNotification
    for sequence in [[wake, sleep], [sleep, sleep, wake], [sleep, wake, wake], [sleep, wake, sleep]] {
        let center = NotificationCenter()
        let power = RecoveryPower(center: center, now: { 1 })
        for name in sequence { center.post(name: name, object: nil) }
        #expect(power.snapshot.state == .invalid)
        #expect(power.snapshot.sleepAt == (sequence.first == sleep ? 1 : nil))
        #expect(power.snapshot.wakeAt == (sequence.prefix(2).elementsEqual([sleep, wake]) ? 1 : nil))
    }
}

@Test func t40ShutdownPowerCloseFreezesReceipts() {
    let center = NotificationCenter()
    let clock = RecoveryPowerTestClock()
    let power = RecoveryPower(center: center, now: { clock.now() })
    clock.set(2)
    center.post(name: NSWorkspace.willSleepNotification, object: nil)
    power.close()
    power.close()
    clock.set(3)
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
    let snapshot = power.snapshot
    #expect(snapshot.state == .sleeping)
    #expect(snapshot.sleepAt == 2)
    #expect(snapshot.wakeAt == nil)
}
