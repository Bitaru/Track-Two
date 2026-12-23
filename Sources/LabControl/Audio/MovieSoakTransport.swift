import AudioToolbox
import ConversationCore
import Foundation
import RealtimeCore

final class MovieSoakCapture: MacAudioCapture {
    let receiver = lab_mac_audio_create()!
    let rate = 48_000.0
    private(set) var starts = 0
    private(set) var stops = 0
    var checkFault: (() throws -> Void)?
    deinit { lab_mac_audio_destroy(receiver) }
    func start() throws { starts += 1 }
    func check() throws { try checkFault?() }
    func stop() throws { stops += 1; lab_mac_audio_stop(receiver) }
}

final class MovieSoakTransport: VoiceTransport {
    let routes = SilentRoutes.Snapshot(
        aInput: .init(rate: 24_000, channels: 1), bInput: .init(rate: 24_000, channels: 1),
        aOutput: .init(rate: 24_000, channels: 2), bOutput: .init(rate: 24_000, channels: 2))
    let capture: MovieSoakCapture
    let scenario: String
    let duration: Double
    var patch: VoicePatch?
    var microphones = false
    var tick = 0
    var aFraction = 0
    var bFraction = 0
    var input = [Float](repeating: 0, count: 1_920)
    var voiceA = [Float](repeating: 0.125, count: 480)
    var voiceB = [Float](repeating: -0.125, count: 480)
    var outputA = [Float](repeating: 0, count: 962)
    var outputB = [Float](repeating: 0, count: 962)
    var valid = true
    var pauseA = false, pauseB = false, changedA = false, changedB = false
    var mutedA = false, mutedB = false
    var nearA = false, nearB = false, voiceRouteA = false, voiceRouteB = false
    var invalidations = 0
    var silentA = false, silentB = false, quiescentA = false, quiescentB = false
    var captureStopsAtInvalidation = 0
    var injectionTime: Double?
    var injectionCount = 0
    var stopped: Bool { silentA && silentB && quiescentA && quiescentB }

    init(capture: MovieSoakCapture, scenario: String, duration: Double) {
        self.capture = capture
        self.scenario = scenario
        self.duration = duration
    }

    func connect(_ patch: VoicePatch, microphones: Bool) throws {
        self.patch = patch
        self.microphones = microphones
    }
    func poll() throws {
        if faultDue(for: "movie-soak-disconnect", at: now()) {
            recordInjection()
            throw SilentRoutes.Blocked.deviceChanged
        }
    }

    func checkCapture() throws {
        if faultDue(for: "movie-soak-format", at: now()) {
            recordInjection()
            throw MacAudioCaptureError.formatChanged
        }
    }

    func faultDue(for faultScenario: String, at time: Double) -> Bool {
        scenario == faultScenario && time >= duration - 1.5 && time < duration
    }
    private func recordInjection() {
        injectionCount += 1
        injectionTime = now()
    }

    func now() -> Double { Double(tick) / 50 }
    var mute: Bool { now() >= duration * 0.30 && now() < duration * 0.52 }
    var cancelled: Bool { scenario == "movie-soak-stop" && now() >= duration - 1 }

    func sleep(_ seconds: Double) {
        let wasMuted = mute
        tick += 1
        guard let patch else { valid = false; return }
        let paused = now() >= duration * 0.36 && now() < duration * 0.44
        let changed = now() >= duration * 0.55
        let sample: Float = paused ? 0 : (changed ? -0.2 : 0.2)
        for frame in 0..<960 {
            input[frame * 2] = sample
            input[frame * 2 + 1] = -sample
        }
        input.withUnsafeMutableBytes { bytes in
            var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            if lab_mac_audio_io(0, nil, &buffers, nil, nil, nil, UnsafeMutableRawPointer(capture.receiver)) != 0 {
                valid = false
            }
        }
        if microphones && !wasMuted {
            let pushedA = voiceA.withUnsafeBytes {
                patch.input(sourceA: true).push($0.baseAddress!, frames: 480, float32: true)
            }
            let pushedB = voiceB.withUnsafeBytes {
                patch.input(sourceA: false).push($0.baseAddress!, frames: 480, float32: true)
            }
            valid = valid && pushedA && pushedB
        }
        aFraction += 480_240
        bFraction += 479_760
        let framesA = aFraction / 1_000
        let framesB = bFraction / 1_000
        aFraction %= 1_000
        bFraction %= 1_000
        render(patch.output(destinationA: true), frames: framesA, destinationA: true)
        if scenario != "movie-soak-stall" || now() < duration - 2 {
            render(patch.output(destinationA: false), frames: framesB, destinationA: false)
        }
    }

    private func render(_ lane: VoiceLane, frames: Int, destinationA: Bool) {
        let status: Int32
        if destinationA {
            status = outputA.withUnsafeMutableBufferPointer {
                lane.render($0.baseAddress!, frames: frames, channels: 2)
            }
            observe(outputA, frames: frames, destinationA: true)
        } else {
            status = outputB.withUnsafeMutableBufferPointer {
                lane.render($0.baseAddress!, frames: frames, channels: 2)
            }
            observe(outputB, frames: frames, destinationA: false)
        }
        valid = valid && status >= 0
    }

    private func observe(_ output: [Float], frames: Int, destinationA: Bool) {
        let left = output[(frames - 1) * 2]
        let right = output[(frames - 1) * 2 + 1]
        if now() > duration * 0.33 && now() < duration * 0.35
            && abs(left + right) < 0.0001 && left > 0.001 && right < -0.001 {
            if destinationA { mutedA = true } else { mutedB = true }
        }
        if now() > duration * 0.39 && now() < duration * 0.42 && abs(left) < 0.0001 && abs(right) < 0.0001 {
            if destinationA { pauseA = true } else { pauseB = true }
        }
        if now() > duration * 0.60 && left < right - 0.001 {
            if destinationA { changedA = true } else { changedB = true }
        }
        observeNearEnd(left: left, right: right, destinationA: destinationA)
    }

    private func observeNearEnd(left: Float, right: Float, destinationA: Bool) {
        guard now() > duration - 3 && now() < duration - 2.5 else { return }
        if abs(left) + abs(right) > 0.001 {
            if destinationA { nearA = true } else { nearB = true }
        }
        if microphones {
            let sum = left + right
            if destinationA && sum < -0.005 { voiceRouteA = true }
            if !destinationA && sum > 0.005 { voiceRouteB = true }
        }
    }

    func invalidate() {
        guard let patch else { return }
        invalidations += 1
        captureStopsAtInvalidation = capture.stops
        patch.invalidate()
        silentA = Self.silence(patch.output(destinationA: true), output: &outputA)
        silentB = Self.silence(patch.output(destinationA: false), output: &outputB)
        quiescentA = patch.bToA.quiescent()
        quiescentB = patch.aToB.quiescent()
    }

    private static func silence(_ lane: VoiceLane, output: inout [Float]) -> Bool {
        for index in output.indices { output[index] = 1 }
        let result = output.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: 480, channels: 2) }
        return result == 0 && output.prefix(960).allSatisfy { $0 == 0 } && lane.snapshot().invalidated
    }
}
