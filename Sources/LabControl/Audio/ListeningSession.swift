import ConversationCore
import Foundation
import RealtimeCore

struct ListeningMeasurement: Codable, Sendable {
    struct Output: Codable, Sendable {
        let format: SilentRoutes.Format
        let sourceFrames: UInt32
        let renderedFrames: UInt64
        let underflows: UInt64
        let overflows: UInt64
        let droppedFrames: UInt64
        let discontinuities: UInt64
    }
    struct Preflight: Codable, Sendable {
        let synthetic: Bool
        let starts: [OutputStart]
        let issue: SilentIssue?
        let recovered: Bool
        let inputStages: [OutputInputStage]?
        var inputFailure: InputFailure?
    }
    let completed: Bool
    let sourceRate: Double
    let sourceFrames: UInt32
    let outputA: Output?
    let outputB: Output?
    let progressSkewFrames: UInt32
    let preflight: Preflight
}

extension ListeningMeasurement.Preflight {
    init(_ preflight: OutputPreflight) {
        self.init(synthetic: preflight.synthetic, starts: preflight.starts, issue: preflight.issue,
                  recovered: preflight.recovered, inputStages: preflight.inputStages,
                  inputFailure: preflight.inputFailure)
    }
}

struct ListeningBinding {
    let endpoints: [String: Endpoint]
    let readiness: ListeningReadiness
}

struct ListeningSession {
    let clip: ListeningClip
    let conversation: Bool

    private var frameCount: UInt32 { UInt32(clip.stereo.count / 2) }
    private var duration: Double { Double(frameCount) / clip.rate }

    enum Problem: Error { case invalidClip, invalidMix, timeout, invalidClock }

    struct BodyResult {
        let outputA: ListeningMeasurement.Output
        let outputB: ListeningMeasurement.Output
        let progressSkewFrames: UInt32
    }

    func run(
        binding: ListeningBinding,
        mix: () -> ListeningMix, started: () throws -> Void,
        event: (String, String) throws -> Void, cancelled: () -> Bool
    ) throws -> ListeningMeasurement {
        try validate(clip)
        var result: BodyResult?
        let preflight = try OutputTransport.withListening(
            endpoints: binding.endpoints,
            options: .init(conversation: conversation, readiness: binding.readiness, release: .strict),
            event: event, cancelled: cancelled
        ) { transport in
            result = try runValidatedBody(transport: transport, mix: mix, started: started, cancelled: cancelled)
        }
        if cancelled() {
            try MacAudioSession.throwIfPreflightFailed(preflight)
            throw IndependentCapture.Problem.cancelled
        }
        let destinationA = result?.outputA
        let destinationB = result?.outputB
        let frames = frameCount
        let skew = result?.progressSkewFrames ?? 0
        return ListeningMeasurement(
            completed: destinationA?.sourceFrames == frames && destinationB?.sourceFrames == frames
                && preflight.issue == nil && preflight.recovered,
            sourceRate: clip.rate, sourceFrames: frames,
            outputA: destinationA, outputB: destinationB, progressSkewFrames: skew,
            preflight: .init(preflight))
    }

    func runBody(
        transport: any VoiceTransport,
        mix: () -> ListeningMix, started: () throws -> Void, cancelled: () -> Bool
    ) throws -> BodyResult {
        try validate(clip)
        return try runValidatedBody(transport: transport, mix: mix, started: started, cancelled: cancelled)
    }

    private func runValidatedBody(
        transport: any VoiceTransport,
        mix: () -> ListeningMix, started: () throws -> Void, cancelled: () -> Bool
    ) throws -> BodyResult {
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        let patch = try VoicePatch(routes: transport.routes, limitSeconds: duration + 5)
        defer { patch.select(.silent) }
        let frames = frameCount
        let prepared = clip.stereo.withUnsafeBufferPointer { samples in
            lab_voice_prepare_media(patch.bToA.handle, samples.baseAddress!, frames, clip.rate) == 1 &&
            lab_voice_prepare_media(patch.aToB.handle, samples.baseAddress!, frames, clip.rate) == 1
        }
        guard prepared else { throw Problem.invalidClip }
        let current = mix()
        try Self.apply(current, patch: patch)
        try transport.connect(patch, microphones: conversation)
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        try started()
        if cancelled() { throw IndependentCapture.Problem.cancelled }
        patch.select(.both)
        return try renderLoop(
            transport: transport, patch: patch, current: current, mix: mix, cancelled: cancelled)
    }

    private func renderLoop(
        transport: any VoiceTransport, patch: VoicePatch,
        current initialMix: ListeningMix, mix: () -> ListeningMix, cancelled: () -> Bool
    ) throws -> BodyResult {
        var current = initialMix
        let start = transport.now()
        guard start.isFinite else { throw Problem.invalidClock }
        var last = start
        var stagnant = 0
        var skew: UInt32 = 0
        while true {
            if cancelled() { throw IndependentCapture.Problem.cancelled }
            try transport.poll()
            let time = transport.now()
            guard time.isFinite, time >= last else { throw Problem.invalidClock }
            stagnant = time == last ? stagnant + 1 : 0
            guard stagnant < 100 else { throw Problem.invalidClock }
            last = time
            guard time - start <= duration + 3 else { throw Problem.timeout }
            let updated = mix()
            if updated != current { try Self.apply(updated, patch: patch); current = updated }
            let left = lab_voice_media_frames(patch.bToA.handle)
            let right = lab_voice_media_frames(patch.aToB.handle)
            skew = max(skew, left > right ? left - right : right - left)
            if left >= frameCount && right >= frameCount {
                patch.select(.silent)
                return BodyResult(outputA: output(patch.bToA, format: transport.routes.aOutput, frames: left),
                                  outputB: output(patch.aToB, format: transport.routes.bOutput, frames: right),
                                  progressSkewFrames: skew)
            }
            transport.sleep(0.02)
        }
    }

    private func validate(_ clip: ListeningClip) throws {
        guard clip.rate.isFinite, (8_000...192_000).contains(clip.rate), !clip.stereo.isEmpty,
            clip.stereo.count.isMultiple(of: 2), Double(clip.stereo.count / 2) <= clip.rate * 30,
            UInt32(exactly: clip.stereo.count / 2) != nil, clip.stereo.allSatisfy(\.isFinite)
        else { throw Problem.invalidClip }
    }

    static func apply(_ value: ListeningMix, patch: VoicePatch) throws {
        let gains = [value.movieA, value.movieB, value.partnerA, value.partnerB]
        guard gains.allSatisfy({ $0.isFinite && (0...1).contains($0) })
        else { throw Problem.invalidMix }
        lab_voice_set_mix(
            patch.bToA.handle, value.movieA, value.partnerA, value.ducking ? 1 : 0, value.muted ? 1 : 0)
        lab_voice_set_mix(
            patch.aToB.handle, value.movieB, value.partnerB, value.ducking ? 1 : 0, value.muted ? 1 : 0)
    }

    private func output(
        _ lane: VoiceLane, format: SilentRoutes.Format, frames: UInt32
    ) -> ListeningMeasurement.Output {
        let stats = lane.snapshot()
        return .init(format: format, sourceFrames: frames, renderedFrames: stats.renderedFrames,
                     underflows: stats.underflows, overflows: stats.overflows,
                     droppedFrames: stats.droppedFrames, discontinuities: stats.discontinuities)
    }
}
