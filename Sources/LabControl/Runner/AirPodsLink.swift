@preconcurrency import IOBluetooth
import Foundation

enum AACPLinkState: Equatable {
    case waiting, open, closed, failed(Int32), ambiguous
}

// The open callback can arrive before openL2CAPChannelAsync returns. Ownership is
// established only by the same object appearing in both places with valid metadata.
final class AACPChannelOwnership {
    private(set) var state: AACPLinkState = .waiting
    private(set) var owned: AnyObject?
    private var returned = false
    private(set) var requested: AnyObject?
    private struct Completion {
        let channel: AnyObject
        let status: Int32
        let matches: Bool
    }
    private var completion: Completion?
    private(set) var shutdown = false
    private(set) var closeIssued = false

    func submitted(_ channel: AnyObject?, status: Int32) {
        guard !returned else { state = .ambiguous; return }
        returned = true
        requested = channel
        if status != 0 {
            state = completion == nil && channel == nil ? .failed(status) : .ambiguous
            return
        }
        guard channel != nil else { state = .ambiguous; return }
        reconcile()
    }

    func opened(_ channel: AnyObject, status: Int32, matches: Bool) {
        guard state == .waiting, completion == nil else { state = .ambiguous; return }
        completion = Completion(channel: channel, status: status, matches: matches)
        if returned { reconcile() }
    }

    private func reconcile() {
        guard state == .waiting else { state = .ambiguous; return }
        guard let completion else { return }
        guard let requested, requested === completion.channel else {
            state = .ambiguous
            return
        }
        guard completion.status == 0 else { state = .failed(completion.status); return }
        guard completion.matches else { state = .ambiguous; return }
        owned = completion.channel
        state = .open
    }

    func closed(_ channel: AnyObject) {
        guard state == .open, let owned, owned === channel else { state = .ambiguous; return }
        state = .closed
    }

    func invalidate() { state = .ambiguous }

    func beginShutdown() { shutdown = true }
    var needsLateClose: Bool { shutdown && owned != nil && !closeIssued && state != .closed }
    func markCloseIssued() { closeIssued = true }

    var cleanupConfirmed: Bool {
        if state == .closed { return closeIssued }
        if case .failed = state, returned, requested == nil, completion == nil { return true }
        return false
    }
}

final class AirPodsLink: NSObject, IOBluetoothL2CAPChannelDelegate {
    private static let service: BluetoothL2CAPPSM = 0x1001
    // A framework callback can run during an open or close. Never hold this lock across an SDK call.
    private let lock = NSLock()
    private let ownership = AACPChannelOwnership()
    private var device: IOBluetoothDevice?
    private var started = false
    private var observer: OpenObserver?
    private var registration: IOBluetoothUserNotification?

    // Notification delivery is independent of the delegate. It cannot confer ownership.
    private final class OpenObserver: NSObject {
        weak var link: AirPodsLink?
        let trace = AACPChannelTrace()

        @objc func didOpen(_ notification: IOBluetoothUserNotification, channel: IOBluetoothL2CAPChannel) {
            let entered = DispatchTime.now().uptimeNanoseconds
            guard let device = link?.device, channel.device === device,
                  channel.psm == AirPodsLink.service, !channel.isIncoming() else { return }
            record(.notification, channel, at: entered)
        }

        func record(_ kind: AACPChannelTrace.Kind, _ channel: IOBluetoothL2CAPChannel?,
                    at time: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            guard let link else { return }
            let matches = channel.map { ($0.delegate() as AnyObject?) === link }
            trace.record(kind, channel: channel, delegateMatches: matches, at: time)
        }
    }

    func finishTrace() -> [String] {
        guard let registration, let observer else { return [] }
        registration.unregister()
        self.registration = nil
        observer.record(.finished, lock.withLock { ownership.requested as? IOBluetoothL2CAPChannel })
        return observer.trace.details()
    }

    static func permitsStart(_ start: AACPStart, paired: Bool, connected: Bool) -> Bool {
        paired && connected == (start == .connected)
    }

