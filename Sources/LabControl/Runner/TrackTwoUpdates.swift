#if TRACK_TWO_UPDATES
import Foundation
import Sparkle
import SwiftUI

/// The launcher owns the updater. A worker can only ask to return to Settings.
@MainActor final class TrackTwoUpdates: NSObject, ObservableObject, SPUUpdaterDelegate,
    @preconcurrency SPUStandardUserDriverDelegate {
    enum Access {
        case idle, worker, blocked

        init(mode: TrackTwoHome.Mode, opening: Bool, hasWorker: Bool, quitting: Bool) {
            if opening || quitting || mode == .uncertain {
                self = .blocked
            } else {
                self = hasWorker ? .worker : .idle
            }
        }

        // Scheduled downloads never show UI or request termination.
        func permits(background: Bool) -> Bool {
            self == .idle || (self == .worker && background)
        }
    }

    private let access: () -> Access
    private lazy var updater = SPUUpdater(hostBundle: .main, applicationBundle: .main,
                                         userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: self),
                                         delegate: self)
    private var install: (() -> Void)?
    private var checkObservation: NSKeyValueObservation?
    @Published private(set) var interactive = false
    @Published private(set) var status = ""
    @Published private(set) var available = false
    @Published private(set) var automatic = false

    init(access: @escaping () -> Access) {
        self.access = access
        super.init()
        do {
            try updater.start()
            checkObservation = updater.observe(\.canCheckForUpdates) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.objectWillChange.send() }
            }
            available = true
            automatic = updater.automaticallyChecksForUpdates && updater.automaticallyDownloadsUpdates
        } catch {
            status = "Move Track Two to Applications and open it there to get updates."
        }
    }

    var lastCheck: Date? { updater.lastUpdateCheckDate }
    var canManage: Bool { available && !interactive && access() == .idle }
    var canCheck: Bool { canManage && (install != nil || updater.canCheckForUpdates) }
    var actionTitle: String { install == nil ? "Check for Updates…" : "Install and Restart" }

    func setAutomatic(_ enabled: Bool) {
        guard available, access() == .idle else { return }
        updater.automaticallyChecksForUpdates = enabled
        updater.automaticallyDownloadsUpdates = enabled
        automatic = enabled
    }

    func check() {
        guard canCheck else { return }
        interactive = true
        if let install {
            status = "Restarting Track Two…"
            install()
        } else {
            status = "Checking for updates…"
            updater.checkForUpdates()
        }
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard access().permits(background: updateCheck == .updatesInBackground) else { throw CancellationError() }
        status = "Checking for updates…"
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        guard access().permits(background: updateCheck == .updatesInBackground) else { throw CancellationError() }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        status = "Downloading Track Two \(item.displayVersionString)…"
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock handler: @escaping () -> Void) -> Bool {
        // Sparkle waits for process exit. Only an explicit idle Settings action can restart early.
        install = handler
        status = "Version \(item.displayVersionString) will install when you quit."
        return true
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        interactive && access() == .idle
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        interactive = false
        install = nil
        if let error = error as NSError? {
            status = error.domain == SUSparkleErrorDomain && error.code == SUError.noUpdateError.rawValue
                ? "No updates available for this Mac." : "Could not check for updates. Try again later."
        } else {
            status = ""
        }
    }

    // Menu bar apps must not steal focus for a scheduled reminder, even if an update
    // needs confirmation rather than silent installation. Check for Updates brings it forward.
    var supportsGentleScheduledUpdateReminders: Bool { true }
    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool { false }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        status = "Track Two \(update.displayVersionString) is available."
    }
}
#endif
