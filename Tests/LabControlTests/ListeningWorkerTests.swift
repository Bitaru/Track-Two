import ConversationCore
import Foundation
import Testing

@testable import LabControl

private func listeningStore() throws -> RunStore {
    try RunStore.create(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        command: "listen", selectionJSON: voiceSelection, inventory: nil, build: Data(), durationSeconds: 30)
}

@Test func t60ListeningClaimAndContract() throws {
    let store = try listeningStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    #expect(RunStore.validDuration(30, command: "listen"))
    #expect(!RunStore.validDuration(29, command: "listen"))
    #expect(throws: (any Error).self) {
        try RunStore.validateConfiguration(command: "listen", selectionJSON: Data("{}".utf8), inventory: nil)
    }
    try VoiceRunState.claim(store: store)
    #expect(throws: VoiceRunState.ClaimError.self) { try VoiceRunState.claim(store: store) }
}

@Test func t60ListeningRequiresConsentAndAllowsDeniedPlayback() throws {
    #expect(throws: ListeningOperation.Problem.self) {
        try ListeningOperation.approve(nil, microphoneAllowed: true)
    }
    let playback = ListeningChoice(source: .sample, conversation: false)
    #expect(try ListeningOperation.approve(playback, microphoneAllowed: false).source == .sample)
    #expect(throws: ListeningOperation.Problem.self) {
        try ListeningOperation.approve(ListeningChoice(source: .sample, conversation: true), microphoneAllowed: false)
    }
}

@Test func t60ListeningRejectsLateChoiceAndRevokedConversationPermission() throws {
    let url = URL(fileURLWithPath: "/tmp/media.wav")
    let conversation = ListeningChoice(source: .file(url), conversation: true)
    #expect(throws: ListeningOperation.Problem.promptTimeout) {
        try ListeningOperation.timelyChoice(conversation, now: 90, deadline: 90)
    }
    #expect(try ListeningOperation.timelyChoice(conversation, now: 89, deadline: 90)?.source == .file(url))
    #expect(throws: ListeningOperation.Problem.denied) {
        try ListeningOperation.checkPermission(conversation, status: { PermissionSnapshot.map(.denied) })
    }
    let playback = ListeningChoice(source: .file(url), conversation: false)
    try ListeningOperation.checkPermission(playback, status: { throw ListeningOperation.Problem.denied })
}

@Test func t60ListeningCancelledOrMissingSelectionDoesNotOpenPanel() throws {
    for cancelled in [false, true] {
        let store = try listeningStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        if cancelled {
            let data = try JSONEncoder().encode(Cancellation(runID: store.request.runID, token: store.request.token))
            try data.write(to: store.directory.appendingPathComponent("cancel.json"))
        }
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.denied) }, captureInventory: { [] })
        #expect(code == (cancelled ? RunOutcome.cancelled : .pending).exitCode)
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("listening.json").path))
    }
}

@Test func t60MacAudioRequiresStartAndIdleRoutesBeforeDispatch() throws {
    let choice = ListeningChoice(source: .macAudio, conversation: false)
    var calls = 0
    #expect(throws: ListeningOperation.Problem.noConsent) {
        try ListeningOperation.begin(nil, microphoneAllowed: true, idle: { true }, run: { _ in calls += 1 })
    }
    #expect(throws: ListeningOperation.Problem.busy) {
        try ListeningOperation.begin(choice, microphoneAllowed: true, idle: { false }, run: { _ in calls += 1 })
    }
    #expect(calls == 0)
    try ListeningOperation.begin(choice, microphoneAllowed: true, idle: { true }, run: { selected in
        #expect(selected.source == .macAudio)
        calls += 1
    })
    #expect(calls == 1)
    try ListeningOperation.begin(
        ListeningChoice(source: .sample, conversation: false), microphoneAllowed: false,
        idle: { throw ListeningOperation.Problem.busy },
        run: { selected in
            #expect(selected.source == .sample)
        })
}

