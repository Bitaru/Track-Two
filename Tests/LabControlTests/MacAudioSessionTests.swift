import AudioToolbox
import ConversationCore
import Foundation
import RealtimeCore
import Testing

@testable import LabControl

@Test func t60SessionRoutesLatePauseAndChangedSignalWithBothVoiceModes() throws {
    for conversation in [false, true] {
        let capture = T60SessionCapture()
        let transport = T60SessionTransport(capture)
        transport.signal = { time in time < 5 || (time > 12 && time < 17) ? 0 : (time < 20 ? 0.3 : -0.3) }
        transport.delayB = true
        let result = try t60RunSession(capture, transport, conversation: conversation)
        #expect(result.transportComplete && !result.completed && !result.silent)
        #expect(transport.heardA == Set([-1, 0, 1]) && transport.heardB == Set([-1, 0, 1]))
        #expect(!transport.callbackFailed && !transport.renderFailed)
        #expect(result.capture.signalFrames > 0 && result.outputA.signalFrames > 0 && result.outputB.signalFrames > 0)
        #expect(result.seconds >= 30 && result.seconds <= 30.08 && capture.starts == 1 && capture.stops == 1)
        #expect(transport.microphones == conversation)
    }
}

@Test func t60SessionDuckingDiagnosticsFollowOppositeVoiceAndSerialize() throws {
    for speakingA in [false, true] {
        let capture = T60SessionCapture()
        let transport = T60SessionTransport(capture)
        transport.microphoneA = speakingA ? 0.3 : 0
        transport.microphoneB = speakingA ? 0 : 0.3
        let result = try t60RunSession(capture, transport, conversation: true)
        let laneA = try #require(result.outputA.ducking)
        let laneB = try #require(result.outputB.ducking)
        let speaking = speakingA ? laneB : laneA
        let silent = speakingA ? laneA : laneB
        #expect(laneA.observedFrames > 0 && laneB.observedFrames > 0)
        #expect(laneA.enabledFrames == laneA.observedFrames && laneB.enabledFrames == laneB.observedFrames)
        #expect(speaking.partnerThresholdFrames > 0 && speaking.triggerFrames > 0)
        #expect(silent.partnerThresholdFrames == 0 && silent.triggerFrames == 0)
        #expect((speakingA ? result.outputB.duckedFrames : result.outputA.duckedFrames) > 0)

        let data = try JSONEncoder().encode(result)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for (key, lane) in [("outputA", laneA), ("outputB", laneB)] {
            let output = try #require(json[key] as? [String: Any])
            let ducking = try #require(output["ducking"] as? [String: UInt64])
            #expect(ducking == [
                "observedFrames": lane.observedFrames, "enabledFrames": lane.enabledFrames,
                "partnerThresholdFrames": lane.partnerThresholdFrames, "triggerFrames": lane.triggerFrames
            ])
            #expect(output["duckedFrames"] != nil)
        }
    }
}

@Test func t60SessionDuckingDisabledStillObservesPartnerVoice() throws {
    let capture = T60SessionCapture()
    let transport = T60SessionTransport(capture)
    transport.microphoneB = 0.3
    var mix = ListeningMix()
    mix.ducking = false
    let result = try t60RunSession(capture, transport, conversation: true, mix: mix)
    let diagnostics = try #require(result.outputA.ducking)
    #expect(diagnostics.observedFrames > 0 && diagnostics.enabledFrames == 0)
    #expect(diagnostics.partnerThresholdFrames > 0 && diagnostics.triggerFrames == 0)
    #expect(result.outputA.duckedFrames == 0)
}

@Test func t60SessionPlaybackOnlyOmitsDuckingDiagnostics() throws {
    let capture = T60SessionCapture()
    let result = try t60RunSession(capture, T60SessionTransport(capture))
    #expect(result.outputA.ducking == nil && result.outputB.ducking == nil)
    let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
    for key in ["outputA", "outputB"] {
        let lane = try #require(json[key] as? [String: Any])
        #expect(lane["ducking"] == nil && lane["duckedFrames"] != nil)
    }
}

