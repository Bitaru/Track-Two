import ConversationCore
import Foundation
import RealtimeCore

struct MacAudioSession {
    let conversation: Bool
    var duration: ListeningDuration = .trial

    enum Problem: Error { case invalidInput, stalled, timeout, invalidClock }
    struct PreflightFailure: Error {
        let issue: SilentIssue?
        let recovered: Bool
        var inputFailure: InputFailure?
    }
    static func throwIfPreflightFailed(_ preflight: OutputPreflight) throws {
        if !preflight.recovered || preflight.issue != nil || preflight.inputFailure != nil {
            throw PreflightFailure(issue: preflight.issue, recovered: preflight.recovered,
                                   inputFailure: preflight.inputFailure)
        }
    }

    typealias Setup = (
        _ cancelled: () -> Bool, _ body: (any VoiceTransport) throws -> Void
    ) throws -> OutputPreflight

    struct Callbacks {
        let mix: () -> ListeningMix
        let started: () throws -> Void
        let cancelled: () -> Bool
    }

    static func withContinuousCapture<T>(_ body: (any MacAudioCapture) throws -> T) throws -> T {
        guard #available(macOS 14.2, *) else { throw MacAudioCaptureError.unsupported }
        return try withContinuousCapture(SystemAudioCapture(), body)
    }

    static func withContinuousCapture<T>(
        _ capture: any MacAudioCapture, _ body: (any MacAudioCapture) throws -> T
    ) throws -> T {
        let result: T
        do {
            try capture.start()
            result = try body(capture)
        } catch {
            do { try capture.stop() } catch { throw error }
            throw error
        }
        try capture.stop()
        return result
    }

    func run(
        capture: any MacAudioCapture, binding: ListeningBinding, release: ListeningRelease, callbacks: Callbacks,
        event: (String, String) throws -> Void
    ) throws -> MacAudioMeasurement {
        try execute(capture, callbacks: callbacks, setup: { stop, body in
            try OutputTransport.withListening(
                endpoints: binding.endpoints,
                options: .init(conversation: conversation, readiness: binding.readiness, release: release),
                event: event, cancelled: stop, body: body)
        }, authorize: {
            if self.conversation, try PermissionSnapshot.status().status != .authorized {
                throw ListeningOperation.Problem.denied
            }
        })
    }

    func runCapture(
        _ capture: any MacAudioCapture, callbacks: Callbacks, setup: Setup, authorize: @escaping () throws -> Void
    ) throws -> MacAudioMeasurement {
        let measurement: MacAudioMeasurement
        do {
            if callbacks.cancelled() { throw IndependentCapture.Problem.cancelled }
            try capture.start()
            measurement = try execute(capture, callbacks: callbacks, setup: setup, authorize: authorize)
        } catch {
            lab_mac_audio_stop(capture.receiver)
            do { try capture.stop() } catch { throw error }
            throw error
        }
        try capture.stop()
        return measurement
    }

    private func execute(
        _ capture: any MacAudioCapture, callbacks: Callbacks, setup: Setup, authorize: @escaping () throws -> Void
    ) throws -> MacAudioMeasurement {
        if callbacks.cancelled() { throw IndependentCapture.Problem.cancelled }
        try authorize()
        try inspect(capture)
        let monitor = PreflightMonitor(capture: capture, cancelled: callbacks.cancelled)
        var body: BodyResult?
        let preflight: OutputPreflight
        do {
            preflight = try setup({ monitor.shouldStop() }, { transport in
                if let failure = monitor.failure { throw failure }
                body = try runBody(capture, transport: transport, callbacks: callbacks, authorize: authorize)
            })
        } catch {
            if let failure = monitor.failure { throw failure }
            throw error
        }
        if let failure = monitor.failure {
            try Self.throwIfPreflightFailed(preflight)
            throw failure
        }
        if callbacks.cancelled() {
            try Self.throwIfPreflightFailed(preflight)
            throw IndependentCapture.Problem.cancelled
        }
        guard let body else {
            throw PreflightFailure(issue: preflight.issue, recovered: preflight.recovered,
                                   inputFailure: preflight.inputFailure)
        }
        return MacAudioMeasurement(
            source: "macAudio", sourceRate: capture.rate, seconds: body.seconds, capture: body.capture,
            outputA: body.outputA, outputB: body.outputB, progressSkewSeconds: body.skew,
            preflight: .init(preflight),
            requestedSeconds: duration.rawValue)
    }

    private final class PreflightMonitor {
        let capture: any MacAudioCapture
        let cancelled: () -> Bool
        var failure: Error?
        var lastCheck = ProcessInfo.processInfo.systemUptime

        init(capture: any MacAudioCapture, cancelled: @escaping () -> Bool) {
            self.capture = capture
            self.cancelled = cancelled
        }

        func shouldStop() -> Bool {
            if cancelled() { return true }
            if lab_mac_audio_stats(capture.receiver).invalid_blocks != 0 {
                failure = Problem.invalidInput
                return true
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCheck >= 0.5 {
                lastCheck = now
                do { try capture.check() } catch { failure = error; return true }
            }
            return false
        }
    }

    private struct BodyResult {
        let seconds: Double
        let capture: MacAudioMeasurement.Capture
        let outputA, outputB: MacAudioMeasurement.Lane
        let skew: Double
    }

