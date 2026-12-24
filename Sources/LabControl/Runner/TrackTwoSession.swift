import AppKit
import ConversationCore
import Foundation

/// One worker owns one pair. Rebuilding the graph never creates another time allowance.
struct TrackTwoSession {
    enum Exit: String, Codable { case stop, changePair, sleep, quit, permissionLost, updates }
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

/// The launcher uses this only for presentation, never as an authorization or audio command.
struct TrackTwoReceipt: Codable {
    let runID: String
    let visible: Bool
    let started: Bool
    let exit: TrackTwoSession.Exit?
    var replacement: Data?

    static let filename = "presentation.json"
    static let reopen = Notification.Name("local.intercom.lab.revealControls")
}

/// Compare ordered stable identities, not encoded JSON or transient device IDs.
struct TrackTwoPair: Equatable {
    let firstInput: String
    let firstOutput: String
    let secondInput: String
    let secondOutput: String

    init?(_ data: Data?) {
        guard let data, let selection = try? JSONDecoder().decode(Selection.self, from: data),
              (try? AACPDiagnostic.validate(selection)) != nil else { return nil }
        firstInput = selection.participantA.inputUID
        firstOutput = selection.participantA.outputUID
        secondInput = selection.participantB.inputUID
        secondOutput = selection.participantB.outputUID
    }
}

@MainActor final class TrackTwoPairGuard {
    private let setup: ListeningSetup
    private let original: TrackTwoPair?
    private var checking = false

    init(setup: ListeningSetup, original: Data?) {
        self.setup = setup
        self.original = TrackTwoPair(original)
    }

    func validated() -> Data? {
        guard !checking else { return nil }
        checking = true
        defer { checking = false }
        return setup.selection()
    }

    func approvalAllowed() -> Bool {
        guard let original, let data = validated() else { return false }
        return TrackTwoPair(data) == original
    }

    func replacement() -> Data? {
        guard let original, let data = validated(), let selected = TrackTwoPair(data),
              selected != original else { return nil }
        return data
    }
}

@MainActor final class TrackTwoActions: NSObject {
    private(set) var started = false
    private(set) var exit: TrackTwoSession.Exit?
    private(set) var replacement: Data?
    private weak var panel: ListeningPanel.State?
    private let settings = TrackTwoSettings()
    private var requesting = false
    private var permissionTask: Task<Void, Never>?
    private var nextPermissionCheck: TimeInterval = 0
    private let read: () throws -> PermissionSnapshot
    private let ask: () async throws -> PermissionSnapshot

    init(read: @escaping () throws -> PermissionSnapshot = PermissionSnapshot.status,
         ask: @escaping () async throws -> PermissionSnapshot = PermissionSnapshot.request) {
        self.read = read
        self.ask = ask
        super.init()
    }

    func bind(_ panel: ListeningPanel.State, run: String) {
        self.panel = panel
        let model = panel.model
        model.dismissPanel = { [weak panel] in panel?.popover.performClose(nil) }
        model.openSettings = { [weak self] in self?.showSettings() }
        model.quitApp = { [weak self] in self?.stop(.quit) }
        model.requestMicrophone = { [weak self] in self?.requestAccess() }
        model.changeConversation = { [weak self] enabled in self?.changeConversation(enabled) }
        let system = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            system.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(suspend),
                                name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(reveal), name: TrackTwoReceipt.reopen, object: run)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAccess),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    func close() {
        permissionTask?.cancel()
        permissionTask = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
        settings.close()
        panel = nil
    }

    func began() { started = true }

    func checkCapture() {
        guard let model = panel?.model, model.phase == .listening, !model.stopped else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if model.approved?.conversation == true, now >= nextPermissionCheck {
            nextPermissionCheck = now + 1
            refreshAccess()
        }
    }

    @objc private func suspend() { stop(.sleep) }

    @objc private func reveal() {
        guard let panel, !panel.closed, !panel.popover.isShown else { return }
        panel.togglePopover()
    }

    func changePair(_ data: Data) {
        guard let model = panel?.model, model.phase == .ready, !model.stopped, exit == nil else { return }
        replacement = data
        model.conversation = false
        stop(.changePair)
    }

    func stop(_ reason: TrackTwoSession.Exit) {
        permissionTask?.cancel()
        permissionTask = nil
        if exit == nil || reason == .quit {
            exit = reason
            if reason != .changePair { replacement = nil }
        }
        panel?.model.stop()
    }

    private func showSettings() {
        #if TRACK_TWO_UPDATES
        settings.manageUpdates = { [weak self] in
            guard let self, let model = self.panel?.model, model.phase == .ready,
                  !self.started, !model.stopped, self.exit == nil else { return }
            self.stop(.updates)
        }
        #endif
        settings.show(model: panel?.model) { [weak self] in self?.stop(.quit) }
    }

    @objc private func refreshAccess() {
        guard let model = panel?.model, !model.stopped, !requesting else { return }
        let status = (try? read().status) ?? .unknown
        if model.microphoneStatus != status { model.microphoneStatus = status }
        if status != .authorized {
            model.conversation = false
            if model.approved?.conversation == true { stop(.permissionLost) }
        }
    }

    private func requestAccess() {
        guard let model = panel?.model, !model.stopped, !requesting,
              model.microphoneStatus == .notDetermined else { return }
        requesting = true
        model.requestingMicrophone = true
        permissionTask = Task { [weak self, weak model] in
            guard let self, let model else { return }
            let status = (try? await self.ask().status) ?? .unknown
            guard !Task.isCancelled else { return }
            self.permissionTask = nil
            self.requesting = false
            guard self.panel != nil, !model.stopped else { return }
            model.requestingMicrophone = false
            model.microphoneStatus = status == .notDetermined ? .unknown : status
            self.reveal()
        }
    }

    private func changeConversation(_ enabled: Bool) {
        guard let panel, panel.model.phase == .listening, !panel.model.stopped,
              let choice = panel.model.approved else { return }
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
