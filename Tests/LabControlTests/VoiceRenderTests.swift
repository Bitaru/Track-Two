import AudioToolbox
import CoreAudio
import Dispatch
import RealtimeCore
import Testing

@testable import LabControl

private struct VoiceRenderResult {
    let status: Int32
    let samples: [Float]
    let flags: UInt32
}

private func voiceRender(_ sink: OpaquePointer, frames: Int = 64, channels: Int = 2) -> VoiceRenderResult {
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    var samples = [Float](repeating: 1, count: frames * channels)
    var flags: UInt32 = AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue
    let status = samples.withUnsafeMutableBytes { bytes in
        list[0] = AudioBuffer(
            mNumberChannels: UInt32(channels), mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        return lab_silence_test_render(
            sink, list.unsafeMutablePointer, MemoryLayout<AudioBufferList>.size, UInt32(frames), &flags)
    }
    return VoiceRenderResult(status: status, samples: samples, flags: flags)
}

private func voiceFeed(_ lane: VoiceLane, value: Float = 0.2) -> Bool {
    let samples = [Float](repeating: value, count: 2400)
    return samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: samples.count, float32: true) }
}

@Test func voiceOutputRequiresExplicitAttachmentAndEnable() throws {
    let sink = try #require(lab_silence_test_create(2, 128, 0))
    defer { lab_silence_destroy(sink) }
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    var result = voiceRender(sink)
    #expect(result.status == 0 && result.samples.allSatisfy { $0 == 0 })
    #expect(result.flags & AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue != 0)
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    #expect(lab_silence_attach_voice(sink, lane.handle) != 0)
    result = voiceRender(sink)
    #expect(result.status == 0 && result.samples.allSatisfy { $0 == 0 })
    lane.enable(true)
    #expect(voiceFeed(lane))
    result = voiceRender(sink)
    #expect(result.status == 0 && result.samples.allSatisfy { abs($0 - 0.05) < 0.00001 })
    #expect(result.flags & AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue == 0)
    lane.enable(false)
    result = voiceRender(sink)
    #expect(result.status == 0 && result.samples.allSatisfy { $0 == 0 })
    #expect(result.flags & AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue != 0)
}

@Test func voiceOutputRejectsIncompatibleAndSharedBindings() throws {
    let stereo = try #require(lab_silence_test_create(2, 128, 0))
    let other = try #require(lab_silence_test_create(1, 128, 0))
    let planar = try #require(lab_silence_test_create(2, 128, 1))
    let surround = try #require(lab_silence_test_create(3, 128, 0))
    let unknown = try #require(lab_silence_test_create_with_rate(2, 128, 0, 0))
    defer {
        lab_silence_destroy(stereo)
        lab_silence_destroy(other)
        lab_silence_destroy(planar)
        lab_silence_destroy(surround)
        lab_silence_destroy(unknown)
    }
    let wrongRate = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 2)
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(stereo, wrongRate.handle) != 0)
    #expect(lab_silence_attach_voice(planar, lane.handle) != 0)
    #expect(lab_silence_attach_voice(surround, lane.handle) != 0)
    #expect(lab_silence_attach_voice(unknown, lane.handle) != 0)
    #expect(lab_silence_attach_voice(stereo, lane.handle) == 0)
    #expect(lab_silence_attach_voice(other, lane.handle) != 0)
}

@Test func voiceOutputMonoAndInvalidation() throws {
    let sink = try #require(lab_silence_test_create(1, 128, 0))
    defer { lab_silence_destroy(sink) }
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    lane.enable(true)
    #expect(voiceFeed(lane))
    let audible = voiceRender(sink, channels: 1)
    #expect(audible.status == 0 && audible.samples.allSatisfy { abs($0 - 0.05) < 0.00001 })
    lane.invalidate()
    let silent = voiceRender(sink, channels: 1)
    #expect(silent.status == 0 && silent.samples.allSatisfy { $0 == 0 })
    #expect(silent.flags & AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue != 0)
}

