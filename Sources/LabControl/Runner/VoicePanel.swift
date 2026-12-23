import AppKit
import ConversationCore
import Foundation

extension VoicePanel {
    @MainActor final class State: NSObject {
        let panel: NSPanel
        let solo: Bool
        let outputMode: OutputMode?
        let recovery: RecoveryScenario?
        let verification: Bool
        let acoustic: AcousticProgram?
        var acousticSlot = 0
        var acousticQuietShown = false
        var recoveryPhase: RecoveryPhase = .ready
        var recoveryRemainingSeconds: Int?
        let heading = NSTextField(wrappingLabelWithString: "")
        let instruction = NSTextField(wrappingLabelWithString: "")
        let readyButton = NSButton(title: "Готово — начать", target: nil, action: nil)
        let stopButton = NSButton(title: "Остановить", target: nil, action: nil)
        let answers: [NSButton]
        var approved = false
        var stopped = false
        var completed = false
        var visibilityLost = false
        var pending: VoiceAnswer?
        var accepting: Int?
        var currentAnswer: Int?
        var shownRounds = Set<Int>()

        init(
            solo: Bool, outputMode: OutputMode?, recovery: RecoveryScenario?, verification: Bool,
            acoustic: AcousticProgram?
        ) {
            self.solo = solo
            self.outputMode = outputMode
            self.recovery = recovery
            self.verification = verification
            self.acoustic = acoustic
            _ = IdentityPanel.bootstrap
            panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
            let labels =
                outputMode == .pitchPairs
                ? ["Низкий", "Высокий", "Оба", "Тишина"] : ["Слева", "Справа", "С обеих сторон", "Нигде"]
            answers = labels.map {
                NSButton(title: $0, target: nil, action: nil)
            }
            super.init()
            panel.title =
                recovery == nil
                ? (solo ? "Проверка наушников" : "Проверка разговора") : "Проверка восстановления"
            panel.isReleasedWhenClosed = false
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.center()
            heading.stringValue = "Перед началом"
            instruction.stringValue =
                acoustic.map { acousticReadyInstruction($0) }
                ?? recovery.map { recoveryReadyInstruction($0, verification: verification) }
                ?? readyInstruction(solo: solo, outputMode: outputMode)
            configureControls()
            layoutControls()
            panel.orderFrontRegardless()
        }

        private func configureControls() {
            heading.font = .systemFont(ofSize: 36, weight: .bold)
            instruction.font = .systemFont(ofSize: 25, weight: .medium)
            heading.alignment = .center
            instruction.alignment = .center
            readyButton.target = self
            readyButton.action = #selector(approve)
            stopButton.target = self
            stopButton.action = #selector(stop)
            for (index, button) in answers.enumerated() {
                button.tag = index
                button.target = self
                button.action = #selector(answerPressed(_:))
                button.isHidden = true
                button.font = .systemFont(ofSize: 20)
            }
            readyButton.font = .systemFont(ofSize: 22, weight: .semibold)
            stopButton.font = .systemFont(ofSize: 22, weight: .semibold)
        }

        private func layoutControls() {
            let row = NSStackView(views: answers)
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 12
            let content = panel.contentView!
            for view in [heading, instruction, row, readyButton, stopButton] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                content.addSubview(view)
            }
            NSLayoutConstraint.activate([
                heading.topAnchor.constraint(equalTo: content.topAnchor, constant: 45),
                heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 30),
                heading.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -30),
                instruction.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 30),
                instruction.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 45),
                instruction.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -45),
                instruction.bottomAnchor.constraint(lessThanOrEqualTo: row.topAnchor, constant: -20),
                row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 35),
                row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -35),
                row.bottomAnchor.constraint(equalTo: readyButton.topAnchor, constant: -20),
                readyButton.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                readyButton.bottomAnchor.constraint(equalTo: stopButton.topAnchor, constant: -20),
                stopButton.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                stopButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -30)
            ])
        }
    }
}
extension VoicePanel.State {
    var visible: Bool {
        panel.isVisible && !panel.isMiniaturized && !NSApplication.shared.isHidden
            && panel.occlusionState.contains(.visible)
    }