    private func inspect(_ capture: any MacAudioCapture) throws {
        try capture.check()
        guard capture.rate.isFinite, (8_000...192_000).contains(capture.rate) else {
            throw MacAudioCaptureError.formatChanged
        }
        guard lab_mac_audio_stats(capture.receiver).invalid_blocks == 0 else { throw Problem.invalidInput }
    }

    private func runBody(
        _ capture: any MacAudioCapture, transport: any VoiceTransport, callbacks: Callbacks,
        authorize: () throws -> Void
    ) throws -> BodyResult {
        if callbacks.cancelled() { throw IndependentCapture.Problem.cancelled }
        try authorize()
        try inspect(capture)
        // At +500 ppm a three-hour output clock consumes 5.4 extra seconds of frames.
        let frameBudget = duration.rawValue + max(3, ceil(duration.rawValue * 0.0005) + 1)
        let patch = try VoicePatch(routes: transport.routes, limitSeconds: frameBudget)
        defer { lab_mac_audio_stop(capture.receiver); patch.select(.silent) }
        guard lab_mac_audio_bind(capture.receiver, patch.bToA.handle, patch.aToB.handle, capture.rate) == 1 else {
            throw MacAudioCaptureError.unavailable("bind receiver", 0)
        }
        try ListeningSession.apply(callbacks.mix(), patch: patch)
        try inspect(capture)
        try authorize()
        if callbacks.cancelled() { throw IndependentCapture.Problem.cancelled }
        try transport.connect(patch, microphones: conversation)
        if callbacks.cancelled() { throw IndependentCapture.Problem.cancelled }
        try callbacks.started()
        if callbacks.cancelled() { throw IndependentCapture.Problem.cancelled }
        patch.select(.both)
        return try render(capture, transport: transport, patch: patch, callbacks: callbacks)
    }

    private func render(
        _ capture: any MacAudioCapture, transport: any VoiceTransport, patch: VoicePatch, callbacks: Callbacks
    ) throws -> BodyResult {
        var current = callbacks.mix()
        try ListeningSession.apply(current, patch: patch)
        let start = transport.now()
        guard start.isFinite else { throw Problem.invalidClock }
        let initialA = patch.bToA.snapshot().renderedFrames
        let initialB = patch.aToB.snapshot().renderedFrames
        var progress = MacAudioProgress(start: start)
        while true {
            if callbacks.cancelled() { throw IndependentCapture.Problem.cancelled }
            try transport.poll()
            let now = transport.now()
            guard now.isFinite, now >= progress.lastTime else { throw Problem.invalidClock }
            progress.stagnant = now == progress.lastTime ? progress.stagnant + 1 : 0
            guard progress.stagnant < 100 else { throw Problem.invalidClock }
            progress.lastTime = now
            if now - progress.lastCheck >= 0.5 { try inspect(capture); progress.lastCheck = now }
            let updated = callbacks.mix()
            try updateMix(updated, current: &current, patch: patch)
            try progress.sample(capture: capture, patch: patch, now: now, initial: (initialA, initialB))
            let elapsed = now - start
            guard elapsed <= duration.rawValue + 3 else { throw Problem.timeout }
            if elapsed >= duration.rawValue {
                try inspect(capture)
                patch.select(.silent)
                lab_mac_audio_stop(capture.receiver)
                return result(capture, patch: patch, routes: transport.routes, seconds: elapsed, skew: progress.skew)
            }
            transport.sleep(0.02)
        }
    }

    private func updateMix(_ updated: ListeningMix, current: inout ListeningMix, patch: VoicePatch) throws {
        if updated != current { try ListeningSession.apply(updated, patch: patch); current = updated }
    }

    private func result(
        _ capture: any MacAudioCapture, patch: VoicePatch, routes: SilentRoutes.Snapshot,
        seconds: Double, skew: Double
    ) -> BodyResult {
        let raw = lab_mac_audio_stats(capture.receiver)
        return BodyResult(seconds: seconds,
                          capture: .init(callbacks: raw.callbacks, frames: raw.frames,
                                         signalFrames: raw.signal_frames, invalidBlocks: raw.invalid_blocks),
                          outputA: lane(patch.bToA, format: routes.aOutput),
                          outputB: lane(patch.aToB, format: routes.bOutput), skew: skew)
    }

    private func lane(_ lane: VoiceLane, format: SilentRoutes.Format) -> MacAudioMeasurement.Lane {
        let voice = lane.snapshot()
        let stream = lab_voice_stream_stats(lane.handle)
        return .init(format: format, renderedFrames: voice.renderedFrames, nonzeroFrames: voice.nonzeroFrames,
                     consumedFrames: stream.consumed_frames, signalFrames: stream.signal_frames,
                     underflows: stream.underflows, overflows: stream.overflows, droppedFrames: stream.dropped_frames,
                     duckedFrames: stream.ducked_frames, voiceUnderflows: voice.underflows,
                     voiceOverflows: voice.overflows, voiceDroppedFrames: voice.droppedFrames,
                     discontinuities: voice.discontinuities, invalidated: voice.invalidated,
                     ducking: conversation ? .init(observedFrames: stream.duck_observed_frames,
                                                   enabledFrames: stream.duck_enabled_frames,
                                                   partnerThresholdFrames: stream.partner_threshold_frames,
                                                   triggerFrames: stream.duck_trigger_frames) : nil)
    }
}
