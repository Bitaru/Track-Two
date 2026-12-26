import AppKit
import Carbon
import ConversationCore
@preconcurrency import CoreBluetooth
import Foundation
import SwiftUI

/// The launcher owns the presentation; only an admitted worker owns audio.
@MainActor final class TrackTwoApp: NSObject, ObservableObject {
    struct StartRequest: Sendable {
        let directory: URL
        let pair: Data
        let duration: ListeningDuration
        let start: TrackTwoStart
        let cancellation: TrackTwoCancellation
    }

    typealias Launch = @MainActor (
        StartRequest, @escaping @Sendable (TrackTwoSessionChannel) -> Void
    ) async -> Result<RunResult, Error>

    private final class Session {
        let request: StartRequest
        var channel: TrackTwoSessionChannel?
        var lastCommand: TrackTwoSessionChannel.Command?
        var lastStatus: TrackTwoSessionChannel.Status?
        var pendingMode: TrackTwoSessionChannel.ModeRequest?
        var stop: TrackTwoSession.Exit?
        var monitor: Task<Void, Never>?

        init(_ request: StartRequest) { self.request = request }
    }

    private let defaults: UserDefaults
    private let readPermission: @MainActor () throws -> PermissionSnapshot
    private let microphone: TrackTwoMicrophoneIntent
    private let launch: Launch
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private let settings = TrackTwoSettings()
    private var notices: TrackTwoNotices?
    private var selection: Data?
    private var recoveryPair: Data?
    private var current: Session?
    private var quitting = false
    private var opening = false
    private var announcedStatus: String?
    #if TRACK_TWO_UPDATES
    private lazy var updates = TrackTwoUpdates { [weak self] in
        guard let self else { return .blocked }
        return .init(mode: self.mode, opening: self.opening,
                     hasWorker: self.current != nil || self.bluetooth != nil, quitting: self.quitting)
    }
    #endif
    let setup: ListeningSetup
    @Published private var bluetooth: TrackTwoCancellation?
    @Published private(set) var model: ListeningModel?
    @Published private(set) var mode = TrackTwoHome.Mode.idle
    @Published private(set) var message = ""
    @Published fileprivate private(set) var panelHeight: CGFloat?

    init(
        defaults: UserDefaults = .standard, loadInventory: @escaping () throws -> [Endpoint] = inventory,
        readPermission: @escaping @MainActor () throws -> PermissionSnapshot = PermissionSnapshot.status,
        askPermission: @escaping @MainActor () async throws -> PermissionSnapshot = PermissionSnapshot.request,
        launch: @escaping Launch = { request, channel in
            await Task.detached(priority: .userInitiated) {
                try Controller.run(command: "listen", directory: request.directory, duration: request.duration.rawValue,
                                   selectionJSON: request.pair, client: .trackTwo(request.cancellation),
                                   trackTwoStart: request.start, onSession: channel).result
            }.result
        }
    ) {
        self.defaults = defaults
        self.readPermission = readPermission
        self.microphone = TrackTwoMicrophoneIntent(read: readPermission, ask: askPermission)
        self.launch = launch
        self.setup = ListeningSetup(defaults: defaults, loadInventory: loadInventory)
        super.init()
        setup.onChange = { [weak self] in self?.setupChanged() }
        setupChanged()
    }

