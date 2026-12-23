import AppKit
import ConversationCore
import Foundation

// All state access is guarded by the main-thread check and MainActor boundary.
// The audio callback never sees this object.
final class IdentityPanel: @unchecked Sendable {
    enum Problem: Error {
        case mainThreadRequired
        case graphicalSessionUnavailable
        case visibilityLost
        case invalidCue
        case renderingFailed
    }

    @MainActor
    static let bootstrap: Void = {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
    }()

    @MainActor
    private final class State: NSObject {
        let panel: NSPanel
        let heading: NSTextField
        let instruction: NSTextField
        let stop: NSButton
        let order: StagedOrder?
        let silentOrder: StagedOrder?
        var stopped = false
        var visibilityLost = false

        init(order: StagedOrder?, silentOrder: StagedOrder?) {
            self.order = order
            self.silentOrder = silentOrder
            _ = IdentityPanel.bootstrap
            panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            heading = NSTextField(labelWithString: "PREPARING — NOT SCORED")
            instruction = NSTextField(wrappingLabelWithString: "Prepare microphones A and B.")
            stop = NSButton(title: "Stop", target: nil, action: nil)
            super.init()

            if let order {
                heading.stringValue = "PREPARE \(order.anchor) → \(order.peer)"
                instruction.stringValue =
                    "\(order.anchor): count first.\n\(order.peer): join when prompted.\nKeep both pairs on through cleanup."
            }
            if silentOrder != nil {
                showSilentSolo()
            }
            panel.title =
                silentOrder != nil
                ? "Тест микрофонов"
                : (order == nil ? "Microphone identity — lab" : "Transport test — lab")
            panel.isReleasedWhenClosed = false
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.center()
            let content = panel.contentView!
            heading.font = .systemFont(ofSize: silentOrder == nil ? 52 : 42, weight: .bold)
            heading.alignment = .center
            instruction.font = .systemFont(ofSize: silentOrder == nil ? 36 : 29, weight: .semibold)
            instruction.alignment = .center
            configureStop()
            for view in [heading, instruction, stop] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                content.addSubview(view)
            }
            NSLayoutConstraint.activate([
                heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 60),
                heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
                heading.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
                instruction.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 35),
                instruction.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 30),
                instruction.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -30),
                instruction.bottomAnchor.constraint(lessThanOrEqualTo: stop.topAnchor, constant: -20),
                stop.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                stop.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            ])
            panel.orderFrontRegardless()
        }

        private func configureStop() {
            stop.target = self
            stop.action = #selector(stopPressed)
            stop.isBordered = false
            stop.attributedTitle = NSAttributedString(
                string: silentOrder == nil ? "Stop test" : "Остановить тест",
                attributes: [
                    .foregroundColor: NSColor.labelColor,
                    .font: NSFont.systemFont(ofSize: 24, weight: .semibold),
                ])
        }

        @objc private func stopPressed() {
            stopped = true
            if silentOrder != nil {
                showSilentStop()
            } else {
                heading.stringValue = "Stopped"
                instruction.stringValue =
                    order == nil
                    ? "Stop requested."
                    : "Stop requested. Keep both pairs on through cleanup."
            }
        }

        var visible: Bool {
            panel.isVisible && !panel.isMiniaturized && !NSApplication.shared.isHidden
                && panel.occlusionState.contains(.visible)
        }

        func processEvents(until deadline: Date) {
            // Bound work even if another application floods the event queue.
            for _ in 0..<32 {
                guard
                    let event = NSApplication.shared.nextEvent(
                        matching: .any, until: deadline,
                        inMode: .default, dequeue: true)
                else { break }
                NSApplication.shared.sendEvent(event)
            }
            NSApplication.shared.updateWindows()
        }

        func present() throws {
            let deadline = Date(timeIntervalSinceNow: 1)
            repeat {
                processEvents(until: Date(timeIntervalSinceNow: 0.01))
                if stopped || visible { return }
            } while Date() < deadline
            throw Problem.graphicalSessionUnavailable
        }

        func pump() {
            processEvents(until: .distantPast)
            if !stopped && !visible {
                visibilityLost = true
            }
        }

        func show(name: String, detail: String) throws {
            pump()
            guard !visibilityLost,
                !stopped || (silentOrder != nil && name == "stopped" && visible)
            else { throw Problem.visibilityLost }
            switch name {
            case "anchor":
                if let order {
                    heading.stringValue = "PREPARE \(order.anchor) → \(order.peer)"
                    instruction.stringValue =
                        "\(order.anchor): count first.\n\(order.peer): stay quiet until prompted.\nKeep both pairs on through cleanup."
                } else {
                    heading.stringValue = "PREPARE — NOT SCORED"
                    instruction.stringValue = "A: count normally.\nB: stay quiet."
                }
            case "join":
                if let order {
                    heading.stringValue = "JOIN \(order.anchor) → \(order.peer)"
                    instruction.stringValue =
                        "\(order.peer): join \(order.anchor).\nBoth keep speaking naturally.\nKeep both pairs on through cleanup."
                } else {
                    heading.stringValue = "PREPARE — NOT SCORED"
                    instruction.stringValue = "A and B: count normally until told to stop."
                }
            case "stagedProgress":
                guard let order, let seconds = Int(detail),
                    String(seconds) == detail, (0...Int(StagedOrder.duration)).contains(seconds)
                else {
                    stopped = true
                    throw Problem.invalidCue
                }
                heading.stringValue = "\(order.anchor) → \(order.peer): \(seconds) / \(Int(StagedOrder.duration)) SEC"
                instruction.stringValue = "Both keep speaking naturally.\nKeep both pairs on through cleanup."
            case "identityCue":
                try showCue(detail)
            case "silentStage":
                try showSilentStage(detail)
            case "stopped":
                if silentOrder != nil {
                    showSilentStop()
                } else {
                    heading.stringValue = "Stopped"
                    instruction.stringValue =
                        order == nil
                        ? "Capture has stopped."
                        : "Capture has stopped.\nKeep both pairs on through cleanup."
                }
            default:
                break
            }
            panel.displayIfNeeded()
        }

        private func showSilentSolo() {
            heading.stringValue = "Говорит только № 1"
            instruction.stringValue =
                "№ 1 (вы), повторяйте вслух:\n"
                + "«Один, два, три, четыре, пять»\n\n"
                + "№ 2 (напарник), пока молчите."
        }

        private func showSilentStop() {
            heading.stringValue = "Стоп"
            instruction.stringValue =
                "Оба перестаньте говорить.\nНе снимайте AirPods, пока окно не закроется."
        }

        func showSilentStage(_ detail: String) throws {
            guard silentOrder != nil else {
                stopped = true
                throw Problem.invalidCue
            }
            switch detail {
            case "anchor":
                showSilentSolo()
            case "baseline", "first", "both", "second", "recovery":
                heading.stringValue = "Говорите вместе"
                instruction.stringValue =
                    "№ 1 (вы): «Один, два, три, четыре, пять»\n"
                    + "№ 2 (напарник):\n"
                    + "«Понедельник, вторник, среда, четверг, пятница»\n\n"
                    + "Повторяйте одновременно до команды «Стоп»."
            default:
                stopped = true
                throw Problem.invalidCue
            }
        }

        func showCue(_ detail: String) throws {
            switch detail {
            case "quiet", "pause-a", "pause-b", "pause-both":
                heading.stringValue = "STOP SPEAKING"
                switch detail {
                case "quiet", "pause-a": instruction.stringValue = "Next: A speaks."
                case "pause-b": instruction.stringValue = "Next: B speaks."
                default: instruction.stringValue = "Next: A and B speak."
                }
            case "a":
                heading.stringValue = "A: SPEAK"
                instruction.stringValue = "B: stay quiet."
            case "b":
                heading.stringValue = "B: SPEAK"
                instruction.stringValue = "A: stay quiet."
            case "both":
                heading.stringValue = "A AND B: SPEAK"
                instruction.stringValue = "Both speak."
            default:
                stopped = true
                throw Problem.invalidCue
            }
        }
    }

    private let state: State

    nonisolated convenience init(order: StagedOrder? = nil) throws {
        try self.init(order: order, silentOrder: nil)
    }

    nonisolated convenience init(silentOrder: StagedOrder) throws {
        try self.init(order: nil, silentOrder: silentOrder)
    }

    private nonisolated init(order: StagedOrder?, silentOrder: StagedOrder?) throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        state = try MainActor.assumeIsolated {
            guard !NSScreen.screens.isEmpty else { throw Problem.graphicalSessionUnavailable }
            let state = State(order: order, silentOrder: silentOrder)
            do {
                try state.present()
                return state
            } catch {
                state.panel.close()
                throw error
            }
        }
    }

    nonisolated func show(name: String, detail: String) throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        try MainActor.assumeIsolated { try state.show(name: name, detail: detail) }
    }

    nonisolated func cancelled() -> Bool {
        guard Thread.isMainThread else { return true }
        return MainActor.assumeIsolated {
            state.pump()
            return state.stopped || state.visibilityLost
        }
    }

    // Preview distinguishes an explicit Stop from losing the presented panel.
    nonisolated func previewStopped() throws -> Bool {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        return try MainActor.assumeIsolated {
            state.pump()
            if state.visibilityLost { throw Problem.visibilityLost }
            return state.stopped
        }
    }

    @MainActor
    func pressStopForTesting() {
        state.stop.performClick(nil)
    }

    nonisolated func close() {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { state.panel.close() }
    }

    // Opt-in view-only rendering for coordinator tests; never captures the screen.
    nonisolated func render(to url: URL) throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        try MainActor.assumeIsolated {
            guard let view = state.panel.contentView,
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else {
                throw Problem.renderingFailed
            }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else {
                throw Problem.renderingFailed
            }
            try data.write(to: url)
        }
    }
}

public enum IdentityPreview {
    public struct Completion: Encodable {
        public let status: String
    }

    public static func run() throws -> Completion {
        let panel = try IdentityPanel()
        defer { panel.close() }
        let start = ProcessInfo.processInfo.systemUptime
        var previous = ""
        while true {
            if try panel.previewStopped() { return Completion(status: "stopped") }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let name: String
            let detail: String
            if elapsed < 3 {
                name = "anchor"
                detail = ""
            } else if elapsed < 4 {
                name = "join"
                detail = ""
            } else if let cue = StagedIdentity.cue(at: elapsed - 4) {
                name = "identityCue"
                detail = cue
            } else {
                try panel.show(name: "stopped", detail: "")
                return Completion(status: "completed")
            }
            let phase = name + ":" + detail
            if phase != previous {
                try panel.show(name: name, detail: detail)
                previous = phase
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
}