@Test func t60SessionUsesListeningPreflightWithSyntheticCapture() throws {
    for conversation in [false, true] {
        let capture = T60SessionCapture()
        let fixture = BridgeFixture()
        let transport = try fixture.transport()
        var startedAt: Double?
        fixture.onSleep = {
            var samples = [Float](repeating: 0.3, count: 1_920)
            samples.withUnsafeMutableBytes { bytes in
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                _ = lab_mac_audio_io(0, nil, &buffers, nil, nil, nil, UnsafeMutableRawPointer(capture.receiver))
            }
        }
        let result = try MacAudioSession(conversation: conversation).runCapture(
            capture, callbacks: .init(mix: { ListeningMix() }, started: {
                #expect(fixture.renderedA.isEmpty && fixture.renderedB.isEmpty)
                startedAt = fixture.now()
            }, cancelled: { false }),
            setup: { stop, body in
                try transport.runListening(
                    options: .init(conversation: conversation, readiness: ListeningReadiness(), release: .strict),
                    event: { _, _ in }, cancelled: stop, body: body)
            }, authorize: {})
        let start = try #require(startedAt)
        #expect(start > 0 && start < 15)
        #expect(result.preflight.synthetic && !result.completed && result.transportComplete)
        #expect(result.capture.signalFrames > 0 && result.outputA.signalFrames > 0 && result.outputB.signalFrames > 0)
        #expect(!fixture.renderedA.isEmpty && !fixture.renderedB.isEmpty)
        #expect(capture.starts == 1 && capture.stops == 1)
        #expect(fixture.silent.sinks.allSatisfy { !$0.running })
        #expect(fixture.sessions.allSatisfy { !$0.running && $0.stops > 0 })
    }
}

@Test func t60SessionPreflightFailureRetainsIncidentAndRecovery() throws {
    for issue in [SilentIssue.timing, .route] {
        let capture = T60SessionCapture()
        var started = false
        do {
            _ = try MacAudioSession(conversation: false).runCapture(
                capture, callbacks: .init(mix: { ListeningMix() }, started: { started = true }, cancelled: { false }),
                setup: { _, _ in
                    OutputPreflight(synthetic: false, starts: [], issue: issue, recovered: false)
                }, authorize: {})
            Issue.record("Expected a preflight failure")
        } catch let failure as MacAudioSession.PreflightFailure {
            #expect(failure.issue == issue && !failure.recovered)
        }
        #expect(!started && capture.stops == 1)
    }
}

@Test func t40FormatMacPreflightPreservesInputFailureAndStopsCapture() throws {
    let input = InputFailure(stage: .inputB, role: .bInput, reason: .formatChanged,
                             bInput: .init(sampleBuffers: 6, frames: 2_880), formatIssue: .unstable)
    let preflight = OutputPreflight(
        synthetic: false, starts: [], issue: .format, recovered: false, inputFailure: input)
    let capture = T60SessionCapture()
    let callbacks = MacAudioSession.Callbacks(mix: { ListeningMix() }, started: {}, cancelled: { false })
    do {
        _ = try MacAudioSession(conversation: true).runCapture(
            capture, callbacks: callbacks, setup: { _, _ in preflight }, authorize: {})
        Issue.record("Expected a preflight failure")
    } catch let failure as MacAudioSession.PreflightFailure {
        #expect(failure.inputFailure == input && failure.issue == .format && !failure.recovered)
    }
    #expect(capture.stops == 1)

    let completedCapture = T60SessionCapture()
    let transport = T60SessionTransport(completedCapture)
    let measurement = try MacAudioSession(conversation: true).runCapture(
        completedCapture, callbacks: callbacks, setup: { _, body in
            try body(transport)
            return preflight
        }, authorize: {})
    #expect(measurement.preflight.inputFailure == input)
    #expect(completedCapture.stops == 1)
}

@Test func t60SessionPreservesPostBodyIssueAndTapCleanup() throws {
    let capture = T60SessionCapture()
    let transport = T60SessionTransport(capture)
    let session = MacAudioSession(conversation: false)
    let callbacks = MacAudioSession.Callbacks(mix: { ListeningMix() }, started: {}, cancelled: { false })
    let measurement = try session.runCapture(capture, callbacks: callbacks, setup: { _, body in
        try body(transport)
        return OutputPreflight(synthetic: false, starts: [], issue: .timing, recovered: false)
    }, authorize: {})
    #expect(measurement.preflight.issue == .timing && !measurement.preflight.recovered)
    #expect(measurement.capture.frames > 0 && capture.stops == 1)

    let failedCapture = T60SessionCapture()
    failedCapture.stopFailure = .cleanup("close", -1)
    #expect(throws: MacAudioCaptureError.cleanup("close", -1)) {
        try session.runCapture(failedCapture, callbacks: callbacks, setup: { _, _ in
            OutputPreflight(synthetic: false, starts: [], issue: .timing, recovered: false)
        }, authorize: {})
    }
    #expect(failedCapture.stops == 1)

    let cleanupCapture = T60SessionCapture()
    cleanupCapture.stopFailure = .cleanup("close", -1)
    let cleanupTransport = T60SessionTransport(cleanupCapture)
    #expect(throws: MacAudioCaptureError.cleanup("close", -1)) {
        try t60RunSession(cleanupCapture, cleanupTransport)
    }
    #expect(cleanupCapture.stops == 1)
}

