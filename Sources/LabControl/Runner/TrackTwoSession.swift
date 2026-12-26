import AppKit
import ConversationCore
import Foundation

/// One worker owns one pair. Rebuilding the graph never creates another time allowance.
struct TrackTwoSession {
    enum Exit: String, Codable { case stop, sleep, quit, permissionLost }
    private(set) var end: TimeInterval?
    private(set) var requested: Bool?
    private(set) var exit: Exit?

    mutating func started(at now: TimeInterval, duration: ListeningDuration) {
        if end == nil { end = now + duration.rawValue }
    }

    mutating func request(_ enabled: Bool, current: Bool, allowed: Bool) -> Bool {
        guard end != nil, exit == nil, requested == nil, current != enabled, !enabled || allowed else { return false }
        requested = enabled
        return true
    }

    mutating func stop(_ reason: Exit) {
        requested = nil
        if exit == nil || reason == .quit { exit = reason }
    }

    mutating func next(afterCleanRelease: Bool, at now: TimeInterval, allowed: Bool) -> Bool? {
        defer { requested = nil }
        guard let requested, let end, now < end, afterCleanRelease, exit == nil,
              !requested || allowed else { return nil }
        return requested
    }
}

/// Presentation only. The controller's verified final result establishes release.
struct TrackTwoReceipt: Codable {
    let runID: String
    let started: Bool
    let exit: TrackTwoSession.Exit?

    static let filename = "presentation.json"
}

@MainActor final class TrackTwoActions: NSObject {
    private(set) var started = false
    private(set) var exit: TrackTwoSession.Exit?
    private weak var panel: ListeningPanel.State?
    private lazy var settings = TrackTwoSettings()
    let microphone: TrackTwoMicrophoneIntent
    private let read: @MainActor () throws -> PermissionSnapshot
    private var nextPermissionCheck: TimeInterval = 0

    init(read: @escaping @MainActor () throws -> PermissionSnapshot = PermissionSnapshot.status,
         ask: @escaping @MainActor () async throws -> PermissionSnapshot = PermissionSnapshot.request) {
        self.read = read
        microphone = TrackTwoMicrophoneIntent(read: read, ask: ask)
        super.init()
    }

    func bind(_ panel: ListeningPanel.State) {
        self.panel = panel
        let model = panel.model
        if panel.channel == nil {
            model.dismissPanel = { [weak panel] in panel?.popover.performClose(nil) }
            model.openSettings = { [weak self] in self?.showSettings() }
            model.quitApp = { [weak self] in self?.stop(.quit) }
            model.requestMicrophone = { [weak self] in self?.requestAccess() }
            model.cancelMicrophoneRequest = { [weak self] in self?.microphone.cancel() }
            model.changeConversation = { [weak self] enabled in self?.changeConversation(enabled) }
        }
        let system = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            system.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(suspend), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAccess),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    func close() {
        microphone.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
        if panel?.channel == nil { settings.close() }
        panel = nil
    }

    func began() { started = true }

    func microphoneStatus() -> PermissionSnapshot.Status { (try? read().status) ?? .unknown }

    func checkCapture() {
        guard let panel, !panel.model.stopped,
              panel.model.approved?.conversation == true || panel.model.changingConversation == true
                || (panel.channel != nil && panel.model.phase == .listening) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextPermissionCheck {
            nextPermissionCheck = now + 1
            refreshAccess()
        }
    }

    @objc private func suspend() { stop(.sleep) }

    func stop(_ reason: TrackTwoSession.Exit) {
        microphone.cancel()
        if exit == nil || reason == .quit { exit = reason }
        panel?.model.stop()
    }

    private func showSettings() {
        settings.show(model: panel?.model) { [weak self] in self?.stop(.quit) }
    }

    @objc private func refreshAccess() {
        guard let model = panel?.model, !model.stopped, !model.requestingMicrophone else { return }
        let status = microphoneStatus()
        if model.microphoneStatus != status { model.microphoneStatus = status }
        if status != .authorized {
            model.conversation = false
            if model.approved?.conversation == true || model.changingConversation == true {
                stop(.permissionLost)
            }
        }
    }

