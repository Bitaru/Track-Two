import Foundation
@preconcurrency import UserNotifications

struct TrackTwoNoticeIncident {
    private(set) var id: String?
    private(set) var generation = 0
    private(set) var reported = false
    private(set) var panelVisible = false

    mutating func interrupt(id: String, panelVisible: Bool) -> Int? {
        self.panelVisible = panelVisible
        if self.id != id {
            self.id = id
            generation += 1
            reported = false
        }
        return reported || panelVisible ? nil : generation
    }

    mutating func claim(_ generation: Int, optedIn: Bool, allowed: Bool) -> Bool {
        guard self.generation == generation, id != nil, !reported, !panelVisible, optedIn, allowed else {
            return false
        }
        reported = true
        return true
    }

    mutating func clear() {
        id = nil
        reported = false
        generation += 1
    }
}

@MainActor final class TrackTwoNotices: NSObject, UNUserNotificationCenterDelegate {
    private let open: @MainActor () -> Void
    private var incident = TrackTwoNoticeIncident()
    private var pending: Task<Void, Never>?
    private var notificationID: String?

    init(open: @escaping @MainActor () -> Void) {
        self.open = open
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func interrupted(id: String, panelVisible: Bool) {
        if incident.id != nil && incident.id != id { cancel() }
        guard let generation = incident.interrupt(id: id, panelVisible: panelVisible) else {
            pending?.cancel()
            pending = nil
            return
        }
        guard pending == nil else { return }
        pending = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self else { return }
            defer {
                if self.incident.generation == generation { self.pending = nil }
            }
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard !Task.isCancelled else { return }
            let allowed = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
            guard self.incident.claim(generation, optedIn: UserDefaults.standard.bool(
                forKey: TrackTwoPreferences.notificationKey), allowed: allowed) else { return }
            let content = UNMutableNotificationContent()
            content.title = "Sharing interrupted"
            content.body = "Pause your player. Sound may return to speakers. Open Track Two for details."
            let identifier = "track-two-interruption-\(UUID().uuidString)"
            self.notificationID = identifier
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            try? await UNUserNotificationCenter.current().add(request)
            if Task.isCancelled || self.incident.generation != generation {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
            }
        }
    }

    func resolved() { cancel() }

    func cancel() {
        pending?.cancel()
        pending = nil
        incident.clear()
        guard let notificationID else { return }
        self.notificationID = nil
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [notificationID])
        center.removeDeliveredNotifications(withIdentifiers: [notificationID])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.notification.request.identifier.hasPrefix("track-two-interruption-") {
            Task { @MainActor [weak self] in self?.open() }
        }
        completionHandler()
    }
}
