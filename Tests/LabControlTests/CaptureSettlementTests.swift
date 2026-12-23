import AudioToolbox
import Foundation
import Testing

@testable import LabControl

private func settlementDescription(rate: Double = 48_000, flags: UInt32 = 0) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsPacked | kAudioFormatFlagIsFloat | flags,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
        mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
}

private func settlementIngest(
    _ tap: inout VoiceInputTap, _ values: [Float],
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

@Test func t40FormatSilentWarmupAndChangedGeneration() throws {
    var tap = VoiceInputTap()
    tap.beginStartup()
    let first = settlementDescription()
    for _ in 0..<6 { try settlementIngest(&tap, [Float](repeating: 0, count: 480), description: first) }
    #expect(tap.accumulator.frames == 2_880)
    let firstPoll = tap.pollStartup(due: true)
    #expect(!firstPoll)
    try settlementIngest(&tap, [Float](repeating: 0, count: 480), description: first)
    let silentPoll = tap.pollStartup(due: true)
    #expect(!silentPoll)
    let generation = tap.accumulator.formatGeneration
    let second = settlementDescription(rate: 24_000)
    try settlementIngest(&tap, [0.5, 0], description: second)
    #expect(tap.accumulator.formatGeneration == generation + 1)
    #expect(tap.accumulator.frames == 2)
    #expect(tap.accumulator.buffers == 1)
    #expect(tap.accumulator.zeros == 1 && tap.accumulator.nonzeros == 1)
    #expect(tap.accumulator.peak == 0.5)
    let changedPoll = tap.pollStartup(due: true)
    #expect(!changedPoll)
    try settlementIngest(&tap, [0.25], description: second)
    let settledPoll = tap.pollStartup(due: true)
    #expect(settledPoll)
    #expect(tap.accumulator.frozenVoiceRate == 24_000)
}

@Test func t40FormatFlagsABAAndForcedPolls() throws {
    var tap = VoiceInputTap()
    tap.beginStartup()
    let first = settlementDescription()
    let changed = settlementDescription(flags: kAudioFormatFlagIsNonInterleaved)
    try settlementIngest(&tap, [0.5], description: first)
    let firstPoll = tap.pollStartup(due: true)
    #expect(!firstPoll)
    let generation = tap.accumulator.formatGeneration
    try settlementIngest(&tap, [0], description: changed)
    #expect(tap.accumulator.formatGeneration == generation + 1)
    #expect(tap.accumulator.nonzeros == 0)
    let changedPoll = tap.pollStartup(due: true)
    #expect(!changedPoll)
    try settlementIngest(&tap, [0.25], description: first)
    #expect(tap.accumulator.formatGeneration == generation + 2)
    #expect(tap.accumulator.frames == 1)
    let forcedPoll = tap.pollStartup(due: false)
    #expect(!forcedPoll)
    let returnPoll = tap.pollStartup(due: true)
    #expect(!returnPoll)
    let secondForcedPoll = tap.pollStartup(due: false)
    #expect(!secondForcedPoll)
    try settlementIngest(&tap, [0.25], description: first)
    let settledPoll = tap.pollStartup(due: true)
    #expect(settledPoll)
    #expect(throws: IndependentCapture.Problem.self) {
        try settlementIngest(&tap, [0.5], description: changed)
    }
    #expect(tap.closed)
    #expect(tap.accumulator.formatIssue == .changed)
}

@Test func t40FormatRejectsMalformedAndNonfinite() throws {
    var malformed = VoiceInputTap()
    malformed.beginStartup()
    #expect(throws: IndependentCapture.Problem.self) {
        try settlementIngest(&malformed, [0.5], description: settlementDescription(), frames: 2)
    }
    #expect(malformed.closed)
    #expect(malformed.accumulator.formatIssue == .malformedBuffer)
    var nonfinite = VoiceInputTap()
    nonfinite.beginStartup()
    #expect(throws: IndependentCapture.Problem.self) {
        try settlementIngest(&nonfinite, [.nan], description: settlementDescription())
    }
    #expect(nonfinite.closed)
    #expect(nonfinite.accumulator.formatIssue == .nonFiniteSample)
    var empty = VoiceInputTap()
    empty.beginStartup()
    #expect(throws: IndependentCapture.Problem.self) { try empty.freezeStartup() }
    #expect(empty.accumulator.formatIssue == .noFormat)
}
