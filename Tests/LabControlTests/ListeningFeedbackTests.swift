import ConversationCore
import Testing

@testable import LabControl

@Test func t60ListeningReportsTransportAndRecoverySeparately() {
    let timing = ListeningOperation.failure(MacAudioSession.PreflightFailure(issue: .timing, recovered: false))
    #expect(timing.0 == .failed)
    #expect(timing.1.contains("fell behind") && timing.1.contains("could not confirm"))
    #expect(!timing.1.contains("permission") && !timing.1.contains("access"))
    let route = ListeningOperation.preflightFailure(issue: .route, recovered: true)
    #expect(route.0 == .failed && route.1.contains("route"))
    #expect(!route.1.contains("could not confirm"))
    let cleanup = ListeningOperation.preflightFailure(issue: .cleanup, recovered: false)
    #expect(cleanup.1.contains("cleanup") && cleanup.1.contains("could not confirm"))
    let unavailable = ListeningOperation.failure(MacAudioCaptureError.unavailable("tap", -1))
    #expect(!unavailable.1.contains("access"))
    let permission = ListeningOperation.failure(MacAudioCaptureError.permission)
    #expect(permission.0 == .pending && permission.1.contains("System Settings"))
    let tapCleanup = ListeningOperation.failure(MacAudioCaptureError.cleanup("tap", -1))
    #expect(tapCleanup.0 == .error && tapCleanup.1.contains("cleanup"))
}

@Test func t60ListeningCleanupOutranksTimeoutAndStop() throws {
    for issue in [SilentIssue.cleanup, .timing, .route] {
        do {
            try ListeningOperation.requireSafeRelease(issue: issue, recovered: false)
            Issue.record("Expected unconfirmed release")
        } catch let failure as MacAudioSession.PreflightFailure {
            #expect(failure.issue == issue && !failure.recovered)
            let result = ListeningOperation.failure(failure, timedOut: true, cancelled: true)
            #expect(result.0 == .failed && result.1.hasSuffix(ListeningSelection.Feedback.releaseWarning))
        }
    }
    #expect(throws: MacAudioSession.PreflightFailure.self) {
        try ListeningOperation.requireSafeRelease(issue: .cleanup, recovered: true)
    }
    try ListeningOperation.requireSafeRelease(issue: .route, recovered: true)
    let tap = ListeningOperation.failure(MacAudioCaptureError.cleanup("private", -1),
                                         timedOut: true, cancelled: true)
    #expect(tap.0 == .error && tap.1 == ListeningSelection.Feedback.cleanup)
    let stopped = ListeningOperation.failure(IndependentCapture.Problem.cancelled,
                                             timedOut: false, cancelled: true)
    #expect(stopped.0 == .cancelled)
}

@Test func t60ListeningUnsafeOutranksTimeoutAndStop() {
    let unsafe = ListeningOperation.failure(ListeningArbitration.Problem.unsafe,
                                             timedOut: true, cancelled: true)
    #expect(unsafe.0 == .error && unsafe.1 == ListeningSelection.Feedback.unsafe)
}

@Test func t60ListeningProblemsUseApprovedDistinctFeedback() {
    let cases: [(MacAudioSession.Problem, String)] = [
        (.stalled, ListeningSelection.Feedback.stalled),
        (.timeout, ListeningSelection.Feedback.timeout),
        (.invalidInput, ListeningSelection.Feedback.invalidInput),
        (.invalidClock, ListeningSelection.Feedback.invalidClock)
    ]
    for (problem, message) in cases {
        let result = ListeningOperation.failure(problem)
        #expect(result.0 == .failed && result.1 == message)
        #expect(ListeningSelection.Feedback.approved.contains(result.1))
        #expect(result.1 != ListeningSelection.Feedback.microphonePermission)
        #expect(result.1 != ListeningSelection.Feedback.audioPermission)
    }
}

@Test func t60PlaybackPreservesClipFailureUnlessStopped() throws {
    let output = ListeningMeasurement.Output(
        format: .init(rate: 48_000, channels: 2), sourceFrames: 100, renderedFrames: 100,
        underflows: 0, overflows: 0, droppedFrames: 0, discontinuities: 0)
    let measurement = ListeningMeasurement(
        completed: false, sourceRate: 48_000, sourceFrames: 100, outputA: output, outputB: output,
        progressSkewFrames: 0,
        preflight: .init(synthetic: false, starts: [], issue: .cleanup, recovered: false, inputStages: nil))
    guard case .clip(let retained) = try ListeningPlayback.finish(.clip(measurement), stopped: false) else {
        Issue.record("Expected clip measurement")
        return
    }
    #expect(retained.preflight.issue == .cleanup && !retained.preflight.recovered)
    #expect(ListeningOperation.outcome(retained) == .failed)
    #expect(throws: MacAudioSession.PreflightFailure.self) {
        try ListeningPlayback.finish(.clip(measurement), stopped: true)
    }
}

@Test func t60PlaybackPreservesMeasurementsUnlessStopped() throws {
    var fixture = MacEvidenceFixture()
    fixture.recovered = false
    let failed = fixture.measurement
    guard case .mac(let retained) = try ListeningPlayback.finish(.mac(failed), stopped: false) else {
        Issue.record("Expected Mac audio measurement")
        return
    }
    #expect(!retained.preflight.recovered)
    #expect(ListeningOperation.outcome(retained) == ListeningOperation.outcome(failed))
    #expect(throws: MacAudioSession.PreflightFailure.self) {
        try ListeningPlayback.finish(.mac(failed), stopped: true)
    }
    fixture.recovered = true
    #expect(throws: IndependentCapture.Problem.self) {
        try ListeningPlayback.finish(.mac(fixture.measurement), stopped: true)
    }
    guard case .mac(let clean) = try ListeningPlayback.finish(.mac(fixture.measurement), stopped: false) else {
        Issue.record("Expected Mac audio measurement")
        return
    }
    #expect(ListeningOperation.outcome(clean) == ListeningOperation.outcome(fixture.measurement))
}
