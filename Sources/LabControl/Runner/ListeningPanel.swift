import AppKit
import ConversationCore
import Foundation
import SwiftUI

final class ListeningPanel: Sendable {
    enum Problem: Error { case mainThreadRequired, graphicalSessionUnavailable }

    struct Identity {
        let pairKey: String
        let run: String
        let selection: Data?
    }

    @MainActor final class State: NSObject {
        let model: ListeningModel
        let setup: ListeningSetup?
        let pairGuard: TrackTwoPairGuard?
        let item: NSStatusItem
        let popover = NSPopover()
        var closed = false
        var lastPopoverShown = false
        let actions = TrackTwoActions()
        var requestMode: ((Bool, Bool) -> Bool)?

        init(
            nameA: String, nameB: String, microphoneStatus: PermissionSnapshot.Status,
            maximumDuration: ListeningDuration, identity: Identity,
            standalone: Bool
        ) throws {
            _ = IdentityPanel.bootstrap
            if standalone {
                let setup = ListeningSetup(loadInventory: inventory)
                setup.restore(identity.selection)
                self.setup = setup
                pairGuard = TrackTwoPairGuard(setup: setup, original: identity.selection)
            } else {
                setup = nil
                pairGuard = nil
            }
            model = ListeningModel(nameA: nameA, nameB: nameB, microphoneStatus: microphoneStatus,
                                   defaults: .standard, maximumDuration: maximumDuration,
                                   pairKey: identity.pairKey,
                                   diagnostics: ProcessInfo.processInfo.environment[ListeningSelection.diagnosticsKey]
                                       == "1")
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            super.init()
            guard let button = item.button else {
                NSStatusBar.system.removeStatusItem(item)
                throw Problem.graphicalSessionUnavailable
            }
            model.statusChanged = { [weak self] in self?.updateStatus() }
            updateStatus()
            button.target = self
            button.action = #selector(togglePopover)
            model.fileSelectionFinished = { [weak self] in
                guard let self, !self.closed, let button = self.item.button else { return }
                self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                self.updateStatus()
            }
            actions.bind(self, run: identity.run)
            setup?.onChange = { [weak self] in self?.setupChanged() }
            model.validateStart = { [weak self] in
                guard let self, !self.closed, let pairGuard = self.pairGuard else { return false }
                let allowed = pairGuard.approvalAllowed()
                if !allowed { self.model.conversation = false }
                return allowed
            }
            if setup == nil { model.validateStart = nil }
            popover.behavior = .transient
            popover.contentViewController = NSHostingController(rootView: ListeningView(model: model, setup: setup))
            try showInitialPopover(button: button)
        }

        private func showInitialPopover(button: NSStatusBarButton) throws {
            let deadline = Date(timeIntervalSinceNow: 1)
            repeat {
                processEvents(until: Date(timeIntervalSinceNow: 0.01))
                guard !model.stopped else { break }
                if item.isVisible && item.button === button && button.superview != nil
                    && button.window?.isVisible == true {
                    if !popover.isShown {
                        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                    }
                    if popover.isShown {
                        updateStatus()
                        return
                    }
                }
            } while Date() < deadline
            close()
            throw Problem.graphicalSessionUnavailable
        }

        func updateStatus() {
            lastPopoverShown = popover.isShown
            let status = Self.status(for: model, popoverShown: lastPopoverShown,
                                     validPair: setup?.canContinue ?? true)
            item.button?.image = status.symbol.flatMap {
                NSImage(systemSymbolName: $0, accessibilityDescription: status.description)
            } ?? TrackTwoIcon.menuBar
            item.button?.setAccessibilityLabel(status.description)
            item.button?.toolTip = status.description
        }

        @objc func togglePopover() {
            guard !closed, let button = item.button else { return }
            if popover.isShown {
                popover.performClose(nil)
            } else {
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            }
            updateStatus()
        }

        func processEvents(until deadline: Date) {
            for _ in 0..<32 {
                guard let event = NSApplication.shared.nextEvent(
                    matching: .any, until: deadline, inMode: .default, dequeue: true) else { break }
                NSApplication.shared.sendEvent(event)
            }
            NSApplication.shared.updateWindows()
        }

        func setupChanged() {
            guard !closed, model.phase == .ready, !model.stopped, let setup, let pairGuard else { return }
            updateStatus()
            if !setup.canContinue {
                model.conversation = false
                return
            }
            if let replacement = pairGuard.replacement() { actions.changePair(replacement) }
        }

        func pump() {
            processEvents(until: .distantPast)
            actions.checkCapture()
            if lastPopoverShown != popover.isShown { updateStatus() }
        }

        func close() {
            guard !closed else { return }
            closed = true
            setup?.onChange = nil
            model.validateStart = nil
            actions.close()
            model.stop()
            popover.performClose(nil)
            popover.contentViewController = nil
            NSStatusBar.system.removeStatusItem(item)
        }
    }

