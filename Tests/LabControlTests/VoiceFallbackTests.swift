import AudioToolbox
import RealtimeCore
import Testing

@testable import LabControl

private final class VoiceIdentity {
    let uid: String
    init(_ uid: String = "") { self.uid = uid }
}

private func fallbackDescription() -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsPacked | kAudioFormatFlagIsFloat,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
        mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
}

private func fallbackFeed(_ tap: inout VoiceInputTap, value: Float) throws {
    var samples = [Float](repeating: value, count: 2400)
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    try samples.withUnsafeMutableBytes { bytes in
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        try tap.ingest(list, frames: 2400, description: fallbackDescription())
    }
}

private func fallbackAttach(_ tap: inout VoiceInputTap, to lane: VoiceLane) throws {
    tap.beginStartup()
    try fallbackFeed(&tap, value: 0)
    _ = try tap.freezeStartup()
    try tap.attach(lane)
    lane.enable(true)
}

private func fallbackRender(_ sink: OpaquePointer) -> [Float] {
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(list.unsafeMutablePointer) }
    var samples = [Float](repeating: 1, count: 128)
    var flags: UInt32 = 0
    let status = samples.withUnsafeMutableBytes { bytes in
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
        return lab_silence_test_render(
            sink, list.unsafeMutablePointer, MemoryLayout<AudioBufferList>.size, 64, &flags)
    }
    #expect(status == 0)
    return samples
}

@Test func voiceInputBindingRejectsChangedMissingAndAmbiguousObjects() {
    let device = VoiceIdentity("same")
    let otherDevice = VoiceIdentity("same")
    let port = VoiceIdentity()
    let otherPort = VoiceIdentity()
    let connection = VoiceIdentity()
    let otherConnection = VoiceIdentity()
    let binding = VoiceInputBinding(device: device, port: port, connection: connection)
    func matches(
        _ device: VoiceIdentity, _ connected: Bool, _ ports: [VoiceIdentity],
        _ connection: VoiceIdentity, _ connectedPorts: [VoiceIdentity]
    ) -> Bool {
        binding.matches(
            device: device, connected: connected, inputPorts: ports,
            connection: connection, connectionPorts: connectedPorts)
    }
    #expect(matches(device, true, [port], connection, [port]))
    #expect(device.uid == otherDevice.uid)
    #expect(!matches(otherDevice, true, [port], connection, [port]))
    #expect(!matches(device, false, [port], connection, [port]))
    #expect(!matches(device, true, [], connection, [port]))
    #expect(!matches(device, true, [port, otherPort], connection, [port]))
    #expect(!matches(device, true, [otherPort], connection, [port]))
    #expect(!matches(device, true, [port], otherConnection, [port]))
    #expect(!matches(device, true, [port], connection, []))
    #expect(!matches(device, true, [port], connection, [port, otherPort]))
    #expect(!matches(device, true, [port], connection, [otherPort]))
}

@Test func voiceInputDisconnectInvalidatesQueuedSpeechWithoutAnotherBuffer() throws {
    let sink = try #require(lab_silence_test_create(2, 128, 0))
    defer { lab_silence_destroy(sink) }
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    var tap = VoiceInputTap()
    try fallbackAttach(&tap, to: lane)
    try fallbackFeed(&tap, value: 0.2)
    #expect(fallbackRender(sink).allSatisfy { $0 > 0 })
    tap.invalidate()
    #expect(fallbackRender(sink).allSatisfy { $0 == 0 })
    try fallbackFeed(&tap, value: 0.2)
    #expect(fallbackRender(sink).allSatisfy { $0 == 0 })
}