@Test func t60ListeningRejectsUnapprovedDurationsBeforeDispatch() throws {
    var dispatched = false
    var checkedIdle = false
    let invalid = [
        ListeningChoice(source: .macAudio, conversation: false, duration: .fiveMinutes),
        ListeningChoice(source: .sample, conversation: false, duration: .fiveMinutes),
        ListeningChoice(source: .file(URL(fileURLWithPath: "/tmp/audio.wav")),
                        conversation: true, duration: .thirtyMinutes)
    ]
    for (index, choice) in invalid.enumerated() {
        let maximum: ListeningDuration = index == 0 ? .trial : .thirtyMinutes
        #expect(throws: ListeningOperation.Problem.invalidDuration) {
            try ListeningOperation.begin(choice, microphoneAllowed: true, maximumDuration: maximum, idle: {
                checkedIdle = true
                return true
            }, run: { _ in dispatched = true })
        }
    }
    #expect(!checkedIdle && !dispatched)
    let valid = ListeningChoice(source: .macAudio, conversation: false, duration: .fiveMinutes)
    try ListeningOperation.begin(valid, microphoneAllowed: false, maximumDuration: .thirtyMinutes,
                                 idle: { true }, run: { selected in
        #expect(selected.duration == .fiveMinutes)
        dispatched = true
    })
    #expect(dispatched)
}

@Test func t60MacAudioEvidenceMustMatchApprovedDuration() {
    var fixture = MacEvidenceFixture()
    #expect(ListeningOperation.outcome(fixture.measurement, approved: .fiveMinutes) == .failed)
    fixture.signal = 0
    #expect(ListeningOperation.outcome(fixture.measurement, approved: .fiveMinutes) == .failed)
    #expect(ListeningOperation.outcome(fixture.measurement, approved: .trial) == .pending)
}

@Test func t60MacAudioConversationNeedsMicrophoneBeforeDispatch() throws {
    var calls = 0
    let choice = ListeningChoice(source: .macAudio, conversation: true)
    #expect(throws: ListeningOperation.Problem.denied) {
        try ListeningOperation.begin(choice, microphoneAllowed: false, idle: { true }, run: { _ in calls += 1 })
    }
    #expect(calls == 0)
    try ListeningOperation.begin(choice, microphoneAllowed: true, idle: { true }, run: { _ in calls += 1 })
    #expect(calls == 1)
}

@Test func t60MacAudioFailuresKeepDistinctOutcomes() {
    let cases: [(MacAudioCaptureError, RunOutcome)] = [
        (.unsupported, .pending), (.permission, .pending), (.formatChanged, .failed),
        (.unavailable("tap", -1), .failed), (.cleanup("tap", -1), .error)
    ]
    for (error, expected) in cases {
        let result = ListeningOperation.failure(error)
        #expect(result.0 == expected)
        #expect(!result.1.isEmpty)
    }
    let busy = ListeningOperation.failure(ListeningOperation.Problem.busy)
    #expect(busy.0 == .pending)
    #expect(busy.1.contains("Pause"))
}

@Test func t40FormatListeningReportsTypedMicrophoneFailures() {
    for format in [CaptureFormatIssue.unstable, .malformedBuffer, .changed] {
        let input = InputFailure(stage: .inputB, role: .bInput, reason: .formatChanged,
                                 bInput: .init(sampleBuffers: 6, frames: 2_880), formatIssue: format)
        let preflight = OutputPreflight(
            synthetic: false, starts: [], issue: .format, recovered: false, inputFailure: input)
        let converted = ListeningMeasurement.Preflight(preflight)
        #expect(converted.inputFailure == input)
        let clip = ListeningOperation.preflightFailure(
            issue: converted.issue, recovered: converted.recovered, inputFailure: converted.inputFailure)
        let mac = ListeningOperation.failure(MacAudioSession.PreflightFailure(
            issue: .format, recovered: false, inputFailure: input))
        #expect(clip.0 == .failed && clip.1 == mac.1)
        #expect(clip.1.contains(input.diagnostic) && clip.1.contains("could not confirm"))
        #expect(!clip.1.contains("Mac audio format"))
        let capture = ListeningOperation.failure(MacAudioCaptureError.formatChanged)
        #expect(capture.1.contains("Mac audio format") && capture.1 != clip.1)
    }
}