    static func run() -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let coordinator = TrackTwoApp()
        app.delegate = coordinator
        withExtendedLifetime(coordinator) { app.run() }
        return 0
    }

    private func installMenu() {
        let menu = NSMenu()
        let item = NSMenuItem()
        let appMenu = NSMenu()
        let preferences = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        preferences.target = self
        appMenu.addItem(preferences)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Track Two", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = appMenu
        menu.addItem(item)
        NSApp.mainMenu = menu
    }

    private func installItem() {
        let icon = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item = icon
        icon.button?.target = self
        icon.button?.action = #selector(toggle)
        updateStatusItem()
    }

    private func updateStatusItem() {
        guard let button = item?.button else { return }
        let status: (symbol: String?, description: String)
        if mode.needsAttention && current == nil {
            status = ("exclamationmark.triangle", "Track Two needs attention. Open controls.")
        } else if let model {
            status = ListeningPanel.State.status(for: model, popoverShown: popover.isShown,
                                                 validPair: setup.canContinue)
        } else {
            status = (nil, "Track Two. Open controls.")
        }
        button.image = status.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            ?? TrackTwoIcon.menuBar
        button.toolTip = status.description
        button.setAccessibilityLabel(status.description)
        if popover.isShown, let window = popover.contentViewController?.view.window {
            let previous = announcedStatus
            announcedStatus = status.description
            if previous != nil && previous != status.description {
                NSAccessibility.post(element: window, notification: .announcementRequested,
                                     userInfo: [.announcement: status.description,
                                                .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
        }
    }

    @objc private func toggle() {
        if popover.isShown { dismiss() } else { reveal() }
    }

    private func reveal() {
        guard !quitting, let button = item?.button else { return }
        #if TRACK_TWO_UPDATES
        if updates.interactive { showSettings(); return }
        #endif
        notices?.cancel()
        refresh()
        if let screen = button.window?.screen {
            let height = max(240, screen.visibleFrame.height - 70)
            if panelHeight != height { panelHeight = height }
        }
        if popover.contentViewController == nil {
            let hosting = NSHostingController(rootView: TrackTwoAppPanel(app: self, setup: setup))
            hosting.sizingOptions = [.preferredContentSize]
            popover.contentViewController = hosting
        }
        if !popover.isShown { popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
    }

    func refresh() {
        if current == nil { setup.refresh() }
        refreshPermission()
        updateStatusItem()
    }

    private func dismiss() { popover.performClose(nil) }

    @objc private func showSettings() {
        dismiss()
        settings.show(model: model) { NSApp.terminate(nil) }
    }

    @objc private func suspend() {
        microphone.cancel()
        if current == nil { model?.conversation = false }
        stop(.sleep)
    }

    private func setupChanged() {
        guard current == nil else { return }
        let assigned = setup.assignedSelection()
        if let recoveryPair, let assigned, assigned != recoveryPair, mode != .uncertain {
            self.recoveryPair = nil
            mode = .idle
            message = ""
            notices?.resolved()
        }
        let pair = setup.canContinue ? assigned : nil
        let supportsConversation = setup.supportsConversation
        guard pair != selection || supportsConversation != (model?.supportsConversation ?? false) else { return }
        microphone.cancel()
        selection = pair
        guard let pair, let first = setup.firstChoice, let second = setup.secondChoice else {
            model = nil
            settings.setListeningModel(nil)
            updateStatusItem()
            return
        }
        let model = ListeningModel(nameA: setup.label(for: first), nameB: setup.label(for: second),
                                   microphoneStatus: permissionStatus(), defaults: defaults,
                                   maximumDuration: .standalone, pairKey: RunStore.digest(pair),
                                   supportsConversation: supportsConversation)
        model.openSettings = { [weak self] in self?.showSettings() }
        model.dismissPanel = { [weak self] in self?.dismiss() }
        model.startSharing = { [weak self] in self?.startSharing() }
        model.quitApp = { NSApp.terminate(nil) }
        model.cancelMicrophoneRequest = { [weak self] in self?.cancelMicrophoneRequest() }
        model.requestMicrophone = { [weak self] in self?.requestConversation(true) }
        model.changeConversation = { [weak self] in self?.requestConversation($0) }
        model.statusChanged = { [weak self] in self?.updateStatusItem() }
        model.playbackChanged = { [weak self] _, stopped in
            if stopped { self?.stop(.stop) }
        }
        self.model = model
        settings.setListeningModel(model)
        updateStatusItem()
    }

    private func permissionStatus() -> PermissionSnapshot.Status {
        (try? readPermission().status) ?? .unknown
    }

    private func refreshPermission() {
        guard current == nil, let model, !model.stopped, !model.requestingMicrophone else { return }
        let status = permissionStatus()
        if status != model.microphoneStatus { model.microphoneStatus = status }
        if model.phase == .ready && status != .authorized { model.conversation = false }
    }

    func requestConversation(_ enabled: Bool) {
        guard let model, !model.stopped, !quitting, !enabled || model.supportsConversation,
              mode == .idle, model.phase == .ready || model.phase == .listening else { return }
        if !enabled && model.requestingMicrophone {
            cancelMicrophoneRequest()
            return
        }
        guard !model.requestingMicrophone, model.changingConversation == nil else { return }
        model.conversationChangeRejected = false
        if let current {
            guard current.stop == nil, current.channel != nil,
                  current.pendingMode == nil, model.approved?.conversation != enabled else { return }
            current.pendingMode = .init(id: UUID(), enabled: enabled)
            model.changingConversation = enabled
            synchronize(current)
            return
        }
        if !enabled {
            model.conversation = false
            return
        }
        refreshPermission()
        if model.microphoneAllowed {
            model.conversation = true
        } else if model.microphoneStatus == .notDetermined, let pair = selection, setup.canContinue {
            microphone.request(for: model, isCurrent: { [weak self, weak model] in
                guard let self, let model else { return false }
                self.setup.refresh()
                return !self.quitting && self.mode == .idle && self.model === model && self.selection == pair
                    && self.current == nil && model.phase == .ready
            }, resolved: { [weak model] allowed in
                if allowed { model?.conversation = true }
            })
        }
    }

    private func cancelMicrophoneRequest() {
        microphone.cancel()
        guard let current, let model, model.requestingMicrophone else { return }
        current.pendingMode = nil
        model.requestingMicrophone = false
        model.changingConversation = nil
        synchronize(current)
    }

    private var canRequestStart: Bool {
        guard current == nil, bluetooth == nil, !quitting, !opening, mode != .uncertain else { return false }
        #if TRACK_TWO_UPDATES
        if updates.interactive { return false }
        #endif
        return true
    }

    /// The only command that launches an audio worker. Recovery uses the same preflight.
    func startSharing() {
        guard canRequestStart, let model, model.canStart else { return }
        opening = true
        defer { opening = false }
        let requestedConversation = mode == .idle && model.conversation
        guard let fresh = setup.selection(), fresh == selection, self.model === model,
              let first = setup.firstChoice, let second = setup.secondChoice else { return }
        refreshPermission()
        if requestedConversation && !model.microphoneAllowed { return }
        model.conversation = requestedConversation
        model.freezeNames(setup.label(for: first), setup.label(for: second))
        model.refreshDucking()
        model.start()
        guard let choice = model.approved else { return }
        microphone.cancel()
        let request = StartRequest(directory: TrackTwoRunDirectory.newURL(), pair: fresh, duration: choice.duration,
                                   start: TrackTwoStart(conversation: choice.conversation, mix: model.mix),
                                   cancellation: TrackTwoCancellation())
        current = Session(request)
        recoveryPair = nil
        mode = .idle
        message = ""
        notices?.resolved()
        updateStatusItem()
        let runReady: @Sendable (TrackTwoSessionChannel) -> Void = { [weak self, directory = request.directory] channel in
            Task { @MainActor in self?.attach(channel, to: directory) }
        }
        Task { [weak self, launch] in
            let result = await launch(request, runReady)
            self?.returned(result, directory: request.directory)
        }
    }

    private func attach(_ channel: TrackTwoSessionChannel, to directory: URL) {
        guard let current, current.request.directory == directory else { return }
        current.channel = channel
        current.monitor = Task { [weak self, weak current] in
            while !Task.isCancelled {
                guard let self, let current, self.current === current else { return }
                self.synchronize(current)
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            }
        }
    }

    private func synchronize(_ session: Session) {
        guard session.stop == nil, let channel = session.channel, let model, !model.stopped else { return }
        if let status = channel.readStatus(), status != session.lastStatus {
            session.lastStatus = status
            if status.stopping {
                microphone.cancel()
                session.pendingMode = nil
                model.requestingMicrophone = false
                // The worker is already closing (for example after permission revocation).
                session.stop = .stop
                model.stop()
                return
            }
            if status.started, let choice = model.approved {
                if choice.conversation != status.conversation {
                    model.reconfigure(.init(source: choice.source, conversation: status.conversation,
                                            duration: choice.duration))
                }
                if model.phase != .listening { model.phase = .listening }
            }
            if let permission = status.microphoneStatus, permission != model.microphoneStatus {
                model.microphoneStatus = permission
            }
            if let pending = session.pendingMode, pending.id == status.acknowledgedMode {
                model.conversationChangeRejected = status.rejectedMode == pending.id && model.microphoneAllowed
                session.pendingMode = nil
            }
            let requesting = session.pendingMode.map { $0.id == status.permissionRequest } ?? false
            if model.requestingMicrophone != requesting { model.requestingMicrophone = requesting }
            let changing = status.changing ?? (requesting ? nil : session.pendingMode?.enabled)
            if model.changingConversation != changing { model.changingConversation = changing }
        }
        let command = TrackTwoSessionChannel.Command(mix: model.mix, mode: session.pendingMode)
        if command != session.lastCommand {
            do {
                try channel.publishCommand(command)
                session.lastCommand = command
            } catch {
                // A failed live control write must not leave the UI claiming an applied change.
                stop(.stop)
            }
        }
    }

    func stop(_ reason: TrackTwoSession.Exit) {
        microphone.cancel()
        guard let current, current.stop == nil else { return }
        current.stop = reason
        current.pendingMode = nil
        model?.requestingMicrophone = false
        model?.stop()
        current.request.cancellation.cancel()
    }

    private func returned(_ result: Result<RunResult, Error>, directory: URL) {
        guard let session = current, session.request.directory == directory else { return }
        let receiptURL = directory.appendingPathComponent(TrackTwoReceipt.filename)
        let receipt = (try? Data(contentsOf: receiptURL)).flatMap {
            try? JSONDecoder().decode(TrackTwoReceipt.self, from: $0)
        }
        session.monitor?.cancel()
        session.request.cancellation.cleanup()
        current = nil
        microphone.cancel()
        if quitting { NSApp.reply(toApplicationShouldTerminate: true); return }
        let visible = popover.isShown
        switch result {
        case .failure(is CancellationError):
            // Cancellation won at arm(), before this request could launch a worker.
            mode = session.stop == .sleep ? .resume : .idle
            message = ""
        case .failure(let error):
            let busy = error is HardwareLease.Problem
            let missing = error is Selection.Problem
            mode = busy || missing ? .blocked : .uncertain
            message = busy ? ListeningSelection.Feedback.busy
                : (missing ? ListeningSelection.Feedback.reconnect : Controller.listenReleaseFailure)
            if mode == .uncertain { notices?.interrupted(id: directory.lastPathComponent, panelVisible: visible) }
        case .success(let result):
            let status = TrackTwoReturn(result: result, receipt: receipt,
                                        stopRequested: session.stop, wasActive: session.lastStatus?.started == true)
            mode = status.mode
            message = status.message
            if mode == .stopped {
                if result.outcome == .passed, session.stop == nil {
                    mode = .resume
                    message = session.request.duration == .trial
                        ? "The session ended. Sharing is stopped." : "The 3-hour session ended. Sharing is stopped."
                } else {
                    mode = .idle
                }
            }
            if status.notice { notices?.interrupted(id: result.runID, panelVisible: visible) }
        }
        recoveryPair = mode == .idle ? nil : session.request.pair
        model?.resetForReady()
        refresh()
    }

    private func allowBluetooth() {
        guard canRequestStart, message == ListeningSelection.Feedback.bluetoothPermission,
              CBManager.authorization == .notDetermined else { return }
        let cancellation = TrackTwoCancellation()
        let directory = TrackTwoRunDirectory.newURL()
        bluetooth = cancellation
        Task {
            let result = await Task.detached {
                try Controller.run(command: "bluetooth-authorize", directory: directory, duration: 1,
                                   client: .trackTwo(cancellation)).result.outcome
            }.result
            cancellation.cleanup()
            bluetooth = nil
            if quitting { NSApp.reply(toApplicationShouldTerminate: true); return }
            if case .success(.passed) = result, BluetoothAccess.authorized {
                mode = .retry
                message = "Bluetooth access is allowed. Sharing is still stopped."
            } else if CBManager.authorization == .restricted {
                message = "Ask your administrator to allow Bluetooth access."
            } else if CBManager.authorization != .denied {
                message = "Bluetooth access is unavailable. Reconnect both pairs in Bluetooth Settings."
            }
            refresh()
        }
    }

    fileprivate var showsReady: Bool { current != nil || (mode == .idle && setup.canContinue) }

    fileprivate var home: TrackTwoHome {
        let canRequestBluetooth = message == ListeningSelection.Feedback.bluetoothPermission
            && CBManager.authorization == .notDetermined
        return TrackTwoHome(
            mode: mode, setup: setup, message: message, open: { [weak self] in self?.startSharing() },
            settings: { [weak self] in self?.showSettings() }, dismiss: { [weak self] in self?.dismiss() },
            quit: { NSApp.terminate(nil) },
            bluetooth: canRequestBluetooth ? { [weak self] in self?.allowBluetooth() } : nil,
            permissionPending: bluetooth != nil,
            review: message == ListeningSelection.Feedback.microphonePermission ? { [weak self] in
                self?.mode = .idle
                self?.message = ""
                self?.refresh()
            } : nil, canShare: model?.macAudioAvailable == true)
    }
}

extension TrackTwoApp: NSApplicationDelegate, NSPopoverDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        installItem()
        installMenu()
        notices = TrackTwoNotices { [weak self] in self?.reveal() }
        #if TRACK_TWO_UPDATES
        settings.updates = updates
        #endif
        let system = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            system.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(suspend), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        let event = NSAppleEventManager.shared().currentAppleEvent
        let launch = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        if launch == DescType(keyAELaunchedAsLogInItem) { return }
        DispatchQueue.main.async { [weak self] in self?.reveal() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reveal()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) { refreshPermission() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        notices?.cancel()
        microphone.cancel()
        guard current != nil || bluetooth != nil else { return .terminateNow }
        quitting = true
        stop(.quit)
        bluetooth?.cancel()
        return .terminateLater
    }

    func popoverDidShow(_ notification: Notification) { updateStatusItem() }
    func popoverDidClose(_ notification: Notification) {
        announcedStatus = nil
        updateStatusItem()
    }
}

private struct TrackTwoAppPanel: View {
    @ObservedObject var app: TrackTwoApp
    @ObservedObject var setup: ListeningSetup

    var body: some View {
        Group {
            if app.showsReady, let model = app.model {
                ListeningView(model: model, setup: setup)
            } else {
                app.home
            }
        }
        .environment(\.trackTwoPanelHeight, app.panelHeight)
    }
}

