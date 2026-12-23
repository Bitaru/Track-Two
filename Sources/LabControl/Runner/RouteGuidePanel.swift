import AppKit
import Foundation

enum RouteGuideScreen: Equatable, Sendable {
    case setup, waitingForB, connectA
    case finished(String)
}

enum RouteGuideInput: Equatable, Sendable {
    case waiting, started, cancelled, unavailable
}

protocol RouteGuideSurface: AnyObject {
    func update(_ screen: RouteGuideScreen, secondsLeft: Int) -> RouteGuideInput
    func close()
}

final class RouteGuidePanel: RouteGuideSurface {
    enum Problem: Error { case mainThreadRequired, graphicalSessionUnavailable }

    @MainActor private final class PanelButton: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    @MainActor final class State: NSObject, NSWindowDelegate {
        let panel: NSPanel
        let heading = NSTextField(wrappingLabelWithString: "")
        let instruction = NSTextField(wrappingLabelWithString: "")
        let countdown = NSTextField(labelWithString: "")
        private let startButton = PanelButton(title: "Start", target: nil, action: nil)
        private let stopButton = PanelButton(title: "Stop", target: nil, action: nil)
        var start: NSButton { startButton }
        var stop: NSButton { stopButton }
        var started = false
        var cancelled = false
        var unavailable = false
        var screen: RouteGuideScreen = .setup
        private var displayedScreen: RouteGuideScreen?
        private var displayedSeconds: Int?

        override init() {
            _ = IdentityPanel.bootstrap
            panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 500, height: 330),
                styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
            super.init()
            panel.title = "Route check"
            panel.isReleasedWhenClosed = false
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.delegate = self
            configure()
            show(.setup, secondsLeft: 120)
            panel.center()
            panel.orderFrontRegardless()
        }

