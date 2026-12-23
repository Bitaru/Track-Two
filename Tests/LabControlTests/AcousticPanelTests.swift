import ConversationCore
import Foundation
import Testing

@testable import LabControl

@Test @MainActor func t50AcousticPanelRendersAndFailsClosed() throws {
    guard let directory = ProcessInfo.processInfo.environment["INTERCOM_ACOUSTIC_PANEL_OUTPUT"],
        !directory.isEmpty
    else { return }
    let output = URL(fileURLWithPath: directory, isDirectory: true)
    for direction in ["ab", "ba"] {
        for series in ["pilot", "measure"] {
            let program = try #require(AcousticProgram(direction: direction, series: series))
            try t50AcousticPanelSequence(program, output: output)
        }
    }
    try t50AcousticPanelFailures()
}

@MainActor private func t50AcousticPanelSequence(_ program: AcousticProgram, output: URL) throws {
    let panel = try VoicePanel(acoustic: program)
    defer { panel.close() }
    let prefix = "acoustic-\(program.command)"
    func render(_ stage: String) throws {
        try panel.render(to: output.appendingPathComponent("\(prefix)-\(stage).png"))
    }
    let sender = program.direction == .aToB ? "A" : "B"
    let receiver = program.direction == .aToB ? "B" : "A"
    #expect(panel.state.instruction.stringValue.contains("Отправитель: \(sender)"))
    #expect(panel.state.instruction.stringValue.contains("Приёмник: \(receiver)"))
    let answersHidden = panel.state.answers.allSatisfy(\.isHidden)
    #expect(!panel.ready() && answersHidden)
    try render("ready")
    panel.pressReadyForTesting()
    #expect(panel.ready())
    try panel.show(.warmup)
    try render("warmup")
    for slot in 1...program.total {
        try panel.show(.acousticQuiet)
        if slot == 1 { try render("quiet") }
        try panel.show(.acousticPulse(slot))
        if slot == 1 { try render("pulse") }
        #expect(panel.state.heading.stringValue.contains("\(slot) / \(program.total)"))
        let answersHidden = panel.state.answers.allSatisfy(\.isHidden)
        #expect(answersHidden)
    }
    try panel.show(.acousticQuiet)
    try panel.show(.stopped)
    try render("completed")
    #expect(!panel.ready() && panel.response() == nil)
}

@MainActor private func t50AcousticPanelFailures() throws {
    let program = try #require(AcousticProgram(direction: "ab", series: "pilot"))
    do {
        let panel = try VoicePanel(acoustic: program)
        defer { panel.close() }
        panel.pressReadyForTesting()
        try panel.show(.warmup)
        #expect(throws: VoicePanel.Problem.self) { try panel.show(.acousticPulse(1)) }
        #expect(panel.cancelled() && !panel.ready())
        #expect(throws: VoicePanel.Problem.self) { try panel.show(.acousticQuiet) }
    }
    do {
        let panel = try VoicePanel(acoustic: program)
        defer { panel.close() }
        panel.pressReadyForTesting()
        panel.pressStopForTesting()
        #expect(panel.cancelled() && !panel.ready() && panel.response() == nil)
        #expect(throws: VoicePanel.Problem.self) { try panel.show(.warmup) }
    }
    do {
        let panel = try VoicePanel(acoustic: program)
        defer { panel.close() }
        panel.pressReadyForTesting()
        panel.state.panel.orderOut(nil)
        #expect(panel.cancelled() && !panel.ready())
        #expect(throws: VoicePanel.Problem.self) { try panel.show(.warmup) }
    }
}