@Test func voiceInputBindingDisconnectRemainsClosedAfterReconnect() throws {
    let sink = try #require(lab_silence_test_create(2, 128, 0))
    defer { lab_silence_destroy(sink) }
    let lane = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(sink, lane.handle) == 0)
    var tap = VoiceInputTap()
    try fallbackAttach(&tap, to: lane)
    try fallbackFeed(&tap, value: 0.2)
    let device = VoiceIdentity()
    let port = VoiceIdentity()
    let connection = VoiceIdentity()
    let binding = VoiceInputBinding(device: device, port: port, connection: connection)
    let disconnected = tap.validateBinding(
        binding.matches(
            device: device, connected: false, inputPorts: [port],
            connection: connection, connectionPorts: [port]))
    #expect(!disconnected)
    #expect(fallbackRender(sink).allSatisfy { $0 == 0 })
    let reconnected = tap.validateBinding(
        binding.matches(
            device: device, connected: true, inputPorts: [port],
            connection: connection, connectionPorts: [port]))
    #expect(!reconnected)
    try fallbackFeed(&tap, value: 0.2)
    #expect(fallbackRender(sink).allSatisfy { $0 == 0 })
}

@Test func t40PhysicalVoiceInputAndOutputFallbackSealsBothLanes() throws {
    let sinkA = try #require(lab_silence_test_create(2, 128, 0))
    let sinkB = try #require(lab_silence_test_create(2, 128, 0))
    let freshSink = try #require(lab_silence_test_create(2, 128, 0))
    defer {
        lab_silence_destroy(sinkA)
        lab_silence_destroy(sinkB)
        lab_silence_destroy(freshSink)
    }
    let aToB = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    let bToA = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(sinkB, aToB.handle) == 0)
    #expect(lab_silence_attach_voice(sinkA, bToA.handle) == 0)
    var tapA = VoiceInputTap()
    var tapB = VoiceInputTap()
    try fallbackAttach(&tapA, to: aToB)
    try fallbackAttach(&tapB, to: bToA)
    let deviceA = VoiceIdentity()
    let deviceB = VoiceIdentity()
    let portA = VoiceIdentity()
    let portB = VoiceIdentity()
    let connectionA = VoiceIdentity()
    let bindingA = VoiceInputBinding(device: deviceA, port: portA, connection: connectionA)
    let initialBinding = tapA.validateBinding(
        bindingA.matches(
            device: deviceA, connected: true, inputPorts: [portA], connection: connectionA, connectionPorts: [portA]))
    #expect(initialBinding)
    try fallbackFeed(&tapA, value: 0.2)
    try fallbackFeed(&tapB, value: -0.2)
    #expect(fallbackRender(sinkB).allSatisfy { $0 > 0 })
    #expect(fallbackRender(sinkA).allSatisfy { $0 < 0 })
    try fallbackFeed(&tapA, value: 0.2)
    try fallbackFeed(&tapB, value: -0.2)

    // Both A units choose B before the control thread polls either unit.
    lab_silence_test_device_changed(sinkA)
    let fallbackBinding = tapA.validateBinding(
        bindingA.matches(
            device: deviceB, connected: true, inputPorts: [portB], connection: connectionA, connectionPorts: [portB]))
    #expect(!fallbackBinding)
    #expect(fallbackRender(sinkA).allSatisfy { $0 == 0 })
    #expect(fallbackRender(sinkB).allSatisfy { $0 == 0 })
    try fallbackFeed(&tapA, value: -0.2)
    try fallbackFeed(&tapB, value: -0.2)
    let restoredBinding = tapA.validateBinding(
        bindingA.matches(
            device: deviceA, connected: true, inputPorts: [portA], connection: connectionA, connectionPorts: [portA]))
    #expect(!restoredBinding)
    #expect(fallbackRender(sinkB).allSatisfy { $0 == 0 })

    let fresh = try VoiceLane(inputRate: 48_000, outputRate: 48_000, limitSeconds: 2)
    #expect(lab_silence_attach_voice(freshSink, fresh.handle) == 0)
    var freshTap = VoiceInputTap()
    try fallbackAttach(&freshTap, to: fresh)
    try fallbackFeed(&freshTap, value: 0.2)
    lab_silence_test_device_changed(sinkA)
    #expect(fallbackRender(freshSink).allSatisfy { $0 > 0 })
}