        private func configure() {
            heading.font = .systemFont(ofSize: 26, weight: .bold)
            instruction.font = .systemFont(ofSize: 17)
            countdown.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
            countdown.textColor = .secondaryLabelColor
            start.bezelStyle = .rounded
            start.keyEquivalent = "\r"
            start.target = self
            start.action = #selector(startPressed)
            stop.target = self
            stop.action = #selector(stopPressed)
            let buttons = NSStackView(views: [stop, start])
            buttons.orientation = .horizontal
            buttons.spacing = 12
            let content = panel.contentView!
            for view in [heading, instruction, countdown, buttons] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                content.addSubview(view)
            }
            NSLayoutConstraint.activate([
                heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 28),
                heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
                heading.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
                instruction.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 18),
                instruction.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
                instruction.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
                instruction.bottomAnchor.constraint(lessThanOrEqualTo: countdown.topAnchor, constant: -12),
                countdown.leadingAnchor.constraint(equalTo: heading.leadingAnchor),
                countdown.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -18),
                buttons.trailingAnchor.constraint(equalTo: heading.trailingAnchor),
                buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24)
            ])
        }

        var visible: Bool {
            panel.isVisible && !panel.isMiniaturized && !NSApplication.shared.isHidden
                && panel.occlusionState.contains(.visible)
        }

        func processEvents(until deadline: Date) {
            for _ in 0..<32 {
                guard
                    let event = NSApplication.shared.nextEvent(
                        matching: .any, until: deadline, inMode: .default, dequeue: true
                    )
                else { break }
                NSApplication.shared.sendEvent(event)
            }
            NSApplication.shared.updateWindows()
        }

        func present() throws {
            let deadline = Date(timeIntervalSinceNow: 1)
            repeat {
                processEvents(until: Date(timeIntervalSinceNow: 0.01))
                if cancelled || visible { return }
            } while Date() < deadline
            throw Problem.graphicalSessionUnavailable
        }

        @objc func startPressed() {
            guard screen == .setup, !cancelled, !unavailable, visible else { return }
            started = true
            start.isHidden = true
        }

        @objc func stopPressed() { cancelled = true }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            cancelled = true
            return true
        }

        func update(_ screen: RouteGuideScreen, secondsLeft: Int) -> RouteGuideInput {
            processEvents(until: .distantPast)
            if cancelled { return .cancelled }
            if !visible { unavailable = true }
            if unavailable { return .unavailable }
            show(screen, secondsLeft: secondsLeft)
            return started ? .started : .waiting
        }

        func show(_ screen: RouteGuideScreen, secondsLeft: Int) {
            let seconds = max(0, secondsLeft)
            let screenChanged = displayedScreen != screen
            let isFinished: Bool
            if case .finished = screen {
                isFinished = true
            } else {
                isFinished = false
            }
            guard screenChanged || (!isFinished && displayedSeconds != seconds) else { return }
            self.screen = screen
            if screenChanged {
                start.isHidden = screen != .setup || started
                stop.title = isFinished ? "Dismiss" : "Stop"
                countdown.isHidden = isFinished
                switch screen {
                case .setup:
                    heading.stringValue = "Get ready"
                    instruction.stringValue =
                        "Leave A disconnected. Connect only B to this Mac.\n"
                        + "Pause playback, then click Start."
                    heading.textColor = .labelColor
                case .waitingForB:
                    heading.stringValue = "Waiting for B"
                    instruction.stringValue = "Keep A disconnected. Wait for B to connect to this Mac."
                    heading.textColor = .labelColor
                case .connectA:
                    heading.stringValue = "Connect A now"
                    instruction.stringValue =
                        "Use the Mac Bluetooth menu to connect A once. "
                        + "Keep B connected while the check finishes."
                    heading.textColor = .systemBlue
                case .finished(let reason):
                    let result = resultText(reason)
                    heading.stringValue = result.0
                    instruction.stringValue = result.1
                    heading.textColor = reason == "ready" ? .systemGreen : .labelColor
                }
                displayedScreen = screen
            }
            if !isFinished && displayedSeconds != seconds {
                let unit = seconds == 1 ? "second" : "seconds"
                countdown.stringValue = "Time remaining: \(seconds) \(unit)"
                displayedSeconds = seconds
            }
            panel.displayIfNeeded()
        }

        private func resultText(_ reason: String) -> (String, String) {
            switch reason {
            case "ready": return ("Both pairs are ready", "The route check is complete.")
            case "timeout": return ("Time ran out", "The route check did not finish in time.")
            case "hiddenA", "hiddenB":
                let device = reason == "hiddenA" ? "A" : "B"
                return (
                    "\(device) is hidden", "\(device) is known, but it is hidden and cannot be used for this check."
                )
            case "earlyA": return ("A connected too early", "The route check could not finish.")
            case "changedA": return ("A changed", "The route check could not finish.")
            case "lostB":
                return (
                    "B is no longer available",
                    "B changed, is busy, or cannot be used. "
                        + "The route check could not finish."
                )
            case "setupTimeout": return ("Time ran out", "Start was not pressed in time.")
            case "cancelled": return ("Check stopped", "The route check was cancelled.")
            case "popupUnavailable": return ("Window unavailable", "The route check could not continue.")
            default: return ("Check not complete", "The route check could not finish.")
            }
        }
    }

    let state: State

    nonisolated init() throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        state = try MainActor.assumeIsolated {
            guard !NSScreen.screens.isEmpty else { throw Problem.graphicalSessionUnavailable }
            let state = State()
            do {
                try state.present()
                return state
            } catch {
                state.panel.close()
                throw error
            }
        }
    }

    nonisolated func update(_ screen: RouteGuideScreen, secondsLeft: Int) -> RouteGuideInput {
        guard Thread.isMainThread else { return .unavailable }
        let state = state
        return MainActor.assumeIsolated { state.update(screen, secondsLeft: secondsLeft) }
    }

    nonisolated func close() {
        guard Thread.isMainThread else { return }
        let state = state
        MainActor.assumeIsolated { state.panel.close() }
    }
}