@Test func t40FormatListeningKeepsOtherFailuresAndCleanupPrecedence() {
    let input = InputFailure(stage: .inputB, role: .bInput, reason: .formatChanged,
                             bInput: .init(), formatIssue: .changed)
    for issue in [SilentIssue.timing, .route, .cleanup] {
        let existing = ListeningOperation.preflightFailure(issue: issue, recovered: false)
        let withInput = ListeningOperation.preflightFailure(issue: issue, recovered: false, inputFailure: input)
        #expect(existing.0 == withInput.0 && existing.1 == withInput.1)
    }
    let permission = ListeningOperation.failure(ListeningOperation.Problem.denied)
    #expect(permission.0 == .pending && permission.1.contains("Microphone access"))
    let cleanup = ListeningOperation.failure(MacAudioCaptureError.cleanup("private", -1))
    #expect(cleanup.0 == .error && !cleanup.1.contains("private"))
}

@Test func t40FormatListeningReplaysLegacyPreflightWithoutChangingEvidence() throws {
    let legacy = """
    {"inputFailure":{"bInput":{"frames":2880,"nonzeroSamples":0,"sampleBuffers":6},\
    "reason":"formatChanged","role":"bInput","stage":"inputB"},\
    "issue":"format","recovered":true,"starts":[],"synthetic":false}
    """
    let decoded = try JSONDecoder().decode(ListeningMeasurement.Preflight.self, from: Data(legacy.utf8))
    #expect(decoded.inputFailure?.formatIssue == nil)
    let result = ListeningOperation.preflightFailure(
        issue: decoded.issue, recovered: decoded.recovered, inputFailure: decoded.inputFailure)
    #expect(result.1.contains("unsupported or changed input format"))
    #expect(!result.1.contains("could not confirm"))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    #expect(try encoder.encode(decoded) == Data(legacy.utf8))
}

struct MacEvidenceFixture {
    var synthetic = false
    var recovered = true
    var signal: UInt64 = 10
    var callbacks: UInt64 = 100
    var captureFrames: UInt64 = 1_440_000
    var invalidBlocks: UInt64 = 0
    var seconds = 30.0
    var requestedSeconds = 30.0
    var skew = 0.02
    var source = "macAudio"
    var sourceRate = 48_000.0
    var conversation = false
    var outputA = MacEvidenceFixture.lane(rate: 48_000)
    var outputB = MacEvidenceFixture.lane(rate: 44_100)

    static func lane(
        rate: Double, rendered: UInt64? = nil, consumed: UInt64 = 1_440_000,
        signal: (media: UInt64, voice: UInt64) = (10, 10), faults: UInt64 = 0
    ) -> MacAudioMeasurement.Lane {
        .init(format: .init(rate: rate, channels: 2), renderedFrames: rendered ?? UInt64(rate * 30),
              nonzeroFrames: signal.voice, consumedFrames: consumed, signalFrames: signal.media,
              underflows: faults, overflows: 0, droppedFrames: 0, duckedFrames: 0,
              voiceUnderflows: 0, voiceOverflows: 0, voiceDroppedFrames: 0,
              discontinuities: 0, invalidated: false, ducking: nil)
    }

    var measurement: MacAudioMeasurement {
        .init(source: source, sourceRate: sourceRate, seconds: seconds,
              capture: .init(callbacks: callbacks, frames: captureFrames, signalFrames: signal,
                             invalidBlocks: invalidBlocks),
              outputA: outputA, outputB: outputB, progressSkewSeconds: skew,
              preflight: .init(synthetic: synthetic, starts: [], issue: nil, recovered: recovered,
                               inputStages: conversation ? [] : nil), requestedSeconds: requestedSeconds)
    }
}

