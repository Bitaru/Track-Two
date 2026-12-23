import ConversationCore
import Foundation
import Testing

@testable import LabControl

// Called by the opt-in identity panel harness so only one panel is visible at a time.
@MainActor func voicePanelsRenderAndRespond(output: URL) throws {
    func render(_ panel: VoicePanel, _ name: String) throws {
        try panel.render(to: output.appendingPathComponent("voice-\(name).png"))
    }

    let solo = try VoicePanel(solo: true)
    defer { solo.close() }
    try render(solo, "solo-ready")
    #expect(!solo.ready())
    #expect(solo.response() == nil)
    solo.pressReadyForTesting()
    #expect(solo.ready())
    try solo.show(.warmup)
    try render(solo, "warmup")
    let answers: [VoiceAnswer] = [.left, .right, .both, .neither]
    for round in 1...4 {
        try solo.show(.listen(round))
        try render(solo, "listen-\(round)")
        solo.pressAnswerForTesting(round - 1)
        #expect(solo.response() == nil)
        try solo.show(.answer(round))
        try render(solo, "answer-\(round)")
        solo.pressAnswerForTesting(round - 1)
        solo.pressAnswerForTesting((round % 4))
        try solo.show(.answer(round))
        #expect(solo.response() == answers[round - 1])
        #expect(solo.response() == nil)
        solo.pressAnswerForTesting(round - 1)
        #expect(solo.response() == nil)
    }
    solo.pressStopForTesting()
    #expect(solo.cancelled())
    #expect(!solo.ready())
    #expect(solo.response() == nil)
    try render(solo, "manual-stop")
    try solo.show(.stopped)
    try render(solo, "stopped")
    solo.close()
    try voiceBridgePanelRendersAndFailsClosed(output: output)
    try outputControlPanelsRenderAndRespond(output: output)
    try outputControlPitchPairsRenderAndRespond(output: output)
}

@MainActor private func outputControlPanelsRenderAndRespond(output: URL) throws {
    for mode in [OutputMode.bOnly, .bDuplex, .bAddMicA, .bAddOutputA, .baMics, .abNoMics] {
        let panel = try VoicePanel(outputMode: mode)
        defer { panel.close() }
        func render(_ name: String) throws {
            try panel.render(to: output.appendingPathComponent("control-\(mode.rawValue)-\(name).png"))
        }
        try render("ready")
        #expect(!panel.ready())
        panel.pressReadyForTesting()
        #expect(panel.ready())
        try panel.show(.warmup)
        try render("warmup")
        for round in 1...4 {
            try panel.show(.listen(round))
            try render("listen-\(round)")
            panel.pressAnswerForTesting(3)
            #expect(panel.response() == nil)
            try panel.show(.answer(round))
            try render("answer-\(round)")
            panel.pressAnswerForTesting(3)
            #expect(panel.response() == .neither)
        }
        panel.pressStopForTesting()
        #expect(panel.cancelled())
        #expect(panel.response() == nil)
        panel.close()
    }
}

@MainActor private func outputControlPitchPairsRenderAndRespond(output: URL) throws {
    let panel = try VoicePanel(outputMode: .pitchPairs)
    defer { panel.close() }
    func render(_ name: String) throws {
        try panel.render(to: output.appendingPathComponent("control-pitch-pairs-\(name).png"))
    }
    try render("ready")
    #expect(!panel.ready())
    panel.pressAnswerForTesting(0)
    #expect(panel.response() == nil)
    panel.pressReadyForTesting()
    #expect(panel.ready())
    try panel.show(.warmup)
    try render("warmup")
    for (tone, name) in [(VoiceTone.low, "low"), (.high, "high")] {
        try panel.show(.reference(tone))
        try render("reference-\(name)")
        panel.pressAnswerForTesting(0)
        #expect(panel.response() == nil)
    }
    let answers: [VoiceAnswer] = [.low, .high, .both, .neither]
    for round in 1...16 {
        let index = (round - 1) % answers.count
        try panel.show(.listen(round))
        try render("listen-\(round)")
        if round > 1 {
            try panel.show(.answer(round - 1))
            panel.pressAnswerForTesting(index)
            #expect(panel.response() == nil)
        }
        panel.pressAnswerForTesting(index)
        #expect(panel.response() == nil)
        try panel.show(.answer(round))
        try render("answer-\(round)")
        panel.pressAnswerForTesting(index)
        panel.pressAnswerForTesting((index + 1) % answers.count)
        try panel.show(.answer(round))
        #expect(panel.response() == answers[index])
        #expect(panel.response() == nil)
        panel.pressAnswerForTesting(index)
        #expect(panel.response() == nil)
    }
    #expect(throws: VoicePanel.Problem.invalidCue) { try panel.show(.listen(17)) }
    #expect(panel.cancelled())
    let lowerBound = try VoicePanel(outputMode: .pitchPairs)
    defer { lowerBound.close() }
    lowerBound.pressReadyForTesting()
    #expect(throws: VoicePanel.Problem.invalidCue) { try lowerBound.show(.answer(0)) }
    #expect(lowerBound.cancelled())
}

