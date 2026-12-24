import AppKit
import Carbon
import ConversationCore
@preconcurrency import CoreBluetooth
import Foundation
import SwiftUI

/// The launcher owns idle UI. A single signed worker owns the mixer and all active routes.
@MainActor final class TrackTwoApp: NSObject, NSApplicationDelegate {
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private let settings = TrackTwoSettings()
    private lazy var notices = TrackTwoNotices { [weak self] in self?.reveal() }
    private var pair = UserDefaults.standard.data(forKey: "listeningHeadsets")
    private var current: URL?
    private var quitting = false
    private var opening = false
    #if TRACK_TWO_UPDATES
    private lazy var updates = TrackTwoUpdates { [weak self] in
        guard let self else { return .blocked }
        return .init(mode: self.mode, opening: self.opening, hasWorker: self.current != nil, quitting: self.quitting)
    }
    #endif
    private lazy var setup: ListeningSetup = {
        let setup = ListeningSetup(loadInventory: inventory)
        setup.restore(pair)
        setup.onChange = { [weak self] in self?.scheduleAutomaticOpen() }
        return setup
    }()
    private let cancellation = TrackTwoCancellation()
    private var mode = TrackTwoHome.Mode.idle
    private var message = ""

    static func run() -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let coordinator = TrackTwoApp()
        app.delegate = coordinator
        withExtendedLifetime(coordinator) { app.run() }
        return 0
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        popover.behavior = .transient
        installItem()
        _ = notices
        #if TRACK_TWO_UPDATES
        settings.updates = updates
        #endif
        let event = NSAppleEventManager.shared().currentAppleEvent
        let launch = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        if launch == DescType(keyAELaunchedAsLogInItem) { return }
        DispatchQueue.main.async { [weak self] in self?.reveal() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reveal()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        notices.cancel()
        guard current != nil else { return .terminateNow }
        quitting = true
        cancellation.cancel()
        return .terminateLater
    }