@Test func t60MacAudioLegacyReportDecodesWithoutDuckingDiagnostics() throws {
    let original = MacEvidenceFixture().measurement
    let encoded = try JSONEncoder().encode(original)
    let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let outputA = try #require(json["outputA"] as? [String: Any])
    let outputB = try #require(json["outputB"] as? [String: Any])
    #expect(outputA["ducking"] == nil && outputB["ducking"] == nil)
    let decoded = try JSONDecoder().decode(MacAudioMeasurement.self, from: encoded)
    #expect(decoded.outputA.ducking == nil && decoded.outputB.ducking == nil)
    #expect(decoded.completed == original.completed && decoded.transportComplete == original.transportComplete)
    #expect(decoded.outputA.duckedFrames == original.outputA.duckedFrames)
}

@Test func t60MacAudioEvidenceSeparatesTransportFromSignal() {
    var fixture = MacEvidenceFixture()
    #expect(fixture.measurement.transportComplete)
    #expect(fixture.measurement.completed)
    #expect(ListeningOperation.outcome(fixture.measurement) == .passed)

    fixture.synthetic = true
    #expect(fixture.measurement.transportComplete)
    #expect(!fixture.measurement.completed)
    #expect(ListeningOperation.outcome(fixture.measurement) == .failed)

    fixture.synthetic = false
    fixture.signal = 0
    #expect(fixture.measurement.silent)
    #expect(fixture.measurement.transportComplete)
    #expect(!fixture.measurement.completed)
    #expect(ListeningOperation.outcome(fixture.measurement) == .pending)

    fixture.outputA = MacEvidenceFixture.lane(rate: 48_000, faults: 1)
    #expect(!fixture.measurement.transportComplete)
    #expect(ListeningOperation.outcome(fixture.measurement) == .failed)
}

@Test func t60MacAudioEvidenceRequiresBothOutputsAndValidTiming() {
    var fixture = MacEvidenceFixture()
    fixture.outputB = MacEvidenceFixture.lane(rate: 44_100, rendered: 1_310_000)
    #expect(!fixture.measurement.transportComplete)
    fixture.outputB = MacEvidenceFixture.lane(rate: 44_100, consumed: 0)
    #expect(!fixture.measurement.transportComplete)
    fixture.outputB = MacEvidenceFixture.lane(rate: 44_100, signal: (0, 10))
    #expect(fixture.measurement.transportComplete)
    #expect(!fixture.measurement.completed)
    fixture.outputB = MacEvidenceFixture.lane(rate: 44_100)
    fixture.skew = 0.081
    #expect(!fixture.measurement.transportComplete)
    fixture.skew = 0.02
    fixture.seconds = 29
    #expect(!fixture.measurement.transportComplete)
    fixture.seconds = 30.081
    #expect(!fixture.measurement.transportComplete)
    fixture.seconds = 30
    fixture.sourceRate = .nan
    #expect(!fixture.measurement.transportComplete)
    fixture.sourceRate = 48_000
    fixture.outputA = MacEvidenceFixture.lane(rate: .infinity, rendered: 1_440_000)
    #expect(!fixture.measurement.transportComplete)
}