@MainActor private func voiceBridgePanelRendersAndFailsClosed(output: URL) throws {
    func render(_ panel: VoicePanel, _ name: String) throws {
        try panel.render(to: output.appendingPathComponent("voice-\(name).png"))
    }

    let bridge = try VoicePanel(solo: false)
    defer { bridge.close() }
    try render(bridge, "bridge-ready")
    #expect(!bridge.ready())
    bridge.pressReadyForTesting()
    #expect(bridge.ready())
    try bridge.show(.warmup)
    try render(bridge, "bridge-warmup")
    let routes: [(VoiceDirection, String)] = [
        (.aToB, "a-to-b"), (.bToA, "b-to-a"), (.both, "both"), (.silent, "silent")
    ]
    for (direction, name) in routes {
        try bridge.show(.route(direction))
        try render(bridge, name)
    }
    bridge.hideForTesting()
    #expect(bridge.cancelled())
    #expect(!bridge.ready())
    #expect(bridge.response() == nil)
    do {
        try bridge.show(.warmup)
        Issue.record("Hidden voice panel accepted a cue")
    } catch VoicePanel.Problem.visibilityLost {}
    bridge.close()
    try voiceBridgeAbortAndWrongCues()

    let stopped = try VoicePanel(solo: true)
    defer { stopped.close() }
    stopped.pressReadyForTesting()
    try stopped.show(.answer(1))
    stopped.pressAnswerForTesting(0)
    stopped.pressStopForTesting()
    #expect(stopped.cancelled())
    #expect(stopped.response() == nil)
    stopped.pressAnswerForTesting(1)
    #expect(stopped.response() == nil)
}

@MainActor private func voiceBridgeAbortAndWrongCues() throws {
    let beforeReady = try VoicePanel(solo: false)
    defer { beforeReady.close() }
    #expect(throws: VoicePanel.Problem.invalidCue) { try beforeReady.show(.route(.aToB)) }
    #expect(!beforeReady.ready())
    beforeReady.pressStopForTesting()
    beforeReady.pressReadyForTesting()
    #expect(beforeReady.cancelled())
    #expect(!beforeReady.ready())
    #expect(throws: VoicePanel.Problem.visibilityLost) { try beforeReady.show(.warmup) }
    beforeReady.close()

    let stopped = try VoicePanel(solo: false)
    defer { stopped.close() }
    stopped.pressReadyForTesting()
    try stopped.show(.route(.both))
    stopped.pressStopForTesting()
    #expect(stopped.cancelled())
    #expect(throws: VoicePanel.Problem.visibilityLost) { try stopped.show(.route(.both)) }
    stopped.close()

    let closed = try VoicePanel(solo: false)
    closed.pressReadyForTesting()
    closed.close()
    closed.pressReadyForTesting()
    #expect(closed.cancelled())
    #expect(!closed.ready())
    #expect(throws: VoicePanel.Problem.visibilityLost) { try closed.show(.route(.aToB)) }

    for cue: VoiceCue in [.answer(1), .listen(1), .reference(.low)] {
        let panel = try VoicePanel(solo: false)
        panel.pressReadyForTesting()
        #expect(throws: VoicePanel.Problem.invalidCue) { try panel.show(cue) }
        #expect(panel.cancelled())
        panel.pressAnswerForTesting(0)
        #expect(panel.response() == nil)
        #expect(throws: VoicePanel.Problem.visibilityLost) { try panel.show(.warmup) }
        panel.close()
    }
    try voiceBridgeCompletedAndSoloCues()
}

@MainActor private func voiceBridgeCompletedAndSoloCues() throws {
    let completed = try VoicePanel(solo: false)
    completed.pressReadyForTesting()
    try completed.show(.stopped)
    completed.pressReadyForTesting()
    #expect(!completed.ready())
    #expect(throws: VoicePanel.Problem.visibilityLost) { try completed.show(.route(.both)) }
    completed.close()

    let solo = try VoicePanel(solo: true)
    defer { solo.close() }
    solo.pressReadyForTesting()
    #expect(throws: VoicePanel.Problem.invalidCue) { try solo.show(.route(.aToB)) }
    #expect(solo.cancelled())
}
