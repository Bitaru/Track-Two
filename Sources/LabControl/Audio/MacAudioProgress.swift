import Foundation
import RealtimeCore

struct MacAudioProgress {
    var lastTime: Double
    var lastCheck: Double
    private var captureAt: Double
    private var aAt: Double
    private var bAt: Double
    private var mediaAAt: Double
    private var mediaBAt: Double
    private var captured: UInt64 = 0
    private var framesA: UInt64 = 0
    private var framesB: UInt64 = 0
    private var consumedA: UInt64 = 0
    private var consumedB: UInt64 = 0
    var stagnant = 0
    private(set) var skew = 0.0

    init(start: Double) {
        lastTime = start
        lastCheck = start
        captureAt = start
        aAt = start
        bAt = start
        mediaAAt = start
        mediaBAt = start
    }

    mutating func sample(
        capture: any MacAudioCapture, patch: VoicePatch, now: Double, initial: (UInt64, UInt64)
    ) throws {
        let raw = lab_mac_audio_stats(capture.receiver)
        guard raw.invalid_blocks == 0 else { throw MacAudioSession.Problem.invalidInput }
        let statsA = patch.bToA.snapshot()
        let statsB = patch.aToB.snapshot()
        guard !statsA.invalidated && !statsB.invalidated,
              statsA.renderedFrames >= initial.0, statsB.renderedFrames >= initial.1 else {
            throw MacAudioSession.Problem.stalled
        }
        try advance(now: now, captured: raw.frames,
                    framesA: statsA.renderedFrames - initial.0, framesB: statsB.renderedFrames - initial.1)
        let mediaA = lab_voice_stream_stats(patch.bToA.handle).consumed_frames
        let mediaB = lab_voice_stream_stats(patch.aToB.handle).consumed_frames
        guard mediaA >= consumedA, mediaB >= consumedB else { throw MacAudioSession.Problem.stalled }
        if mediaA != consumedA { consumedA = mediaA; mediaAAt = now }
        if mediaB != consumedB { consumedB = mediaB; mediaBAt = now }
        skew = max(skew, abs(Double(mediaA) - Double(mediaB)) / capture.rate)
        guard skew <= 0.08, now - mediaAAt < 2, now - mediaBAt < 2 else {
            throw MacAudioSession.Problem.stalled
        }
    }

    private mutating func advance(now: Double, captured: UInt64, framesA: UInt64, framesB: UInt64) throws {
        guard captured >= self.captured, framesA >= self.framesA, framesB >= self.framesB else {
            throw MacAudioSession.Problem.stalled
        }
        if captured != self.captured { self.captured = captured; captureAt = now }
        if framesA != self.framesA { self.framesA = framesA; aAt = now }
        if framesB != self.framesB { self.framesB = framesB; bAt = now }
        guard now - captureAt < 2, now - aAt < 2, now - bAt < 2 else {
            throw MacAudioSession.Problem.stalled
        }
    }
}