    private let state: State

    nonisolated init(
        nameA: String, nameB: String, microphoneStatus: PermissionSnapshot.Status,
        maximumDuration: ListeningDuration, store: RunStore
    ) throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        let identity = Identity(pairKey: store.request.configHash, run: store.directory.lastPathComponent,
                                selection: store.request.selectionJSON)
        let standalone = ProcessInfo.processInfo.environment[ListeningSelection.diagnosticsKey] == "0"
        state = try MainActor.assumeIsolated {
            guard !NSScreen.screens.isEmpty else { throw Problem.graphicalSessionUnavailable }
            return try State(nameA: nameA, nameB: nameB, microphoneStatus: microphoneStatus,
                             maximumDuration: maximumDuration, identity: identity, standalone: standalone)
        }
    }

    nonisolated func choice() -> ListeningChoice? {
        guard Thread.isMainThread else { return nil }
        return MainActor.assumeIsolated {
            state.pump()
            return state.model.stopped ? nil : state.model.approved
        }
    }

    nonisolated func cancelled() -> Bool {
        guard Thread.isMainThread else { return true }
        return MainActor.assumeIsolated { state.pump(); return state.model.stopped }
    }

    nonisolated func mix() -> ListeningMix {
        guard Thread.isMainThread else {
            var value = ListeningMix()
            value.movieA = 0; value.movieB = 0; value.partnerA = 0; value.partnerB = 0
            value.muted = true
            return value
        }
        return MainActor.assumeIsolated { state.pump(); return state.model.mix }
    }

    nonisolated func observePlayback(_ handoff: ListeningPlayback.Handoff<ListeningPlayback.Measurement>?) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            if let handoff {
                state.requestMode = { enabled, current in
                    handoff.requestMode(enabled, current: current)
                }
                state.model.playbackChanged = { mix, stopped in
                    handoff.publish(mix: mix, stopped: stopped)
                }
                handoff.publish(mix: state.model.mix, stopped: state.model.stopped)
            } else {
                state.model.playbackChanged = nil
                state.requestMode = nil
            }
        }
    }

    nonisolated func preparing() {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            state.pump()
            if !state.model.stopped && state.model.approved != nil { state.model.phase = .preparing }
        }
    }

    nonisolated func listening(conversation: Bool) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            state.pump()
            if !state.model.stopped, let choice = state.model.approved {
                if choice.conversation != conversation {
                    state.model.reconfigure(ListeningChoice(source: choice.source, conversation: conversation,
                                                            duration: choice.duration))
                }
                state.model.changingConversation = nil
                state.actions.began()
                state.model.phase = .listening
            }
        }
    }

    nonisolated var microphoneAllowed: Bool {
        MainActor.assumeIsolated { state.model.microphoneAllowed }
    }

    nonisolated func finish(_ message: String, failed: Bool, runID: String) -> TrackTwoReceipt {
        MainActor.assumeIsolated {
            state.pump()
            state.model.changingConversation = nil
            state.model.message = message
            state.model.failed = failed
            state.model.phase = .finished
            return TrackTwoReceipt(runID: runID, visible: state.popover.isShown,
                                   started: state.actions.started, exit: state.actions.exit,
                                   replacement: state.actions.replacement)
        }
    }

    nonisolated func close() {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { state.close() }
    }
}

extension ListeningPanel.State {
    static func status(for model: ListeningModel, popoverShown: Bool,
                       validPair: Bool = true) -> (symbol: String?, description: String) {
        let symbol: String?
        let state: String
        if model.stopped && model.phase != .finished {
            return ("hourglass", "Track Two: Stopping sharing. Waiting for audio to close.")
        }
        switch model.phase {
        case .ready:
            symbol = nil
            if !validPair {
                state = "Choose headphones"
            } else {
                state = model.requiresNewerMacOS ? "Mac audio requires macOS 14.2 or later" : "Ready"
            }
        case .preparing:
            symbol = "hourglass"
            state = "Preparing audio"
        case .listening:
            if model.approved?.conversation != true {
                symbol = "speaker.wave.2"
                state = "Playback only. Microphones are off"
            } else if model.mix.muted {
                symbol = "mic.slash"
                state = "Conversation muted. Microphones remain on"
            } else {
                symbol = "waveform.circle.fill"
                state = "Live conversation. Microphones are on"
            }
        case .finished:
            symbol = model.failed ? "exclamationmark.circle" : "checkmark.circle"
            state = model.failed ? "Listening failed" : "Listening finished"
        }
        let action = popoverShown ? "Click to close controls." : "Click to open controls."
        return (symbol, "Track Two: \(state). \(action)")
    }
}
