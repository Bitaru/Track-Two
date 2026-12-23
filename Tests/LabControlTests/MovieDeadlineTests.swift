import ConversationCore
import Testing

@testable import LabControl

#if TRACK_TWO_BETA
// Advance virtual time across the quiet middle, but process only short real PCM windows.
private final class T62MovieTransport: VoiceTransport {
    let base: T60SessionTransport
    var routes: SilentRoutes.Snapshot { base.routes }
    var fault: String?
    var jumped = false
    var mutedWindow = false
    var unmutedWindow = false
    init(_ capture: T60SessionCapture) { base = T60SessionTransport(capture) }
    func connect(_ patch: VoicePatch, microphones: Bool) throws {
        base.microphoneA = 0.3
        base.microphoneB = 0.3
        try base.connect(patch, microphones: microphones)
    }
    func poll() throws {
        if base.time >= 10_799 {
            if fault == "disconnect" { throw VoiceTransportFailure() }
            if fault == "invalidation" { base.patch?.bToA.invalidate() }
        }
        try base.poll()
    }
    func now() -> Double { base.now() }
    func sleep(_ seconds: Double) {
        let jumpAfterCallbacks = !jumped && base.time >= 0.3
        base.sleep(seconds)
        if jumpAfterCallbacks {
            base.time = 10_798
            jumped = true
        } else if base.time >= 10_798.2 && base.time < 10_798.5 {
            mutedWindow = true
        } else if base.time >= 10_798.5 {
            unmutedWindow = true
        }
        if fault == "timeout", base.time >= 10_799 { base.clockJump = 5 }
    }
}

@Test func t62MovieRealSessionRendersAndUnwindsNearDeadline() throws {
    for conversation in [false, true] {
        for fault in ["none", "stop", "disconnect", "invalidation", "timeout"] {
            let capture = T60SessionCapture()
            let transport = T62MovieTransport(capture)
            transport.fault = fault
            var started = false
            let session = MacAudioSession(conversation: conversation, duration: .movie)
            let callbacks = MacAudioSession.Callbacks(mix: {
                var mix = ListeningMix()
                mix.muted = transport.base.time >= 10_798.2 && transport.base.time < 10_798.5
                return mix
            }, started: { started = true }, cancelled: {
                fault == "stop" && transport.base.time >= 10_799
            })
            do {
                let result = try session.runCapture(capture, callbacks: callbacks, setup: { _, body in
                    try body(transport)
                    return OutputPreflight(synthetic: true, starts: [], issue: nil, recovered: true)
                }, authorize: {})
                #expect(fault == "none")
                #expect(result.seconds >= 10_800 && result.seconds <= 10_800.02)
                #expect(result.capture.signalFrames > 0 && result.outputA.signalFrames > 0)
                #expect(result.outputB.signalFrames > 0)
            } catch IndependentCapture.Problem.cancelled {
                #expect(fault == "stop")
            } catch is VoiceTransportFailure {
                #expect(fault == "disconnect")
            } catch MacAudioSession.Problem.stalled {
                #expect(fault == "invalidation")
            } catch MacAudioSession.Problem.timeout {
                #expect(fault == "timeout")
            } catch {
                Issue.record("Unexpected movie session failure: \(error)")
            }
            #expect(started && capture.starts == 1 && capture.stops == 1)
            #expect(transport.mutedWindow && transport.unmutedWindow)
            let patch = try #require(transport.base.patch)
            #expect(transport.base.microphones == conversation)
            for lane in [patch.bToA, patch.aToB] {
                #expect(lane.snapshot().renderedFrames > 0)
                var output = [Float](repeating: 1, count: 32)
                _ = output.withUnsafeMutableBufferPointer {
                    lane.render($0.baseAddress!, frames: 16, channels: 2)
                }
                #expect(output.allSatisfy { $0 == 0 })
            }
        }
    }
}

@Test func t62MovieLaneBudgetRejectsExcess() throws {
    for rate in [24_000.0, 48_000.0] {
        _ = try VoiceLane(inputRate: rate, outputRate: rate, limitSeconds: 10_807)
        #expect(throws: VoiceLane.CreationError.self) {
            try VoiceLane(inputRate: rate, outputRate: rate, limitSeconds: 10_807.001)
        }
    }
}
#endif
