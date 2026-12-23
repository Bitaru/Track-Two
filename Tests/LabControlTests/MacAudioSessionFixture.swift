import AudioToolbox
import ConversationCore
import RealtimeCore

@testable import LabControl

final class T60SessionCapture: MacAudioCapture {
    let receiver = lab_mac_audio_create()!
    let rate = 48_000.0
    var starts = 0
    var stops = 0
    var startFailure: MacAudioCaptureError?
    var checkFailure: MacAudioCaptureError?
    var stopFailure: MacAudioCaptureError?
    deinit { lab_mac_audio_destroy(receiver) }
    func start() throws { starts += 1; if let startFailure { throw startFailure } }
    func check() throws { if let checkFailure { throw checkFailure } }
    func stop() throws {
        stops += 1
        lab_mac_audio_stop(receiver)
        if let stopFailure { throw stopFailure }
    }
}

final class T60SessionTransport: VoiceTransport {
    let routes = SilentRoutes.Snapshot(
        aInput: .init(rate: 24_000, channels: 1), bInput: .init(rate: 24_000, channels: 1),
        aOutput: .init(rate: 24_000, channels: 2), bOutput: .init(rate: 48_000, channels: 2))
    let capture: T60SessionCapture
    var patch: VoicePatch?
    var microphones = false
    var microphoneA: Float = 0
    var microphoneB: Float = 0
    var time = 0.0
    var signal: (Double) -> Float = { _ in 0.3 }
    var haltB = false
    var invalid = false
    var invalidAfter = Double.infinity
    var haltBAfter = Double.infinity
    var fail = false
    var clockJump = 0.0
    var clockAfterFirst = 0.0
    var delayB = false
    var callbackFailed = false
    var renderFailed = false
    var heardA = Set<Int>()
    var heardB = Set<Int>()
    init(_ capture: T60SessionCapture) { self.capture = capture }
    func connect(_ patch: VoicePatch, microphones: Bool) throws {
        self.patch = patch
        self.microphones = microphones
        if fail { throw VoiceTransportFailure() }
    }
    func poll() throws { if fail { throw VoiceTransportFailure() } }
    func now() -> Double { time + clockJump + (time > 0 ? clockAfterFirst : 0) }
    func sleep(_ seconds: Double) {
        time += seconds
        guard let patch else { return }
        let frames = Int(capture.rate * seconds)
        var samples = [Float](repeating: signal(time), count: frames * 2)
        samples.withUnsafeMutableBytes { bytes in
            var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: invalid || time >= invalidAfter ? 1 : 2,
                mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            let status = lab_mac_audio_io(0, nil, &buffers, nil, nil, nil, UnsafeMutableRawPointer(capture.receiver))
            if status != 0 { callbackFailed = true }
        }
        if microphones && (microphoneA != 0 || microphoneB != 0) {
            let inputA = [Float](repeating: microphoneA, count: Int(routes.aInput.rate * seconds))
            let inputB = [Float](repeating: microphoneB, count: Int(routes.bInput.rate * seconds))
            _ = inputA.withUnsafeBytes { patch.aToB.push($0.baseAddress!, frames: inputA.count, float32: true) }
            _ = inputB.withUnsafeBytes { patch.bToA.push($0.baseAddress!, frames: inputB.count, float32: true) }
        }
        observe(patch.bToA, format: routes.aOutput, seconds: seconds, heard: &heardA)
        if !haltB && time < haltBAfter && (!delayB || time > seconds) {
            observe(patch.aToB, format: routes.bOutput, seconds: seconds, heard: &heardB)
        }
    }

    private func observe(
        _ lane: VoiceLane, format: SilentRoutes.Format, seconds: Double, heard: inout Set<Int>
    ) {
        let frames = Int(format.rate * seconds)
        var output = [Float](repeating: 0, count: frames * format.channels)
        let status = output.withUnsafeMutableBufferPointer {
            lane.render($0.baseAddress!, frames: frames, channels: format.channels)
        }
        if status < 0 { renderFailed = true }
        if time > 6 && time < 11 && output.contains(where: { $0 > 0.01 }) { heard.insert(1) }
        if time > 13 && time < 16 && output.allSatisfy({ abs($0) < 0.0001 }) { heard.insert(0) }
        if time > 21 && output.contains(where: { $0 < -0.01 }) { heard.insert(-1) }
    }
}

func t60RunSession(
    _ capture: T60SessionCapture, _ transport: T60SessionTransport, conversation: Bool = false,
    mix: ListeningMix = ListeningMix(),
    cancelled: @escaping () -> Bool = { false }, authorize: @escaping () throws -> Void = {}
) throws -> MacAudioMeasurement {
    try MacAudioSession(conversation: conversation).runCapture(
        capture, callbacks: .init(mix: { mix }, started: {}, cancelled: cancelled),
        setup: { stop, body in
            if stop() { throw IndependentCapture.Problem.cancelled }
            try body(transport)
            return OutputPreflight(synthetic: true, starts: [], issue: nil, recovered: true)
        }, authorize: authorize)
}
