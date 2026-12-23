import AudioToolbox
import ConversationCore
import Foundation
import Testing
@testable import LabControl

private func pcmDescription(channels: UInt32, planar: Bool = false, bits: UInt32 = 32) -> AudioStreamBasicDescription {
    let bytes = bits / 8 * (planar ? 1 : channels)
    return AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | (planar ? kAudioFormatFlagIsNonInterleaved : 0),
        mBytesPerPacket: bytes, mFramesPerPacket: 1, mBytesPerFrame: bytes,
        mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0)
}

@Test func independentAccumulatorCountsInterleavedSamples() throws {
    var accumulator = IndependentAccumulator()
    var samples: [Float] = [0, -1, 0.5, 0]
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    try samples.withUnsafeMutableBytes { bytes in
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        try accumulator.ingest(list, frames: 2, description: pcmDescription(channels: 2))
    }
    #expect(accumulator.frames == 2 && accumulator.buffers == 1)
    #expect(accumulator.zeros == 2 && accumulator.nonzeros == 2)
    #expect(accumulator.peak == 1)
    #expect(abs(accumulator.rms - sqrt(1.25 / 4)) < 0.000001)
}

@Test func independentAccumulatorCountsPlanarAndSilence() throws {
    var accumulator = IndependentAccumulator()
    var left: [Float] = [0, 0]
    var right: [Float] = [0, 0]
    let list = AudioBufferList.allocate(maximumBuffers: 2)
    defer { free(list.unsafeMutablePointer) }
    try left.withUnsafeMutableBytes { leftBytes in
        try right.withUnsafeMutableBytes { rightBytes in
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(leftBytes.count), mData: leftBytes.baseAddress)
            list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rightBytes.count), mData: rightBytes.baseAddress)
            try accumulator.ingest(list, frames: 2, description: pcmDescription(channels: 2, planar: true))
        }
    }
    #expect(accumulator.zeros == 4 && accumulator.nonzeros == 0)
    #expect(accumulator.rms == 0 && accumulator.peak == 0)
}

@Test func independentAccumulatorRejectsUnsupportedLayout() {
    var accumulator = IndependentAccumulator()
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    #expect(throws: IndependentCapture.Problem.self) {
        try accumulator.ingest(list, frames: 1, description: pcmDescription(channels: 2, planar: true))
    }
    #expect(accumulator.buffers == 0)
}

private func ingestMono<T>(_ accumulator: inout IndependentAccumulator, _ values: [T],
                           description: AudioStreamBasicDescription) throws {
    var samples = values
    let count = samples.count
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    try samples.withUnsafeMutableBytes { bytes in
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        try accumulator.ingest(list, frames: count, description: description)
    }
}

private func integerMono(rate: Double) -> AudioStreamBasicDescription {
    var description = pcmDescription(channels: 1, bits: 16)
    description.mSampleRate = rate
    description.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
    return description
}

@Test func identityStartupDiscardsEveryPreviousFormatGeneration() throws {
    var accumulator = IndependentAccumulator()
    accumulator.beginIdentityStartup()
    try ingestMono(&accumulator, [Float(0), 1], description: pcmDescription(channels: 1))
    try ingestMono(&accumulator, [Int16(0), 16384], description: integerMono(rate: 24_000))
    #expect(accumulator.buffers == 1 && accumulator.frames == 2)
    #expect(accumulator.zeros == 1 && accumulator.nonzeros == 1)
    #expect(accumulator.peak == 0.5)
    #expect(abs(accumulator.rms - sqrt(0.125)) < 0.000001)
    try ingestMono(&accumulator, [Float(0.25)], description: pcmDescription(channels: 1))
    #expect(accumulator.buffers == 1 && accumulator.frames == 1)
    #expect(accumulator.zeros == 0 && accumulator.nonzeros == 1)
    #expect(accumulator.rms == 0.25 && accumulator.peak == 0.25)
    try accumulator.freezeIdentityStartup()
    try ingestMono(&accumulator, [Float(0)], description: pcmDescription(channels: 1))
    #expect(accumulator.frames == 2 && accumulator.zeros == 1 && accumulator.nonzeros == 1)
    do {
        try ingestMono(&accumulator, [Int16(1)], description: integerMono(rate: 24_000))
        Issue.record("A format change after sealing must fail")
    } catch IndependentCapture.Problem.unsupportedFormat(let detail) {
        #expect(detail.contains("48000.0 Hz") && detail.contains("24000.0 Hz"))
    }
}

