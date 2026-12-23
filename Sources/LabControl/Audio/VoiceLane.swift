import Foundation
import RealtimeCore

struct VoiceStats: Codable, Equatable, Sendable {
    let inputRate, outputRate, correctionPPM, peak: Double
    let acceptedFrames, renderedFrames, nonzeroFrames, underflows, overflows: UInt64
    let droppedFrames, discontinuities: UInt64
    let queuedFrames, highWaterFrames, capacityFrames: Int
    let invalidated: Bool
}

final class VoiceLane: @unchecked Sendable {
    let handle: OpaquePointer
    let inputRate, outputRate: Double

    enum CreationError: Error { case invalidConfiguration }

    init(inputRate: Double, outputRate: Double, limitSeconds: Double) throws {
        guard let handle = lab_voice_create(inputRate, outputRate, limitSeconds) else {
            throw CreationError.invalidConfiguration
        }
        self.handle = handle
        self.inputRate = inputRate
        self.outputRate = outputRate
    }

    deinit { lab_voice_release(handle) }

    func enable(_ active: Bool) { lab_voice_enable(handle, active ? 1 : 0) }
    func enableShifted() -> Int { Int(lab_voice_enable_shifted(handle)) }
    func invalidate() { lab_voice_invalidate(handle) }
    func quiescent() -> Bool { lab_voice_quiescent(handle) != 0 }

    func push(_ data: UnsafeRawPointer, frames: Int, float32: Bool) -> Bool {
        guard let count = UInt32(exactly: frames) else { return false }
        return lab_voice_push(handle, data, count, float32 ? 1 : 0) == 1
    }

    func render(_ data: UnsafeMutablePointer<Float>, frames: Int, channels: Int) -> Int32 {
        guard let count = UInt32(exactly: frames), let channelCount = UInt32(exactly: channels) else { return -1 }
        return lab_voice_render(handle, data, count, channelCount)
    }

    func snapshot() -> VoiceStats {
        var raw = LabVoiceSnapshot()
        lab_voice_snapshot(handle, &raw)
        return VoiceStats(
            inputRate: raw.input_rate, outputRate: raw.output_rate,
            correctionPPM: raw.correction_ppm, peak: raw.peak,
            acceptedFrames: raw.accepted_frames, renderedFrames: raw.rendered_frames,
            nonzeroFrames: raw.nonzero_frames, underflows: raw.underflows, overflows: raw.overflows,
            droppedFrames: raw.dropped_frames, discontinuities: raw.discontinuities,
            queuedFrames: Int(raw.queued_frames), highWaterFrames: Int(raw.high_water_frames),
            capacityFrames: Int(raw.capacity_frames), invalidated: raw.invalidated != 0)
    }
}
