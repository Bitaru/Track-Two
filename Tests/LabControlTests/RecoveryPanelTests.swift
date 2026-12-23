import Foundation
import Testing

@testable import LabControl

@Test @MainActor func t40PhysicalRecoveryPanelsRenderAndFailClosed() throws {
    guard let directory = ProcessInfo.processInfo.environment["INTERCOM_RECOVERY_PANEL_OUTPUT"],
        !directory.isEmpty
    else { return }
    let output = URL(fileURLWithPath: directory, isDirectory: true)
    for scenario in [RecoveryScenario.reconnect, .sleepWake] {
        try t40PhysicalInitialPanel(scenario, output: output)
        try t40PhysicalVerificationPanel(scenario, output: output)
        try t40PhysicalMisuseStops(scenario)
        try t40PhysicalInvalidCountdownStops(scenario)
    }
}

@MainActor private func t40PhysicalInitialPanel(_ scenario: RecoveryScenario, output: URL) throws {
    let panel = try VoicePanel(recovery: scenario, verification: false)
    defer { panel.close() }
    func render(_ stage: String) throws {
        try panel.render(to: output.appendingPathComponent("recovery-\(scenario.rawValue)-initial-\(stage).png"))
    }
    #expect(!panel.ready())
    #expect(panel.state.readyButton.title == "Готово — начать")
    #expect(panel.state.stopButton.title == "Остановить")
    #expect(answersHidden(panel))
    try render("ready")
    panel.pressReadyForTesting()
    #expect(panel.ready())
    try panel.show(.warmup)
    #expect(answersHidden(panel))
    try render("warmup")
    let limit = Int(scenario.actionLimit)
    try panel.action(remainingSeconds: limit)
    #expect(answersHidden(panel))
    #expect(panel.state.heading.stringValue.contains("\(limit)"))
    #expect(panel.state.panel.isVisible)
    try render("action")
    try panel.action(remainingSeconds: limit - 1)
    #expect(panel.state.heading.stringValue.contains("\(limit - 1)"))
    try panel.action(remainingSeconds: 1)
    #expect(panel.state.heading.stringValue.contains("1 сек."))
    try render("action-late")
    try panel.waiting()
    #expect(answersHidden(panel))
    #expect(!panel.state.heading.stringValue.contains("1 сек."))
    try render("waiting")
    try panel.show(.stopped)
    try render("stopped")
    #expect(!panel.ready())
    #expect(panel.response() == nil)
}

@MainActor private func t40PhysicalVerificationPanel(_ scenario: RecoveryScenario, output: URL) throws {
    let panel = try VoicePanel(recovery: scenario, verification: true)
    defer { panel.close() }
    func render(_ stage: String) throws {
        try panel.render(to: output.appendingPathComponent("recovery-\(scenario.rawValue)-verify-\(stage).png"))
    }
    #expect(!panel.ready())
    #expect(answersHidden(panel))
    try render("ready")
    panel.pressReadyForTesting()
    #expect(panel.ready())
    try panel.show(.warmup)
    try render("warmup")
    try panel.show(.stopped)
    #expect(!panel.ready())
    #expect(answersHidden(panel))
    try render("stopped")
    panel.close()

    let invalid = try VoicePanel(recovery: scenario, verification: true)
    defer { invalid.close() }
    invalid.pressReadyForTesting()
    try invalid.show(.warmup)
    #expect(throws: VoicePanel.Problem.invalidCue) { try invalid.action(remainingSeconds: 1) }
    #expect(invalid.cancelled())
}

@MainActor private func answersHidden(_ panel: VoicePanel) -> Bool {
    panel.state.answers.allSatisfy(\.isHidden)
}

@MainActor private func t40PhysicalInvalidCountdownStops(_ scenario: RecoveryScenario) throws {
    let limit = Int(scenario.actionLimit)
    for value in [0, -1, limit + 1] {
        let panel = try VoicePanel(recovery: scenario, verification: false)
        panel.pressReadyForTesting()
        try panel.show(.warmup)
        #expect(throws: VoicePanel.Problem.invalidCue) { try panel.action(remainingSeconds: value) }
        #expect(panel.cancelled())
        panel.close()
    }
    for value in [limit, limit - 1] {
        let panel = try VoicePanel(recovery: scenario, verification: false)
        panel.pressReadyForTesting()
        try panel.show(.warmup)
        try panel.action(remainingSeconds: limit - 1)
        #expect(throws: VoicePanel.Problem.invalidCue) { try panel.action(remainingSeconds: value) }
        #expect(panel.cancelled())
        panel.close()
    }
    let waiting = try VoicePanel(recovery: scenario, verification: false)
    waiting.pressReadyForTesting()
    try waiting.show(.warmup)
    try waiting.action(remainingSeconds: limit)
    try waiting.waiting()
    #expect(throws: VoicePanel.Problem.invalidCue) { try waiting.action(remainingSeconds: 1) }
    #expect(waiting.cancelled())
    waiting.close()
}

@MainActor private func t40PhysicalMisuseStops(_ scenario: RecoveryScenario) throws {
    let premature = try VoicePanel(recovery: scenario, verification: false)
    #expect(throws: VoicePanel.Problem.invalidCue) { try premature.action(remainingSeconds: 1) }
    #expect(premature.cancelled())
    premature.pressReadyForTesting()
    #expect(!premature.ready())
    premature.close()

    let earlyWaiting = try VoicePanel(recovery: scenario, verification: false)
    earlyWaiting.pressReadyForTesting()
    try earlyWaiting.show(.warmup)
    #expect(throws: VoicePanel.Problem.invalidCue) { try earlyWaiting.waiting() }
    #expect(earlyWaiting.cancelled())
    earlyWaiting.close()

    let stopped = try VoicePanel(recovery: scenario, verification: false)
    stopped.pressStopForTesting()
    #expect(stopped.cancelled())
    #expect(throws: VoicePanel.Problem.visibilityLost) { try stopped.action(remainingSeconds: 1) }
    stopped.close()

    let hidden = try VoicePanel(recovery: scenario, verification: false)
    hidden.pressReadyForTesting()
    try hidden.show(.warmup)
    hidden.hideForTesting()
    #expect(throws: VoicePanel.Problem.visibilityLost) { try hidden.action(remainingSeconds: 1) }
    #expect(hidden.cancelled())
    hidden.close()

    let closed = try VoicePanel(recovery: scenario, verification: false)
    closed.close()
    #expect(throws: VoicePanel.Problem.visibilityLost) { try closed.action(remainingSeconds: 1) }
    #expect(closed.cancelled())
}