    private func requestAccess() {
        guard let panel else { return }
        let phase = panel.model.phase
        microphone.request(for: panel.model, isCurrent: { [weak self, weak panel] in
            guard let self, let panel else { return false }
            return self.panel === panel && panel.model.phase == phase
        }, resolved: { [weak self, weak panel] allowed in
            guard allowed, let self, let panel else { return }
            if phase == .ready {
                panel.model.conversation = true
            } else {
                self.changeConversation(true)
            }
        })
    }

    private func changeConversation(_ enabled: Bool) {
        guard let panel, panel.model.phase == .listening, !panel.model.stopped,
              !enabled || panel.model.supportsConversation, let choice = panel.model.approved else { return }
        if enabled {
            refreshAccess()
            if !panel.model.microphoneAllowed {
                if panel.model.microphoneStatus == .notDetermined { requestAccess() } else { showSettings() }
                return
            }
        }
        guard !panel.model.stopped, panel.requestMode?(enabled, choice.conversation) == true else { return }
        panel.model.changingConversation = enabled
        panel.model.phase = .preparing
    }
}

/// Cancellation may arrive before the run directory exists or after a worker owns it.
final class TrackTwoCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var owned: TrackTwoRunDirectory?
    private enum WorkerState {
        case notLaunched, launching
        case admitted(terminated: @Sendable () -> Bool)
    }
    private var workerState = WorkerState.notLaunched
    private var cancelled = false

    func arm(directory: URL) throws {
        try lock.withLock {
            owned = TrackTwoRunDirectory(directory)
            workerState = .notLaunched
            guard !cancelled else { throw CancellationError() }
            guard owned != nil else { throw RunContractError.invalidPath }
        }
    }

    func launching() { lock.withLock { workerState = .launching } }

    func admitted(terminated: @escaping @Sendable () -> Bool) {
        lock.withLock { workerState = .admitted(terminated: terminated) }
    }

    func cleanup() {
        let (run, state) = lock.withLock {
            defer { owned = nil; workerState = .notLaunched }
            return (owned, workerState)
        }
        guard let run else { return }
        switch state {
        case .notLaunched: run.removeIfUnchanged()
        case .launching: break // No confirmed worker identity.
        case .admitted(let terminated):
            if terminated() {
                run.removeIfUnchanged()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    if terminated() { run.removeIfUnchanged() }
                }
            }
        }
    }

    func cancel() {
        let target = lock.withLock {
            cancelled = true
            return owned?.url
        }
        if let target { try? Controller.cancel(directory: target) }
    }
}

struct TrackTwoReturn {
    let mode: TrackTwoHome.Mode
    let message: String
    let notice: Bool

    init(result: RunResult, receipt: TrackTwoReceipt?, stopRequested: TrackTwoSession.Exit? = nil,
         wasActive: Bool = false) {
        typealias Feedback = ListeningSelection.Feedback
        let receipt = receipt?.runID == result.runID ? receipt : nil
        let started = receipt?.started == true || wasActive
        let clean = result.complete && (result.outcome == .passed || result.outcome == .cancelled)
        let expired = result.limitations.contains(Feedback.startTimeout)
        let unsafeMessage = result.limitations.contains(where: { $0.hasSuffix(Feedback.releaseWarning) })
            ? Feedback.releaseRecovery
            : result.limitations.first {
                [Feedback.cleanup, Feedback.unsafe, Controller.listenReleaseFailure].contains($0)
            }
        let failure = Feedback.message(for: result.limitations)
        let exit = receipt?.exit ?? stopRequested
        if !result.complete || unsafeMessage != nil {
            mode = .uncertain
            message = unsafeMessage ?? Controller.listenReleaseFailure
            notice = true
        } else if clean && exit == .sleep {
            mode = .resume
            message = "Start sharing when you’re ready."
            notice = false
        } else if exit == .permissionLost {
            mode = started ? .interrupted : .blocked
            message = Feedback.microphonePermission
            notice = started
        } else if expired {
            mode = .retry
            message = Feedback.startTimeoutRecovery
            notice = false
        } else if !clean {
            mode = started ? .interrupted : .blocked
            message = failure
            notice = started
        } else {
            mode = .stopped
            message = ""
            notice = false
        }
    }
}