    func processEvents(until deadline: Date) {
        for _ in 0..<32 {
            guard
                let event = NSApplication.shared.nextEvent(
                    matching: .any, until: deadline, inMode: .default, dequeue: true)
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
        throw VoicePanel.Problem.graphicalSessionUnavailable
    }

    func pump() {
        processEvents(until: .distantPast)
        if !visible {
            visibilityLost = true
            pending = nil
            accepting = nil
        }
    }

    @objc func approve() {
        guard !stopped, !completed, !visibilityLost, visible else { return }
        approved = true
        readyButton.isHidden = true
    }

    @objc func stop() {
        stopped = true
        pending = nil
        accepting = nil
        showStopped()
    }

    @objc func answerPressed(_ sender: NSButton) {
        guard !stopped, !completed, !visibilityLost, visible, accepting != nil, pending == nil else { return }
        let values: [VoiceAnswer] =
            outputMode == .pitchPairs
            ? [.low, .high, .both, .neither] : [.left, .right, .both, .neither]
        guard values.indices.contains(sender.tag) else { return }
        pending = values[sender.tag]
        accepting = nil
        for button in answers { button.isHidden = true }
    }

    func showStopped() {
        heading.stringValue = "Стоп"
        instruction.stringValue = "Перестаньте говорить. Не снимайте наушники, пока окно не закроется."
        readyButton.isHidden = true
        for button in answers { button.isHidden = true }
    }

    private func validateRound(_ round: Int) throws {
        guard (1...(outputMode?.roundCount ?? 4)).contains(round) else {
            stopped = true
            showStopped()
            throw VoicePanel.Problem.invalidCue
        }
    }

    private func showAnswer(_ round: Int) throws {
        try validateRound(round)
        if shownRounds.contains(round) {
            guard currentAnswer == round else { return }
        } else {
            pending = nil
            shownRounds.insert(round)
            accepting = round
            currentAnswer = round
        }
        heading.stringValue = "Ответ \(round) из \(outputMode?.roundCount ?? 4)"
        instruction.stringValue =
            outputMode == .pitchPairs
            ? "Какой звук вы услышали? Ответьте за 10 секунд.\nЕсли звука не было, выберите «Тишина»."
            : (outputMode == nil
                ? "Где вы услышали звук?"
                : "Где вы услышали звук? Ответьте за 10 секунд.\nЕсли звука не было, выберите «Нигде».")
        for button in answers { button.isHidden = accepting == nil }
    }

    private func showRoute(_ direction: VoiceDirection) {
        switch direction {
        case .aToB:
            heading.stringValue = "Говорит A"
            instruction.stringValue = "A: говорите «Синий лес» 2 секунды. B: слушайте."
        case .bToA:
            heading.stringValue = "Говорит B"
            instruction.stringValue = "B: говорите «Белый снег» 2 секунды. A: слушайте."
        case .both:
            heading.stringValue = "Говорите вместе"
            instruction.stringValue = "Говорите и слушайте напарника до сигнала «Стоп». Проверка закончится сама."
        case .silent:
            heading.stringValue = "Тишина"
            instruction.stringValue = "Оба помолчите."
        }
    }

    private func showWarmup() {
        heading.stringValue = outputMode?.usesMicrophones == false ? "Подготовка" : "Проверка микрофонов"
        instruction.stringValue = warmupInstruction(solo: solo, outputMode: outputMode)
    }

    func show(_ cue: VoiceCue) throws {
        pump()
        guard !visibilityLost, (!stopped && !completed) || cue == .stopped else {
            throw VoicePanel.Problem.visibilityLost
        }
        guard approved || cue == .stopped else {
            if recovery != nil { stop() }
            throw VoicePanel.Problem.invalidCue
        }
        if recovery != nil {
            try showRecovery(cue)
            panel.displayIfNeeded()
            return
        }
        if acoustic != nil {
            try showAcoustic(cue)
            panel.displayIfNeeded()
            return
        }
        switch cue {
        case .route where solo, .answer where !solo, .listen where !solo, .reference where !solo:
            stopped = true
            showStopped()
            throw VoicePanel.Problem.invalidCue
        default:
            break
        }
        if case .answer(let round) = cue {
            try showAnswer(round)
        } else {
            pending = nil
            accepting = nil
            currentAnswer = nil
            for button in answers { button.isHidden = true }
            try showNonAnswer(cue)
        }
        panel.displayIfNeeded()
    }

    private func showNonAnswer(_ cue: VoiceCue) throws {
        switch cue {
        case .warmup:
            showWarmup()
        case .reference(let tone):
            guard outputMode == .pitchPairs else { throw VoicePanel.Problem.invalidCue }
            heading.stringValue = tone == .low ? "Пример: низкий звук" : "Пример: высокий звук"
            instruction.stringValue = "Не говорите. Слушайте в обоих ушах. Отвечать не нужно."
        case .listen(let round):
            try validateRound(round)
            heading.stringValue = "Слушайте: \(round) из \(outputMode?.roundCount ?? 4)"
            instruction.stringValue = "Слушайте внимательно. Звук может не прозвучать."
        case .route(let direction):
            showRoute(direction)
        case .stopped:
            completed = true
            showStopped()
        case .answer: break
        case .acousticQuiet, .acousticPulse:
            stop()
            throw VoicePanel.Problem.invalidCue
        }
    }
}

// The panel is controlled synchronously on the main thread, never by audio callbacks.
final class VoicePanel: RecoveryPrompts, @unchecked Sendable {
    enum Problem: Error {
        case mainThreadRequired, graphicalSessionUnavailable, visibilityLost, invalidCue, renderingFailed
    }