@Test func voiceOutputRejectsMalformedBuffer() throws {
    let sink = try #require(lab_silence_test_create(2, 128, 0))
    defer { lab_silence_destroy(sink) }
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    lane.enable(true)
    #expect(voiceFeed(lane))
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    var samples = [Float](repeating: 1, count: 128)
    var flags: UInt32 = 0
    let status = samples.withUnsafeMutableBytes { bytes in
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        return lab_silence_test_render(sink, list.unsafeMutablePointer, MemoryLayout<AudioBufferList>.size, 64, &flags)
    }
    #expect(status != 0 && lane.snapshot().invalidated)
    #expect(flags & AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue != 0)
    #expect(voiceRender(sink).samples.allSatisfy { $0 == 0 })
}

@Test func voiceOutputFaultAndStopInvalidateOldSpeech() throws {
    let sink = try #require(lab_silence_test_create(2, 128, 0))
    let next = try #require(lab_silence_test_create(2, 128, 0))
    defer {
        lab_silence_destroy(sink)
        lab_silence_destroy(next)
    }
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    lane.enable(true)
    #expect(voiceFeed(lane))
    let malformed = voiceRender(sink, frames: 129)
    #expect(malformed.status != 0)
    #expect(lane.snapshot().invalidated)
    let stopped = voiceRender(sink)
    #expect(stopped.samples.allSatisfy { $0 == 0 })
    #expect(lab_silence_stop(sink) == 0)
    #expect(lab_silence_attach_voice(next, lane.handle) != 0)
    let fresh = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(next, fresh.handle) == 0)
    let silent = voiceRender(next)
    #expect(silent.status == 0 && silent.samples.allSatisfy { $0 == 0 })
}

@Test func voiceOutputDeviceChangeClosesQueuedSpeechBeforePolling() throws {
    let sink = try #require(lab_silence_test_create(2, 128, 0))
    let next = try #require(lab_silence_test_create(2, 128, 0))
    defer {
        lab_silence_destroy(sink)
        lab_silence_destroy(next)
    }
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    lane.enable(true)
    #expect(voiceFeed(lane))
    #expect(voiceRender(sink).samples.contains { $0 != 0 })
    #expect(voiceFeed(lane))
    lab_silence_test_device_changed(sink)
    let fallback = voiceRender(sink)
    #expect(fallback.status == 0 && fallback.samples.allSatisfy { $0 == 0 })
    #expect(fallback.flags & AudioUnitRenderActionFlags.unitRenderAction_OutputIsSilence.rawValue != 0)
    #expect(lane.snapshot().invalidated)
    lane.enable(true)
    _ = voiceFeed(lane)
    #expect(voiceRender(sink).samples.allSatisfy { $0 == 0 })
    var snapshot = LabSilenceSnapshot()
    #expect(lab_silence_snapshot(sink, &snapshot) != 0)
    #expect(lab_silence_stop(sink) == 0)
    let fresh = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(next, fresh.handle) == 0)
    fresh.enable(true)
    #expect(voiceFeed(fresh))
    lab_silence_test_device_changed(sink)
    #expect(lab_silence_stop(sink) == 0)
    #expect(voiceRender(next).samples.contains { $0 != 0 })
}

private final class VoiceOutputRace: @unchecked Sendable {
    let sink: OpaquePointer
    init(_ sink: OpaquePointer) { self.sink = sink }
}

@Test func voiceOutputConcurrentStopDrainsConsumer() throws {
    let sink = try #require(lab_silence_test_create(2, 128, 0))
    defer { lab_silence_destroy(sink) }
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    lane.enable(true)
    #expect(voiceFeed(lane))
    let shared = VoiceOutputRace(sink)
    DispatchQueue.concurrentPerform(iterations: 2) { index in
        if index == 0 {
            for _ in 0..<100 { _ = voiceRender(shared.sink) }
        } else {
            _ = lab_silence_stop(shared.sink)
        }
    }
    let result = voiceRender(sink)
    #expect(result.status == 0 && result.samples.allSatisfy { $0 == 0 })
    #expect(lane.snapshot().invalidated)
    #expect(lab_silence_attach_voice(sink, lane.handle) != 0)
}