@Test func identityStartupRejectsMalformedAndNonfiniteBuffers() throws {
    var accumulator = IndependentAccumulator()
    accumulator.beginIdentityStartup()
    #expect(throws: IndependentCapture.Problem.self) { try accumulator.freezeIdentityStartup() }
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
    #expect(throws: IndependentCapture.Problem.self) {
        try accumulator.ingest(list, frames: 1, description: pcmDescription(channels: 1))
    }
    #expect(throws: IndependentCapture.Problem.self) {
        try ingestMono(&accumulator, [Float.nan], description: pcmDescription(channels: 1))
    }
    var invalid = pcmDescription(channels: 1)
    invalid.mSampleRate = 0
    #expect(throws: IndependentCapture.Problem.self) {
        try ingestMono(&accumulator, [Float(0)], description: invalid)
    }
}

@Test func independentStartupRemainsStrictWithoutOptIn() throws {
    var accumulator = IndependentAccumulator()
    try ingestMono(&accumulator, [Float(0.5)], description: pcmDescription(channels: 1))
    #expect(throws: IndependentCapture.Problem.self) {
        try ingestMono(&accumulator, [Int16(1)], description: integerMono(rate: 24_000))
    }
    #expect(accumulator.frames == 1 && accumulator.rms == 0.5)
}

private final class BoundarySession: IndependentSession, IndependentIdentityStartup {
    let uid: String
    unowned let adapter: BoundaryAdapter
    var accumulator = IndependentAccumulator()
    var failure: IndependentCapture.Problem?
    var running = false
    var beginTime = -1.0
    var freezeTime = -1.0

    init(uid: String, adapter: BoundaryAdapter) {
        self.uid = uid
        self.adapter = adapter
    }
    func beginIdentityStartup() {
        beginTime = adapter.time
        accumulator.beginIdentityStartup()
    }
    func start() throws {
        running = true
        try ingestMono(&accumulator, [Float(1), 0], description: pcmDescription(channels: 1))
    }
    func tick() {
        guard running else { return }
        do {
            try ingestMono(&accumulator, [Int16(8192)], description: integerMono(rate: 24_000))
        } catch let problem as IndependentCapture.Problem {
            failure = problem
        } catch {
            failure = .unavailable(String(describing: error))
        }
    }
    func freezeIdentityStartup(uid: String, elapsed: Double) throws -> IndependentCaptureReport {
        try check()
        try accumulator.freezeIdentityStartup()
        freezeTime = adapter.time
        return report(uid: uid, elapsed: elapsed)
    }
    func changeAfterSeal() {
        do {
            try ingestMono(&accumulator, [Float(0.5)], description: pcmDescription(channels: 1))
        } catch let problem as IndependentCapture.Problem {
            failure = problem
        } catch {
            failure = .unavailable(String(describing: error))
        }
    }
    func stop() { running = false }
    func check() throws { if let failure { throw failure } }
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport {
        IndependentCaptureReport(requestedUID: uid, resolvedUniqueID: self.uid, resolvedName: "Fake",
            backend: "AVFoundation", sampleBuffers: accumulator.buffers, frames: accumulator.frames,
            zeroSamples: accumulator.zeros, nonzeroSamples: accumulator.nonzeros, rms: accumulator.rms,
            peak: accumulator.peak, observedFormat: accumulator.format, completedSeconds: elapsed,
            disposition: "inconclusive", limitations: [])
    }
}

