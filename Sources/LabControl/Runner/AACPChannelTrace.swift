import Foundation

final class AACPChannelTrace {
    enum Kind: String {
        case request, returned, notification, opened, firstData, shutdown, closeIssued, closed, finished
    }

    private struct Event {
        let kind: Kind
        let time: UInt64
        let present: Bool
        let delegateMatches: Bool?
        var matches: Bool?
        weak var pendingChannel: AnyObject?
    }

    private let lock = NSLock()
    private let capacity = 16
    private var events: [Event] = []
    private var requestTime: UInt64?
    private weak var returnedChannel: AnyObject?
    private var hasReturned = false
    private var sawData = false
    private var overflow = false

    init() {
        events.reserveCapacity(capacity)
    }

    func record(_ kind: Kind, channel: AnyObject?, delegateMatches: Bool?,
                at time: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.withLock {
            // Reserve trace space for shutdown and close even if the service streams data.
            if kind == .firstData {
                guard !sawData else { return }
                sawData = true
            }
            if kind == .request && requestTime == nil {
                requestTime = time
            }
            if kind == .returned && !hasReturned {
                hasReturned = true
                returnedChannel = channel
                if let channel {
                    for index in events.indices where events[index].present && events[index].matches == nil {
                        if let pending = events[index].pendingChannel {
                            events[index].matches = pending === channel
                        }
                        events[index].pendingChannel = nil
                    }
                }
            }
            guard events.count < capacity else {
                overflow = true
                return
            }
            let matches: Bool?
            if hasReturned, let channel, let returnedChannel {
                matches = channel === returnedChannel
            } else {
                matches = nil
            }
            events.append(Event(kind: kind, time: time, present: channel != nil,
                                delegateMatches: delegateMatches, matches: matches,
                                pendingChannel: hasReturned ? nil : channel))
        }
    }

    func details() -> [String] {
        let snapshot = lock.withLock { (events, requestTime, overflow) }
        func flag(_ value: Bool?) -> String {
            value.map { $0 ? "true" : "false" } ?? "unknown"
        }
        var details = snapshot.0.map { event in
            let elapsed: String
            if let requestTime = snapshot.1 {
                if event.time >= requestTime {
                    elapsed = String((event.time - requestTime) / 1_000)
                } else {
                    elapsed = "-\((requestTime - event.time) / 1_000)"
                }
            } else {
                elapsed = "unknown"
            }
            return "kind=\(event.kind.rawValue) elapsed_us=\(elapsed) present=\(event.present) "
                + "matches_returned=\(flag(event.matches)) delegate_matches=\(flag(event.delegateMatches))"
        }
        if snapshot.2 {
            details.append("overflow=true")
        }
        return details
    }
}
