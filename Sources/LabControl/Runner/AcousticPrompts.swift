import ConversationCore
import Foundation

func acousticReadyInstruction(_ program: AcousticProgram) -> String {
    let sender = program.direction == .aToB ? "A" : "B"
    let receiver = program.direction == .aToB ? "B" : "A"
    return "Один человек. Отправитель: \(sender). Приёмник: \(receiver).\n"
        + "Наденьте \(sender). Наушник \(receiver) положите у микрофона телефона. Громкость — низкая.\n"
        + "До нажатия кнопки включите «Диктофон» на телефоне. Оставьте запись включённой.\n"
        + "Во время проверки считайте вслух рядом с обоими микрофонами.\n"
        + "Первые четыре подсказки — без передачи. Затем голос пойдёт от \(sender) к \(receiver).\n"
        + "По каждой подсказке на экране коротко и чётко скажите «Та!», затем молчите. Звуковых сигналов нет.\n"
        + "Если готовы, нажмите «Готово — начать» в течение 15 секунд."
}

extension VoicePanel.State {
    func showAcoustic(_ cue: VoiceCue) throws {
        guard let acoustic else { throw VoicePanel.Problem.invalidCue }
        switch cue {
        case .warmup where recoveryPhase == .ready:
            recoveryPhase = .warmup
            heading.stringValue = "Проверка микрофонов"
            instruction.stringValue = "Считайте вслух рядом с обоими микрофонами до следующей команды."
        case .acousticQuiet where recoveryPhase == .warmup && !acousticQuietShown:
            acousticQuietShown = true
            heading.stringValue = "Тишина"
            instruction.stringValue = "Молчите до следующей подсказки на экране."
        case .acousticPulse(let slot)
        where recoveryPhase == .warmup && acousticQuietShown
            && slot == acousticSlot + 1 && slot <= acoustic.total:
            acousticSlot = slot
            acousticQuietShown = false
            heading.stringValue = "Та!  \(slot) / \(acoustic.total)"
            instruction.stringValue = "Один раз коротко скажите «Та!», затем молчите."
        case .stopped:
            completed = true
            showStopped()
            instruction.stringValue = "Помолчите ещё две секунды, затем остановите запись на телефоне."
        default:
            stop()
            throw VoicePanel.Problem.invalidCue
        }
    }
}