@Test func t60SessionStopDuringReleasePreservesPreflightAndCaptureCleanupPrecedence() throws {
    let input = InputFailure(stage: .inputB, role: .bInput, reason: .formatChanged,
                             bInput: .init(sampleBuffers: 6, frames: 2_880), formatIssue: .unstable)
    for (issue, recovered) in [(SilentIssue.format, false), (.cleanup, true)] {
        for captureFails in [false, true] {
            let capture = T60SessionCapture()
            if captureFails { capture.stopFailure = .cleanup("close", -1) }
            let transport = T60SessionTransport(capture)
            var stopped = false
            do {
                _ = try MacAudioSession(conversation: false).runCapture(
                    capture, callbacks: .init(mix: { ListeningMix() }, started: {}, cancelled: { stopped }),
                    setup: { _, body in
                        try body(transport)
                        stopped = true
                        return OutputPreflight(
                            synthetic: false, starts: [], issue: issue, recovered: recovered, inputFailure: input)
                    }, authorize: {})
                Issue.record("Expected release failure")
            } catch let failure as MacAudioSession.PreflightFailure {
                #expect(!captureFails)
                #expect(failure.issue == issue && failure.recovered == recovered && failure.inputFailure == input)
            } catch let failure as MacAudioCaptureError {
                #expect(captureFails && failure == .cleanup("close", -1))
            }
            #expect(capture.starts == 1 && capture.stops == 1)
        }
    }

    let capture = T60SessionCapture()
    let transport = T60SessionTransport(capture)
    var stopped = false
    do {
        _ = try MacAudioSession(conversation: false).runCapture(
            capture, callbacks: .init(mix: { ListeningMix() }, started: {}, cancelled: { stopped }),
            setup: { _, body in
                try body(transport)
                stopped = true
                return OutputPreflight(synthetic: true, starts: [], issue: nil, recovered: true)
            }, authorize: {})
        Issue.record("Expected cancellation")
    } catch IndependentCapture.Problem.cancelled {
    }
    #expect(capture.starts == 1 && capture.stops == 1)
}

@Test func t60SessionMonitorFailureDoesNotHideFailedRelease() throws {
    let capture = T60SessionCapture()
    let input = InputFailure(stage: .inputB, role: .bInput, reason: .formatChanged,
                             bInput: .init(sampleBuffers: 6, frames: 2_880), formatIssue: .unstable)
    do {
        _ = try MacAudioSession(conversation: false).runCapture(
            capture, callbacks: .init(mix: { ListeningMix() }, started: {}, cancelled: { false }),
            setup: { stop, _ in
                var samples = [Float](repeating: 0.3, count: 32)
                samples.withUnsafeMutableBytes { bytes in
                    var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                    _ = lab_mac_audio_io(
                        0, nil, &buffers, nil, nil, nil, UnsafeMutableRawPointer(capture.receiver))
                }
                #expect(stop())
                return OutputPreflight(
                    synthetic: false, starts: [], issue: .format, recovered: false, inputFailure: input)
            }, authorize: {})
        Issue.record("Expected release failure")
    } catch let failure as MacAudioSession.PreflightFailure {
        #expect(failure.issue == .format && !failure.recovered && failure.inputFailure == input)
    }
    #expect(capture.starts == 1 && capture.stops == 1)
}

@Test func t60SessionStopAfterSinkStartPreservesFailedRelease() throws {
    let capture = T60SessionCapture()
    let fixture = BridgeFixture()
    let transport = try fixture.transport()
    var stopped = false
    fixture.silent.failStop = true
    fixture.onSinkStart = { _ in stopped = true }
    do {
        _ = try MacAudioSession(conversation: false).runCapture(
            capture, callbacks: .init(mix: { ListeningMix() }, started: {}, cancelled: { stopped }),
            setup: { stop, body in
                try transport.runListening(
                    options: .init(conversation: false, readiness: ListeningReadiness(), release: .strict),
                    event: { _, _ in }, cancelled: stop, body: body)
            }, authorize: {})
        Issue.record("Expected release failure")
    } catch let failure as MacAudioSession.PreflightFailure {
        #expect(!failure.recovered || failure.issue == .cleanup)
    }
    #expect(stopped && capture.starts == 1 && capture.stops == 1)
    #expect(fixture.silent.sinks.contains { $0.starts == 1 && $0.stops == 1 })
    #expect(fixture.silent.sinks.allSatisfy { !$0.running })
}

