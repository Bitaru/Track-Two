import AppKit
import ConversationCore
import Foundation
import SwiftUI

final class ListeningPanel: Sendable {
    enum Problem: Error { case mainThreadRequired, graphicalSessionUnavailable }

    @MainActor final class State: NSObject {
        let model: ListeningModel
        let item: NSStatusItem?
        lazy var popover = NSPopover()
        let channel: TrackTwoSessionChannel?
        var lastCommand: TrackTwoSessionChannel.Command?
        private var acknowledgedMode: UUID?
        private var rejectedMode: UUID?
        private var permissionRequest: UUID?
        var actualConversation = false
        var lastStatus: TrackTwoSessionChannel.Status?
        var nextCommandCheck: TimeInterval = 0
        var closed = false
        var lastPopoverShown = false
        let actions: TrackTwoActions
        var requestMode: ((Bool, Bool) -> Bool)?

        init(
            nameA: String, nameB: String, microphoneStatus: PermissionSnapshot.Status,
            maximumDuration: ListeningDuration, pairKey: String, supportsConversation: Bool,
            start: TrackTwoStart?, channel: TrackTwoSessionChannel?,
            actions: TrackTwoActions = TrackTwoActions()
        ) throws {
            let headless = start != nil
            self.actions = actions
            self.channel = channel
            if !headless { _ = IdentityPanel.bootstrap }
            model = ListeningModel(nameA: nameA, nameB: nameB, microphoneStatus: microphoneStatus,
                                   defaults: headless ? nil : .standard, maximumDuration: maximumDuration,
                                   pairKey: pairKey,
                                   diagnostics: ProcessInfo.processInfo.environment[ListeningSelection.diagnosticsKey]
                                       == "1", supportsConversation: supportsConversation)
            item = headless ? nil : NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            super.init()
            actions.bind(self)
            if let start {
                model.applySessionMix(start.mix)
                model.conversation = start.conversation
                model.start()
                return
            }
            guard let item, let button = item.button else {
                if let item { NSStatusBar.system.removeStatusItem(item) }
                throw Problem.graphicalSessionUnavailable
            }
            model.statusChanged = { [weak self] in self?.updateStatus() }
            updateStatus()
            button.target = self
            button.action = #selector(togglePopover)
            model.fileSelectionFinished = { [weak self] in
                guard let self, !self.closed, let button = self.item?.button else { return }
                self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                self.updateStatus()
            }
            popover.behavior = .transient
            popover.contentViewController = NSHostingController(rootView: ListeningView(model: model))
            try showInitialPopover(button: button)
        }

