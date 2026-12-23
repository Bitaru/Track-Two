import AudioToolbox
import Foundation
import Testing

@testable import LabControl

private func voiceDescription(float: Bool, rate: Double = 48_000) -> AudioStreamBasicDescription {
    let bytes: UInt32 = float ? 4 : 2
    return AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsPacked | (float ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger),
        mBytesPerPacket: bytes, mFramesPerPacket: 1, mBytesPerFrame: bytes,
        mChannelsPerFrame: 1, mBitsPerChannel: bytes * 8, mReserved: 0)
}

private func voiceIngest<T>(
    _ tap: inout VoiceInputTap, _ values: [T],
    description: AudioStreamBasicDescription, frames: Int? = nil
) throws {
    var samples = values
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    try samples.withUnsafeMutableBytes { bytes in
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        try tap.ingest(list, frames: frames ?? values.count, description: description)
    }
}

@Test func voiceInputRequiresFrozenOptInAndHonorsMute() throws {
    var tap = VoiceInputTap()
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 1)
    lane.enable(true)
    #expect(throws: IndependentCapture.Problem.self) { try tap.attach(lane) }
    tap.beginStartup()
    try voiceIngest(&tap, [Float(0.5)], description: voiceDescription(float: true))
    #expect(lane.snapshot().acceptedFrames == 0)
    #expect(throws: IndependentCapture.Problem.self) { try tap.attach(lane) }
    _ = try tap.freezeStartup()
    let wrong = try VoiceLane(inputRate: 24_000, outputRate: 48_000, limitSeconds: 1)
    #expect(throws: IndependentCapture.Problem.self) { try tap.attach(wrong) }
    try tap.attach(lane)
    #expect(throws: IndependentCapture.Problem.self) { try tap.attach(lane) }
    lane.enable(false)
    try voiceIngest(&tap, [Float(0.5)], description: voiceDescription(float: true))
    #expect(lane.snapshot().acceptedFrames == 0)
    lane.enable(true)
    try voiceIngest(&tap, [Float(0.5), -0.5], description: voiceDescription(float: true))
    #expect(lane.snapshot().acceptedFrames == 2)
    #expect(!lane.snapshot().invalidated)
}

@Test func voiceInputAcceptsIntegerPCMAndInvalidatesLateBuffers() throws {
    var tap = VoiceInputTap()
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 1)
    tap.beginStartup()
    try voiceIngest(&tap, [Int16(8192)], description: voiceDescription(float: false))
    _ = try tap.freezeStartup()
    try tap.attach(lane)
    lane.enable(true)
    try voiceIngest(&tap, [Int16(16384), -16384], description: voiceDescription(float: false))
    #expect(lane.snapshot().acceptedFrames == 2)
    tap.invalidate()
    try voiceIngest(&tap, [Int16(1)], description: voiceDescription(float: false))
    #expect(lane.snapshot().invalidated)
    #expect(lane.snapshot().acceptedFrames == 2)
    #expect(throws: IndependentCapture.Problem.self) { try tap.attach(lane) }
}

@Test func voiceInputForwardsActualFloatAndIntegerSamples() throws {
    for (float, clipped) in [(true, false), (false, false), (true, true), (false, true)] {
        var tap = VoiceInputTap()
        let description = voiceDescription(float: float, rate: 16_000)
        let lane = try VoiceLane(inputRate: 16_000, outputRate: 16_000, limitSeconds: 2)
        tap.beginStartup()
        if float {
            try voiceIngest(&tap, [Float(0)], description: description)
        } else {
            try voiceIngest(&tap, [Int16(0)], description: description)
        }
        _ = try tap.freezeStartup()
        try tap.attach(lane)
        lane.enable(true)
        if float {
            try voiceIngest(
                &tap, [Float](repeating: clipped ? 0.5 : 0.25, count: 800),
                description: description)
        } else {
            try voiceIngest(
                &tap, [Int16](repeating: clipped ? -16384 : -8192, count: 800),
                description: description)
        }
        var output = [Float](repeating: 0, count: 100)
        #expect(
            output.withUnsafeMutableBufferPointer {
                lane.render($0.baseAddress!, frames: $0.count, channels: 1)
            } == 1)
        let expected: Float = float ? (clipped ? 0.08 : 0.0625) : (clipped ? -0.08 : -0.0625)
        #expect(output.allSatisfy { abs($0 - expected) < 0.00001 })
    }
}

@Test func voiceInputRejectsMalformedAndChangedPCM() throws {
    for changedRate in [false, true] {
        var tap = VoiceInputTap()
        let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 1)
        tap.beginStartup()
        try voiceIngest(&tap, [Float(0.5)], description: voiceDescription(float: true))
        _ = try tap.freezeStartup()
        try tap.attach(lane)
        lane.enable(true)
        #expect(throws: IndependentCapture.Problem.self) {
            try voiceIngest(
                &tap, [Float(0.5)],
                description: voiceDescription(float: true, rate: changedRate ? 24_000 : 48_000),
                frames: changedRate ? 1 : 2)
        }
        #expect(lane.snapshot().invalidated)
        try voiceIngest(&tap, [Float(0.5)], description: voiceDescription(float: true))
        #expect(lane.snapshot().acceptedFrames == 0)
    }
}