    let state: State

    nonisolated convenience init(solo: Bool) throws {
        try self.init(solo: solo, outputMode: nil)
    }

    nonisolated convenience init(outputMode: OutputMode) throws {
        try self.init(solo: true, outputMode: outputMode)
    }

    nonisolated convenience init(recovery: RecoveryScenario, verification: Bool) throws {
        try self.init(solo: true, outputMode: nil, recovery: recovery, verification: verification)
    }

    nonisolated convenience init(acoustic: AcousticProgram) throws {
        try self.init(solo: false, outputMode: nil, acoustic: acoustic)
    }

    private nonisolated init(
        solo: Bool, outputMode: OutputMode?, recovery: RecoveryScenario? = nil, verification: Bool = false,
        acoustic: AcousticProgram? = nil
    ) throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        state = try MainActor.assumeIsolated {
            guard !NSScreen.screens.isEmpty else { throw Problem.graphicalSessionUnavailable }
            let state = State(
                solo: solo, outputMode: outputMode, recovery: recovery, verification: verification, acoustic: acoustic)
            do {
                try state.present()
                return state
            } catch {
                state.panel.close()
                throw error
            }
        }
    }

    nonisolated func ready() -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated {
            state.pump()
            return state.approved && !state.stopped && !state.completed && !state.visibilityLost
        }
    }

    nonisolated func cancelled() -> Bool {
        guard Thread.isMainThread else { return true }
        return MainActor.assumeIsolated {
            state.pump()
            return state.stopped || state.visibilityLost
        }
    }

    nonisolated func show(_ cue: VoiceCue) throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        try MainActor.assumeIsolated { try state.show(cue) }
    }

    nonisolated func response() -> VoiceAnswer? {
        guard Thread.isMainThread else { return nil }
        return MainActor.assumeIsolated {
            state.pump()
            guard !state.stopped, !state.completed, !state.visibilityLost else { return nil }
            let answer = state.pending
            state.pending = nil
            return answer
        }
    }

    nonisolated func close() {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            state.visibilityLost = true
            state.pending = nil
            state.panel.close()
        }
    }
}