    func start(address: String, start: AACPStart) -> String? {
        guard !started else { return "The channel request was already made." }
        started = true
        guard BluetoothAccess.authorized else { return "Bluetooth access is not authorized." }
        guard Self.validAddress(address) else { return "The selected Bluetooth address is invalid." }
        let devices = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).filter {
            $0.isPaired() && Self.normalize($0.addressString) == address
        }
        guard devices.count == 1, let selected = devices.first else {
            return "The selected paired Bluetooth device was not uniquely available."
        }
        guard Self.permitsStart(start, paired: selected.isPaired(), connected: selected.isConnected()) else {
            let required = start == .connected ? "connected" : "disconnected"
            return "The selected Bluetooth device must be paired and \(required)."
        }
        device = selected
        if start == .connected {
            let observer = OpenObserver()
            observer.link = self
            guard let token = IOBluetoothL2CAPChannel.register(
                forChannelOpenNotifications: observer, selector: #selector(OpenObserver.didOpen(_:channel:)),
                withPSM: Self.service, direction: kIOBluetoothUserNotificationChannelDirectionOutgoing
            ) else { return "The worker could not register for channel notifications." }
            self.observer = observer
            registration = token
        }
        var channel: IOBluetoothL2CAPChannel?
        observer?.record(.request, nil)
        let result = selected.openL2CAPChannelAsync(&channel, withPSM: Self.service, delegate: self)
        observer?.record(.returned, channel)
        lock.withLock { ownership.submitted(channel, status: result) }
        return nil
    }

    var state: AACPLinkState {
        let (state, owned) = lock.withLock { (ownership.state, ownership.owned) }
        guard state == .open, let channel = owned as? IOBluetoothL2CAPChannel else { return state }
        let valid = matches(channel, requireConnected: true)
        return lock.withLock {
            if !valid && ownership.state == .open { ownership.invalidate() }
            return ownership.state
        }
    }

    func closeOwned() -> Bool {
        if device == nil { return true }
        if !lock.withLock({ ownership.shutdown }) {
            observer?.record(.shutdown, lock.withLock { ownership.requested as? IOBluetoothL2CAPChannel })
            lock.withLock { ownership.beginShutdown() }
        }
        closeAfterLateCompletionIfNeeded()
        return lock.withLock { ownership.cleanupConfirmed }
    }

    private func closeAfterLateCompletionIfNeeded() {
        let candidate = lock.withLock { ownership.needsLateClose ? ownership.owned : nil }
        guard let channel = candidate as? IOBluetoothL2CAPChannel else { return }
        let valid = matches(channel, requireConnected: false)
        let issue = lock.withLock {
            guard ownership.needsLateClose else { return false }
            guard valid else { ownership.invalidate(); return false }
            ownership.markCloseIssued()
            return true
        }
        guard issue else { return }
        observer?.record(.closeIssued, channel)
        if channel.close() != 0 { lock.withLock { ownership.invalidate() } }
    }

    func l2capChannelOpenComplete(_ l2capChannel: IOBluetoothL2CAPChannel!, status error: IOReturn) {
        observer?.record(.opened, l2capChannel)
        guard let channel = l2capChannel else { lock.withLock { ownership.invalidate() }; return }
        let valid = matches(channel, requireConnected: true)
        lock.withLock { ownership.opened(channel, status: error, matches: valid) }
        closeAfterLateCompletionIfNeeded()
    }

    func l2capChannelData(_ channel: IOBluetoothL2CAPChannel!, data _: UnsafeMutableRawPointer!, length _: Int) {
        // Delivery alone cannot establish ownership. Never inspect the buffer or its length.
        observer?.trace.record(.firstData, channel: channel, delegateMatches: nil)
    }

    func l2capChannelClosed(_ l2capChannel: IOBluetoothL2CAPChannel!) {
        observer?.record(.closed, l2capChannel)
        lock.withLock {
            guard let channel = l2capChannel else { ownership.invalidate(); return }
            ownership.closed(channel)
        }
    }

    private func matches(_ channel: IOBluetoothL2CAPChannel, requireConnected: Bool) -> Bool {
        guard let device, channel.device === device,
              channel.psm == Self.service, !channel.isIncoming(),
              (channel.delegate() as AnyObject?) === self else { return false }
        return !requireConnected || device.isConnected()
    }

    static func normalize(_ address: String?) -> String? {
        guard let address else { return nil }
        let normalized = address.uppercased().replacingOccurrences(of: ":", with: "-")
        return validAddress(normalized) ? normalized : nil
    }

    static func validAddress(_ address: String) -> Bool {
        let parts = address.split(separator: "-", omittingEmptySubsequences: false)
        return parts.count == 6 && parts.allSatisfy { part in
            part.utf8.count == 2 && part.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) }
        }
    }
}