@Test func t60MacAudioEvidenceRequiresFullSupportedDuration() {
    for duration in [30.0, 300.0, 1_800.0] {
        var fixture = MacEvidenceFixture()
        fixture.requestedSeconds = duration
        fixture.seconds = duration + 0.02
        fixture.captureFrames = UInt64(48_000 * duration)
        fixture.outputA = MacEvidenceFixture.lane(
            rate: 48_000, rendered: UInt64(48_000 * (duration - duration * 0.0005)),
            consumed: UInt64(48_000 * (duration - duration * 0.0005)))
        fixture.outputB = MacEvidenceFixture.lane(
            rate: 44_100, rendered: UInt64(44_100 * duration),
            consumed: UInt64(48_000 * (duration - duration * 0.0005)))
        #expect(fixture.measurement.completed)
        fixture.skew = 0.081
        #expect(!fixture.measurement.transportComplete)
        fixture.skew = 0.02
        fixture.captureFrames = UInt64(48_000 * (duration - 2))
        #expect(!fixture.measurement.transportComplete)
        fixture.captureFrames = UInt64(48_000 * duration)
        fixture.outputB = MacEvidenceFixture.lane(rate: 44_100, rendered: UInt64(44_100 * duration), consumed: 100)
        #expect(!fixture.measurement.transportComplete)
        fixture.requestedSeconds = duration + 1
        #expect(!fixture.measurement.transportComplete)
    }
}

@Test func t60MacAudioEvidenceDistinguishesMediaAndVoice() {
    var fixture = MacEvidenceFixture()
    fixture.outputA = MacEvidenceFixture.lane(rate: 48_000, signal: (10, 0))
    fixture.outputB = MacEvidenceFixture.lane(rate: 44_100, signal: (10, 0))
    #expect(fixture.measurement.completed)
    fixture.conversation = true
    #expect(!fixture.measurement.completed)
    fixture.outputA = MacEvidenceFixture.lane(rate: 48_000)
    #expect(!fixture.measurement.completed)
    fixture.outputB = MacEvidenceFixture.lane(rate: 44_100)
    #expect(fixture.measurement.completed)
    fixture.conversation = false
    fixture.outputA = MacEvidenceFixture.lane(rate: 48_000, signal: (0, 10))
    #expect(!fixture.measurement.completed)
    fixture.outputA = MacEvidenceFixture.lane(rate: 48_000)
    fixture.outputB = MacEvidenceFixture.lane(rate: 44_100, signal: (0, 10))
    #expect(!fixture.measurement.completed)
    fixture.outputB = MacEvidenceFixture.lane(rate: 44_100, signal: (10, 0), faults: 1)
    #expect(!fixture.measurement.completed && !fixture.measurement.transportComplete)
}

@Test func t60MacAudioEvidenceRequiresCaptureAndRecoveredPreflight() {
    var fixture = MacEvidenceFixture()
    fixture.callbacks = 0
    #expect(!fixture.measurement.transportComplete)
    fixture.callbacks = 100
    fixture.captureFrames = 0
    #expect(!fixture.measurement.transportComplete)
    fixture.captureFrames = 1_440_000
    fixture.invalidBlocks = 1
    #expect(!fixture.measurement.transportComplete)
    fixture.invalidBlocks = 0
    fixture.recovered = false
    #expect(!fixture.measurement.transportComplete)
    fixture.recovered = true
    fixture.source = "other"
    #expect(!fixture.measurement.transportComplete)
}

@Test func t60ListeningOnlyPassesCleanMeasuredCompletion() {
    func measurement(completed: Bool, synthetic: Bool, recovered: Bool) -> ListeningMeasurement {
        let output = ListeningMeasurement.Output(
            format: .init(rate: 48_000, channels: 2), sourceFrames: 100, renderedFrames: 100,
            underflows: 0, overflows: 0, droppedFrames: 0, discontinuities: 0)
        return ListeningMeasurement(
            completed: completed, sourceRate: 48_000, sourceFrames: 100, outputA: output, outputB: output,
            progressSkewFrames: 0,
            preflight: .init(synthetic: synthetic, starts: [], issue: nil, recovered: recovered, inputStages: nil))
    }
    #expect(ListeningOperation.outcome(measurement(completed: true, synthetic: false, recovered: true)) == .passed)
    #expect(ListeningOperation.outcome(measurement(completed: true, synthetic: false, recovered: false)) == .failed)
    #expect(ListeningOperation.outcome(measurement(completed: false, synthetic: false, recovered: true)) == .failed)
    #expect(ListeningOperation.outcome(measurement(completed: true, synthetic: true, recovered: true)) == .failed)
}