private final class BoundaryAdapter: IndependentAdapter {
    var time = 0.0
    var sessions: [BoundarySession] = []
    func makeSession(uid: String) throws -> any IndependentSession {
        let session = BoundarySession(uid: uid, adapter: self)
        sessions.append(session)
        return session
    }
    func now() -> Double { time }
    func sleep(_ seconds: Double) {
        time += seconds
        for session in sessions { session.tick() }
    }
}

@Test func identitySealsEachInputAtItsFirstTimedSample() throws {
    let adapter = BoundaryAdapter()
    let output = RouteIsolation.Output(rate: 48_000, channels: 2)
    let isolation = RouteIsolation { .init(first: output, second: output) }
    let trial = StagedCapture(first: "a", second: "b", adapter: adapter, isolation: isolation, verify: { _ in })
    let result = try trial.run(identity: true, event: { _, _ in }, cancelled: { false })
    #expect(adapter.sessions.count == 2)
    for session in adapter.sessions {
        #expect(abs(session.freezeTime - session.beginTime - 0.25) < 0.000001)
        #expect(!session.running)
    }
    #expect(result.windows.first?.first.rms == 0.25)
    #expect(result.windows.first?.first.nonzeroSamples == result.windows.first?.first.frames)
    let firstJoint = try #require(result.windows.first(where: { $0.second != nil }))
    #expect(firstJoint.second?.rms == 0.25)
    #expect(firstJoint.second?.nonzeroSamples == firstJoint.second?.frames)
}

@Test func identityRejectsFormatChangeAfterJoinAndStopsBothSessions() {
    let adapter = BoundaryAdapter()
    let output = RouteIsolation.Output(rate: 48_000, channels: 2)
    let isolation = RouteIsolation { .init(first: output, second: output) }
    let trial = StagedCapture(first: "a", second: "b", adapter: adapter, isolation: isolation, verify: { _ in })
    #expect(throws: IndependentCapture.Problem.self) {
        try trial.run(identity: true, event: { name, _ in
                if name == "identityCue" { adapter.sessions[0].changeAfterSeal() }
        }, cancelled: { false })
    }
    #expect(adapter.sessions.count == 2 && adapter.sessions.allSatisfy { !$0.running })
}

private final class FakeIndependentSession: IndependentSession {
    var stops = 0
    var starts = 0
    func start() throws { starts += 1 }
    func stop() { if stops == 0 { stops += 1 } }
    func check() throws {}
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport {
        IndependentCaptureReport(requestedUID: uid, resolvedUniqueID: uid, resolvedName: "Fake",
            backend: "AVFoundation", sampleBuffers: 0, frames: 0, zeroSamples: 0, nonzeroSamples: 0,
            rms: 0, peak: 0, observedFormat: nil, completedSeconds: elapsed,
            disposition: "inconclusive", limitations: [])
    }
}
private final class FakeIndependentAdapter: IndependentAdapter {
    var time = 0.0
    let session = FakeIndependentSession()
    func makeSession(uid: String) throws -> any IndependentSession { session }
    func now() -> Double { time }
    func sleep(_ seconds: Double) { time += seconds }
}

@Test func independentCaptureCancelsAndCleansUp() {
    let adapter = FakeIndependentAdapter()
    #expect(throws: IndependentCapture.Problem.self) {
        try IndependentCapture.run(uid: "device", duration: 1, adapter: adapter,
                                   onProgress: {}, cancelled: { adapter.time >= 0.3 })
    }
    #expect(adapter.session.starts == 1 && adapter.session.stops == 1)
}

@Test func independentCaptureReportsProgressAndDrains() throws {
    let adapter = FakeIndependentAdapter()
    var progress = 0
    let result = try IndependentCapture.run(uid: "device", duration: 1, adapter: adapter,
        onProgress: { progress += 1 }, cancelled: { false })
    #expect(progress >= 3)
    #expect(result.completedSeconds >= 1 && result.requestedUID == "device")
    #expect(adapter.session.stops == 1)
}