        private func showInitialPopover(button: NSStatusBarButton) throws {
            let deadline = Date(timeIntervalSinceNow: 1)
            repeat {
                processEvents(until: Date(timeIntervalSinceNow: 0.01))
                guard !model.stopped else { break }
                if item?.isVisible == true && item?.button === button && button.superview != nil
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
            let status = Self.status(for: model, popoverShown: lastPopoverShown)
            item?.button?.image = status.symbol.flatMap {
                NSImage(systemSymbolName: $0, accessibilityDescription: status.description)
            } ?? TrackTwoIcon.menuBar
            item?.button?.setAccessibilityLabel(status.description)
            item?.button?.toolTip = status.description
        }

        @objc func togglePopover() {
            guard !closed, let button = item?.button else { return }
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

        func pump() {
            if item != nil { processEvents(until: .distantPast) }
            actions.checkCapture()
            if let channel {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= nextCommandCheck {
                    nextCommandCheck = now + 0.1
                    if let command = channel.readCommand(), command != lastCommand {
                        receive(command, from: channel)
                    }
                }
                publishStatus(channel)
            } else if lastPopoverShown != popover.isShown {
                updateStatus()
            }
        }

        private func receive(_ command: TrackTwoSessionChannel.Command, from channel: TrackTwoSessionChannel) {
            if command.mix != lastCommand?.mix { model.applySessionMix(command.mix) }
            lastCommand = command
            if let permissionRequest, permissionRequest != command.mode?.id {
                actions.microphone.cancel()
                self.permissionRequest = nil
            }
            guard let mode = command.mode, mode.id != acknowledgedMode, mode.id != permissionRequest else { return }
            if mode.enabled && model.supportsConversation { model.microphoneStatus = actions.microphoneStatus() }
            guard mode.enabled, model.supportsConversation, model.microphoneStatus == .notDetermined,
                  model.phase == .listening, !model.stopped else {
                resolve(mode)
                return
            }

            // The process that captures must obtain its own native permission decision. The
            // launcher's view of permission can differ, especially after an in-session grant.
            permissionRequest = mode.id
            actions.microphone.request(for: model, isCurrent: { [weak self] in
                guard let self, !self.closed, self.permissionRequest == mode.id else { return false }
                // Validate the last user intent even if the polling loop hasn't seen Cancel yet.
                guard !self.model.stopped, channel.readCommand()?.mode?.id == mode.id else {
                    self.permissionRequest = nil
                    return false
                }
                return true
            }, resolved: { [weak self] _ in
                guard let self, self.permissionRequest == mode.id else { return }
                self.permissionRequest = nil
                self.resolve(mode)
                self.publishStatus(channel)
            })
        }

        private func resolve(_ mode: TrackTwoSessionChannel.ModeRequest) {
            acknowledgedMode = mode.id
            guard model.phase == .listening, !model.stopped, let choice = model.approved,
                  !mode.enabled || model.microphoneAllowed,
                  requestMode?(mode.enabled, choice.conversation) == true else {
                rejectedMode = mode.id
                return
            }
            rejectedMode = nil
            model.changingConversation = mode.enabled
            model.phase = .preparing
        }

        func publishStatus(_ channel: TrackTwoSessionChannel) {
            let status = TrackTwoSessionChannel.Status(
                started: actions.started, conversation: actualConversation,
                changing: model.changingConversation, stopping: model.stopped,
                acknowledgedMode: acknowledgedMode,
                permissionRequest: model.requestingMicrophone ? permissionRequest : nil,
                microphoneStatus: model.microphoneStatus, rejectedMode: rejectedMode)
            if status != lastStatus {
                do {
                    try channel.publishStatus(status)
                    lastStatus = status
                } catch {
                    model.stop()
                }
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            actions.close()
            model.stop()
            if let item {
                popover.performClose(nil)
                popover.contentViewController = nil
                NSStatusBar.system.removeStatusItem(item)
            }
        }
    }

    private let state: State

    nonisolated init(
        nameA: String, nameB: String, microphoneStatus: PermissionSnapshot.Status,
        maximumDuration: ListeningDuration, supportsConversation: Bool, store: RunStore
    ) throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        let start = store.request.trackTwoStart
        let channel = start.map { _ in TrackTwoSessionChannel(store: store) }
        let pairKey = store.request.configHash
        state = try MainActor.assumeIsolated {
            guard start != nil || !NSScreen.screens.isEmpty else { throw Problem.graphicalSessionUnavailable }
            return try State(nameA: nameA, nameB: nameB, microphoneStatus: microphoneStatus,
                             maximumDuration: maximumDuration, pairKey: pairKey, supportsConversation: supportsConversation,
                             start: start, channel: channel)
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
                state.actualConversation = conversation
                state.model.phase = .listening
                if let channel = state.channel { state.publishStatus(channel) }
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
            return TrackTwoReceipt(runID: runID, started: state.actions.started, exit: state.actions.exit)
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
            let progress = model.phase == .preparing ? "Cancelling" : "Stopping sharing"
            return ("hourglass", "Track Two: \(progress). Waiting for audio to close.")
        }
        let action = popoverShown ? "Click to close controls." : "Click to open controls."
        if model.changingConversation != nil {
            return ("hourglass", "Track Two: Updating Conversation. \(action)")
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
        return (symbol, "Track Two: \(state). \(action)")
    }
}