@Test func t60SessionSilenceIsNotACompletedPass() throws {
    let capture = T60SessionCapture()
    let transport = T60SessionTransport(capture)
    transport.signal = { _ in 0 }
    let result = try t60RunSession(capture, transport)
    #expect(result.silent && !result.completed && result.transportComplete && result.capture.frames > 0)
}

@Test func t60SessionCancellationAfterStreamingDisablesBothLanes() throws {
    let capture = T60SessionCapture()
    let transport = T60SessionTransport(capture)
    #expect(throws: IndependentCapture.Problem.self) {
        try t60RunSession(capture, transport, cancelled: { transport.time >= 1 })
    }
    let patch = try #require(transport.patch)
    #expect(patch.bToA.snapshot().renderedFrames > 0 && patch.aToB.snapshot().renderedFrames > 0)
    #expect(capture.stops == 1)
    for lane in [patch.bToA, patch.aToB] {
        var input = [Float](repeating: 0.5, count: 480)
        _ = input.withUnsafeMutableBytes { lane.push($0.baseAddress!, frames: 480, float32: true) }
        var output = [Float](repeating: 1, count: 960)
        let status = output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 480, channels: 2) }
        #expect(status == 0 && output.allSatisfy { $0 == 0 })
    }
}

@Test func t60SessionRejectsMalformedAndOneSidedStalls() throws {
    for invalid in [false, true] {
        let capture = T60SessionCapture()
        let transport = T60SessionTransport(capture)
        transport.invalid = invalid
        transport.haltB = !invalid
        #expect(throws: MacAudioSession.Problem.self) { try t60RunSession(capture, transport) }
        #expect(capture.stops == 1)
    }
}

@Test func t60SessionRejectsLateCaptureLossAndMediaDesynchronization() throws {
    for invalidCapture in [false, true] {
        let capture = T60SessionCapture()
        let transport = T60SessionTransport(capture)
        if invalidCapture {
            transport.invalidAfter = 29
        } else {
            transport.haltBAfter = 29
        }
        #expect(throws: MacAudioSession.Problem.self) { try t60RunSession(capture, transport) }
        #expect(capture.stops == 1 && transport.time >= 29)
    }
}

@Test func t60SessionCancellationPermissionAndCleanupPrecedence() throws {
    let capture = T60SessionCapture()
    let transport = T60SessionTransport(capture)
    #expect(throws: IndependentCapture.Problem.self) { try t60RunSession(capture, transport, cancelled: { true }) }
    #expect(capture.starts == 0 && capture.stops == 1)
    let denied = T60SessionCapture()
    let deniedTransport = T60SessionTransport(denied)
    #expect(throws: ListeningOperation.Problem.self) {
        try t60RunSession(denied, deniedTransport, conversation: true,
                          authorize: { throw ListeningOperation.Problem.denied })
    }
    #expect(denied.starts == 1 && denied.stops == 1 && deniedTransport.patch == nil)
    let partial = T60SessionCapture()
    partial.startFailure = .permission
    partial.stopFailure = .cleanup("close", -1)
    let partialTransport = T60SessionTransport(partial)
    #expect(throws: MacAudioCaptureError.cleanup("close", -1)) { try t60RunSession(partial, partialTransport) }
    #expect(partial.stops == 1 && partialTransport.patch == nil)
}

@Test func t60SessionRejectsInvalidAndTimedOutClocks() throws {
    for jump in [-1.0, 40.0] {
        let capture = T60SessionCapture()
        let transport = T60SessionTransport(capture)
        transport.clockAfterFirst = jump
        #expect(throws: MacAudioSession.Problem.self) { try t60RunSession(capture, transport) }
        #expect(capture.stops == 1)
    }
}

@Test func t60SessionRechecksPermissionBeforeBinding() throws {
    let capture = T60SessionCapture()
    let transport = T60SessionTransport(capture)
    var checks = 0
    #expect(throws: ListeningOperation.Problem.self) {
        try t60RunSession(capture, transport, conversation: true, authorize: {
            checks += 1
            if checks == 2 { throw ListeningOperation.Problem.denied }
        })
    }
    #expect(checks == 2 && transport.patch == nil && capture.stops == 1)
}

@Test func t60SessionTransportAndCaptureFailureCloseTap() throws {
    let capture = T60SessionCapture()
    let transport = T60SessionTransport(capture)
    transport.fail = true
    #expect(throws: VoiceTransportFailure.self) { try t60RunSession(capture, transport) }
    #expect(capture.stops == 1)
    let changed = T60SessionCapture()
    changed.checkFailure = .formatChanged
    let other = T60SessionTransport(changed)
    #expect(throws: MacAudioCaptureError.formatChanged) { try t60RunSession(changed, other) }
    #expect(changed.stops == 1 && other.patch == nil)
}
