import AppKit
import ConversationCore
import Foundation

protocol VoicePrompts: AnyObject {
    func ready() -> Bool
    func cancelled() -> Bool
    func show(_ cue: VoiceCue) throws
    func response() -> VoiceAnswer?
    func close()
}

protocol RecoveryPrompts: VoicePrompts {
    func action(remainingSeconds: Int) throws
    func waiting() throws
}

enum VoiceCue: Equatable {
    case warmup
    case reference(VoiceTone)
    case listen(Int)
    case answer(Int)
    case route(VoiceDirection)
    case acousticQuiet
    case acousticPulse(Int)
    case stopped
}

enum RecoveryPhase {
    case ready, warmup, action, waiting, stopped
}

func recoveryReadyInstruction(_ scenario: RecoveryScenario, verification: Bool) -> String {
    let test = scenario == .reconnect ? "Проверка повторного подключения A.\n" : "Проверка сна и пробуждения Mac.\n"
    let purpose: String
    if verification {
        purpose =
            scenario == .reconnect
            ? "Это только повторная проверка. Не отключайте A снова.\n"
            : "Это только повторная проверка. Не переводите Mac в сон снова.\n"
    } else {
        purpose =
            scenario == .reconnect
            ? "Не отключайте A до команды на экране.\n"
            : "Не переводите Mac в сон до команды на экране.\n"
    }
    return "Один человек: пара A в левом ухе, пара B в правом.\n"
        + test
        + "Проверка без звуковых сигналов и без передачи голоса. Записи нет.\n"
        + purpose
        + "При команде считайте вслух около 26 секунд.\n"
        + "Если готовы, нажмите «Готово — начать» в течение 15 секунд."
}

extension VoicePanel.State {
    func showRecovery(_ cue: VoiceCue) throws {
        switch cue {
        case .warmup where recoveryPhase == .ready:
            recoveryPhase = .warmup
            heading.stringValue = "Считайте вслух"
            instruction.stringValue =
                "Считайте вслух: «Один, два, три, четыре, пять».\n"
                + "Повторяйте около 26 секунд до следующей команды.\n"
                + "Звуковых сигналов и передачи голоса нет."
        case .stopped:
            recoveryPhase = .stopped
            completed = true
            showStopped()
        default:
            try rejectRecoveryCue()
        }
    }

    func recoveryAction(remainingSeconds: Int) throws {
        pump()
        guard !visibilityLost, !stopped, !completed else { throw VoicePanel.Problem.visibilityLost }
        guard approved, !verification, let recovery,
            recoveryPhase == .warmup || recoveryPhase == .action,
            (1...Int(recovery.actionLimit)).contains(remainingSeconds),
            recoveryRemainingSeconds.map({ remainingSeconds < $0 }) ?? true
        else { return try rejectRecoveryCue() }
        if recoveryPhase == .warmup {
            recoveryPhase = .action
            switch recovery {
            case .reconnect:
                instruction.stringValue =
                    "Отключите через Bluetooth только A в левом ухе.\n"
                    + "Не выбирайте «Забыть устройство». Оставьте B подключённым.\n"
                    + "Оставьте A отключённым. Ждите команды подключить A."
            case .sleepWake:
                instruction.stringValue =
                    "Выберите меню Apple → «Режим сна». Не блокируйте только экран.\n"
                    + "Через 5 секунд разбудите Mac и разблокируйте его."
            }
        }
        recoveryRemainingSeconds = remainingSeconds
        heading.stringValue = "Сделайте сейчас — осталось \(remainingSeconds) сек."
        panel.displayIfNeeded()
    }

    func recoveryWaiting() throws {
        try requireRecoveryPhase(.action)
        guard let recovery else { return try rejectRecoveryCue() }
        recoveryPhase = .waiting
        heading.stringValue = "Ожидание восстановления"
        switch recovery {
        case .reconnect:
            instruction.stringValue =
                "Теперь подключите A через Bluetooth. На возврат есть 45 секунд.\n"
                + "Оставьте B подключённым. Дождитесь подключения обеих пар."
        case .sleepWake:
            instruction.stringValue =
                "Разбудите Mac и разблокируйте его.\n"
                + "Дождитесь подключения обеих пар. На возврат есть 45 секунд."
        }
        panel.displayIfNeeded()
    }

    private func requireRecoveryPhase(_ phase: RecoveryPhase) throws {
        pump()
        guard !visibilityLost, !stopped, !completed else { throw VoicePanel.Problem.visibilityLost }
        guard approved, recovery != nil, recoveryPhase == phase else { return try rejectRecoveryCue() }
    }

    private func rejectRecoveryCue() throws {
        stop()
        throw VoicePanel.Problem.invalidCue
    }
}

extension VoicePanel {
    nonisolated func action(remainingSeconds: Int) throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        try MainActor.assumeIsolated { try state.recoveryAction(remainingSeconds: remainingSeconds) }
    }

    nonisolated func waiting() throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        try MainActor.assumeIsolated { try state.recoveryWaiting() }
    }

    @MainActor func pressReadyForTesting() { state.readyButton.performClick(nil) }
    @MainActor func pressStopForTesting() { state.stopButton.performClick(nil) }
    @MainActor func pressAnswerForTesting(_ index: Int) { state.answers[index].performClick(nil) }
    @MainActor func hideForTesting() { state.panel.orderOut(nil) }

    nonisolated func render(to url: URL) throws {
        guard Thread.isMainThread else { throw Problem.mainThreadRequired }
        try MainActor.assumeIsolated {
            guard let view = state.panel.contentView,
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { throw Problem.renderingFailed }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Problem.renderingFailed }
            try data.write(to: url)
        }
    }
}