    private func installItem() {
        let icon = item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item = icon
        let warning = mode.needsAttention
        let label = warning ? "Track Two needs attention. Open controls." : "Track Two. Open controls."
        icon.button?.image = warning
            ? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: label)
            : TrackTwoIcon.menuBar
        icon.button?.toolTip = label
        icon.button?.setAccessibilityLabel(label)
        icon.button?.target = self
        icon.button?.action = #selector(toggle)
    }

    @objc private func toggle() {
        if popover.isShown { popover.performClose(nil) } else { reveal() }
    }

    private func reveal() {
        guard !quitting else { return }
        if let current {
            DistributedNotificationCenter.default().postNotificationName(
                TrackTwoReceipt.reopen, object: current.lastPathComponent, userInfo: nil, deliverImmediately: true)
            return
        }
        guard let button = item?.button else { return }
        #if TRACK_TWO_UPDATES
        if updates.interactive { showSettings(); return }
        #endif
        notices.cancel()
        setup.refresh()
        if TrackTwoLaunchPolicy.openDirectly(mode: mode, visible: true, valid: setup.canContinue) {
            openControls()
            if current != nil { return }
        }
        let home = TrackTwoHome(
            mode: mode, setup: setup,
            message: message, open: { [weak self] in self?.openControls() },
            settings: { [weak self] in self?.showSettings() },
            dismiss: { [weak self] in self?.popover.performClose(nil) }, quit: { NSApp.terminate(nil) },
            bluetooth: bluetoothAction)
        popover.contentViewController = NSHostingController(rootView: home)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        scheduleAutomaticOpen()
    }

    private func scheduleAutomaticOpen() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown, self.mode == .idle, self.current == nil,
                  !self.quitting, !self.opening, self.setup.canContinue else { return }
            self.openControls()
        }
    }

    private var bluetoothAction: (() -> Void)? {
        guard message == ListeningSelection.Feedback.bluetoothPermission,
              CBManager.authorization == .notDetermined else { return nil }
        return { [weak self] in self?.allowBluetooth() }
    }

    private func allowBluetooth() {
        guard current == nil, !quitting, CBManager.authorization == .notDetermined else { return }
        #if TRACK_TWO_UPDATES
        guard !updates.interactive else { return }
        #endif
        popover.performClose(nil)
        let directory = TrackTwoRunDirectory.newURL()
        current = directory
        Task {
            let result = await Task.detached { [cancellation] in
                try Controller.run(command: "bluetooth-authorize", directory: directory, duration: 1,
                                   client: .trackTwo(cancellation)).result.outcome
            }.result
            cancellation.cleanup()
            current = nil
            if quitting { NSApp.reply(toApplicationShouldTerminate: true); return }
            if case .success(.passed) = result, BluetoothAccess.authorized {
                mode = .idle
                message = "Bluetooth access is allowed. Open the controls when you are ready."
            } else if CBManager.authorization == .restricted {
                message = "Ask your administrator to allow Bluetooth access."
            } else if CBManager.authorization != .denied {
                message = "Bluetooth access is unavailable. Reconnect both pairs in Bluetooth settings."
            }
            installItem()
            reveal()
        }
    }

    private func showSettings() {
        popover.performClose(nil)
        settings.show(model: nil) { NSApp.terminate(nil) }
    }

    private func openControls() {
        guard current == nil, !opening, !quitting, mode != .uncertain else { return }
        #if TRACK_TWO_UPDATES
        guard !updates.interactive else { return }
        #endif
        opening = true
        defer { opening = false }
        guard let pair = setup.selection() else { return }
        self.pair = pair
        UserDefaults.standard.set(pair, forKey: "listeningHeadsets")
        popover.performClose(nil)
        popover.contentViewController = nil
        settings.close()
        notices.cancel()
        if let item { NSStatusBar.system.removeStatusItem(item); self.item = nil }
        let directory = TrackTwoRunDirectory.newURL()
        current = directory
        Task { [weak self, cancellation] in
            let result = await Task.detached(priority: .userInitiated) {
                try Controller.run(command: "listen", directory: directory,
                                   duration: ListeningDuration.standalone.rawValue, selectionJSON: pair,
                                   client: .trackTwo(cancellation)).result
            }.result
            self?.returned(result, directory: directory)
        }
    }

    private func returned(_ result: Result<RunResult, Error>, directory: URL) {
        guard current == directory else { return }
        let url = directory.appendingPathComponent(TrackTwoReceipt.filename)
        let receipt = try? JSONDecoder().decode(TrackTwoReceipt.self, from: Data(contentsOf: url))
        cancellation.cleanup()
        current = nil
        if quitting { NSApp.reply(toApplicationShouldTerminate: true); return }
        switch result {
        case .failure(let error):
            let busy = error is HardwareLease.Problem
            let missing = error is Selection.Problem
            mode = busy || missing ? .blocked : .uncertain
            if busy {
                message = "Another session is using the headphones. Stop that session first."
            } else {
                message = missing ? ListeningSelection.Feedback.reconnect : Controller.listenReleaseFailure
            }
            installItem()
            if mode == .uncertain {
                notices.interrupted(id: directory.lastPathComponent, panelVisible: receipt?.visible == true)
            }
            if receipt?.visible == true || (receipt == nil && mode != .uncertain) { reveal() }
        case .success(let result):
            finish(result, receipt: receipt?.runID == result.runID ? receipt : nil)
        }
    }

    private func finish(_ result: RunResult, receipt: TrackTwoReceipt?) {
        let status = TrackTwoReturn(result: result, receipt: receipt)
        mode = status.mode
        message = status.message
        installItem()
        if status.exit == .quit { NSApp.terminate(nil); return }
        #if TRACK_TWO_UPDATES
        if status.exit == .updates {
            mode = .idle
            showSettings()
            return
        }
        #endif
        if status.exit == .changePair, let replacement = receipt?.replacement,
           let wanted = TrackTwoPair(replacement) {
            setup.restore(replacement)
            if let fresh = setup.selection(), TrackTwoPair(fresh) == wanted {
                pair = fresh
                UserDefaults.standard.set(fresh, forKey: "listeningHeadsets")
                if receipt?.visible == true {
                    mode = .idle
                    openControls()
                    if current == nil {
                        mode = .blocked
                        message = ListeningSelection.Feedback.reconnect
                        installItem()
                        reveal()
                    }
                } else {
                    mode = .retry
                }
            } else {
                mode = .blocked
                message = ListeningSelection.Feedback.reconnect
                installItem()
                if receipt?.visible == true { reveal() }
            }
            return
        }
        if status.notice {
            notices.interrupted(id: result.runID, panelVisible: receipt?.visible == true)
        }
        if status.present { reveal() }
    }
}

