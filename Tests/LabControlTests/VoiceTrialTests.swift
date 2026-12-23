import ConversationCore
import Testing

@testable import LabControl

private final class VoiceReadyPrompts: VoicePrompts {
    var approved = false
    var stopped = false
    func ready() -> Bool { approved }
    func cancelled() -> Bool { stopped }
    func show(_ cue: VoiceCue) throws {}
    func response() -> VoiceAnswer? { nil }
    func close() {}
}

@Test func voiceMeasurementTransportFailureOverridesResponseTimeout() {
    let preflight = SilentMeasurement(
        synthetic: false, order: .ab, windows: [], transitions: [], finding: nil,
        stage: .second, issue: .route, recovered: true)
    let timeout = VoiceTrial.measurement(preflight: preflight, phases: [], rounds: [], issue: .responseTimeout)
    #expect(timeout.issue == .transport)
    #expect(timeout.outcome(command: "solo-ab") == .failed)
    let attachment = VoiceTrial.measurement(preflight: preflight, phases: [], rounds: [], issue: .attachment)
    #expect(attachment.issue == .attachment)
    let noIssue = VoiceTrial.measurement(preflight: preflight, phases: [], rounds: [], issue: nil)
    #expect(noIssue.issue == .transport)
}

@Test func voiceReadinessRequiresApprovalAndEmitsHeartbeat() throws {
    let prompts = VoiceReadyPrompts()
    var clock = 0.0
    var heartbeats = 0
    try VoiceTrial.awaitReady(
        prompts, event: { _, _ in heartbeats += 1 }, cancelled: { false },
        now: { clock },
        sleep: { interval in
            clock += interval
            if clock >= 2 { prompts.approved = true }
        })
    #expect(heartbeats >= 1 && clock >= 2)
}

@Test func voiceReadinessRejectsApprovalAtDeadline() {
    let prompts = VoiceReadyPrompts()
    var clock = 0.0
    #expect(throws: VoiceTrial.Problem.self) {
        try VoiceTrial.awaitReady(
            prompts, event: { _, _ in }, cancelled: { false },
            now: { clock },
            sleep: { _ in
                clock = 15
                prompts.approved = true
            })
    }
}

@Test func voiceReadinessTimesOutOrStopsBeforeOpeningStreams() {
    let prompts = VoiceReadyPrompts()
    var clock = 0.0
    #expect(throws: VoiceTrial.Problem.self) {
        try VoiceTrial.awaitReady(
            prompts, event: { _, _ in }, cancelled: { false },
            now: { clock }, sleep: { clock += $0 })
    }
    prompts.stopped = true
    #expect(throws: IndependentCapture.Problem.self) {
        try VoiceTrial.awaitReady(
            prompts, event: { _, _ in }, cancelled: { false },
            now: { clock }, sleep: { clock += $0 })
    }
}