struct TrackTwoLaunchPolicy {
    static func openDirectly(mode: TrackTwoHome.Mode, visible: Bool, valid: Bool) -> Bool {
        visible && mode == .idle && valid
    }
}

/// Quit may arrive before the signed request exists. Publish the directory only after creation.
final class TrackTwoCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var owned: TrackTwoRunDirectory?
    private enum WorkerState {
        case notLaunched, launching
        case admitted(terminated: @Sendable () -> Bool)
    }
    private var workerState = WorkerState.notLaunched
    private var quitting = false

    func arm(directory: URL) throws {
        try lock.withLock {
            owned = TrackTwoRunDirectory(directory)
            workerState = .notLaunched
            guard !quitting else { throw CancellationError() }
            guard owned != nil else { throw RunContractError.invalidPath }
        }
    }

    func launching() { lock.withLock { workerState = .launching } }

    func admitted(terminated: @escaping @Sendable () -> Bool) {
        lock.withLock { workerState = .admitted(terminated: terminated) }
    }

    /// Detach the completed invocation before presentation can start another one.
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
            quitting = true
            return owned?.url
        }
        if let target { try? Controller.cancel(directory: target) }
    }
}

struct TrackTwoReturn {
    let mode: TrackTwoHome.Mode
    let message: String
    let exit: TrackTwoSession.Exit?
    let notice: Bool
    let present: Bool

    init(result: RunResult, receipt: TrackTwoReceipt?) {
        typealias Feedback = ListeningSelection.Feedback
        let clean = result.outcome == .passed || result.outcome == .cancelled
        let expired = result.limitations.contains(Feedback.startTimeout)
        let unsafeMessage = result.limitations.contains(where: { $0.hasSuffix(Feedback.releaseWarning) })
            ? Feedback.releaseRecovery
            : result.limitations.first {
                [Feedback.cleanup, Feedback.unsafe, Controller.listenReleaseFailure].contains($0)
            }
        let failure = unsafeMessage ?? Feedback.message(for: result.limitations)
        let unsafe = unsafeMessage != nil
        let invalidHandoff = receipt?.exit == .changePair
            && (receipt?.started != false || TrackTwoPair(receipt?.replacement) == nil)
        let validExit = receipt?.exit != .updates || receipt?.started == false
        exit = clean && !unsafe && !invalidHandoff && validExit ? receipt?.exit : nil
        notice = unsafe || (receipt?.started == true && ((!clean && !expired) || exit == .permissionLost))
        present = exit != .sleep && (receipt?.visible ?? (!expired && !unsafe))
        if unsafe {
            mode = .uncertain
            message = failure
        } else if invalidHandoff {
            mode = .blocked
            message = Feedback.reconnect
        } else if exit == .sleep {
            mode = .resume
            message = ""
        } else if exit == .permissionLost {
            mode = .interrupted
            message = Feedback.microphonePermission
        } else if expired {
            mode = .retry
            message = Feedback.startTimeoutRecovery
        } else if !clean {
            mode = receipt?.started == false ? .blocked : .interrupted
            message = failure
        } else {
            mode = receipt?.started == true ? .stopped : (exit == .changePair ? .idle : .retry)
            message = ""
        }
    }
}
