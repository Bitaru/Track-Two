import ConversationCore
import Foundation
import RealtimeCore
import Testing

@testable import LabControl

private final class T60Transport: VoiceTransport {
    let routes = SilentRoutes.Snapshot(
        aInput: .init(rate: 48_000, channels: 1), bInput: .init(rate: 48_000, channels: 1),
        aOutput: .init(rate: 48_000, channels: 2), bOutput: .init(rate: 48_000, channels: 2))
    var patch: VoicePatch?
    var microphones: Bool?
    var time = 0.0
    var connectedBeforeStart = false
    var outputsA: [Float] = []
    var outputsB: [Float] = []
    var failure = false
    var haltB = false
    var jumpAfterRender = false
    var microphoneA: Float = 0
    var microphoneB: Float = 0

    func connect(_ patch: VoicePatch, microphones: Bool) throws {
        self.patch = patch
        self.microphones = microphones
        connectedBeforeStart = true
    }
    func poll() throws {
        if failure { throw VoiceTransportFailure() }
        if jumpAfterRender && time > 0 { time += 4 }
    }
    func now() -> Double { time }
    func sleep(_ seconds: Double) {
        time += seconds
        guard let patch else { return }
        if microphones == true {
            let inputA = [Float](repeating: microphoneA, count: 960)
            let inputB = [Float](repeating: microphoneB, count: 960)
            _ = inputA.withUnsafeBytes { patch.aToB.push($0.baseAddress!, frames: 960, float32: true) }
            _ = inputB.withUnsafeBytes { patch.bToA.push($0.baseAddress!, frames: 960, float32: true) }
        }
        var left = [Float](repeating: 0, count: 1_920)
        var right = left
        _ = left.withUnsafeMutableBufferPointer { patch.bToA.render($0.baseAddress!, frames: 960, channels: 2) }
        if !haltB {
            _ = right.withUnsafeMutableBufferPointer { patch.aToB.render($0.baseAddress!, frames: 960, channels: 2) }
        }
        outputsA.append(contentsOf: left)
        outputsB.append(contentsOf: right)
    }
}

@Test @MainActor func t60StartWithoutFilePlaysSampleOnBothOutputsOnlyAfterApproval() async throws {
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, diagnostics: true)
    #expect(model.approved == nil && model.canStart)
    model.source = .sample
    model.start()
    let choice = try #require(model.approved)
    #expect(!model.canStart && !choice.conversation)
    let clip = try await choice.source.load()
    let transport = T60Transport()
    let result = try ListeningSession(clip: clip, conversation: choice.conversation).runBody(
        transport: transport, mix: { model.mix }, started: {}, cancelled: { false })
    #expect(transport.microphones == false)
    #expect(Double(result.outputA.sourceFrames) / clip.rate == 30)
    #expect(result.outputA.sourceFrames == result.outputB.sourceFrames)
    #expect(transport.outputsA == transport.outputsB)
    let rendered = transport.outputsA
    for start in stride(from: 0, to: rendered.count, by: 96_000) {
        let end = min(start + 96_000, rendered.count)
        let frames = stride(from: start, to: end, by: 2)
        #expect(frames.contains { abs(rendered[$0]) > 0.001 && abs(rendered[$0 + 1]) > 0.001 })
        #expect(frames.contains { abs(rendered[$0] - rendered[$0 + 1]) > 0.001 })
    }
}

@Test func t60BodyRoutesStereoAndConnectsRequestedMicrophones() throws {
    for conversation in [false, true] {
        let transport = T60Transport()
        let stereo = Array(repeating: [Float(0.25), Float(-0.25)], count: 4_800).flatMap { $0 }
        let clip = ListeningClip(stereo: stereo, rate: 48_000)
        var started = false
        let result = try ListeningSession(clip: clip, conversation: conversation).runBody(
            transport: transport, mix: { ListeningMix() },
            started: {
                #expect(transport.connectedBeforeStart)
                let patch = try #require(transport.patch)
                var output = [Float](repeating: 1, count: 128)
                _ = output.withUnsafeMutableBufferPointer {
                    patch.bToA.render($0.baseAddress!, frames: 64, channels: 2)
                }
                #expect(output.allSatisfy { $0 == 0 })
                started = true
            }, cancelled: { false })
        #expect(started && transport.microphones == conversation)
        #expect(result.outputA.sourceFrames == 4_800 && result.outputB.sourceFrames == 4_800)
        #expect(transport.outputsA.enumerated().contains { $0.offset.isMultiple(of: 2) && $0.element > 0 })
        #expect(transport.outputsB.enumerated().contains { !$0.offset.isMultiple(of: 2) && $0.element < 0 })
        let patch = try #require(transport.patch)
        var afterStop = [Float](repeating: 1, count: 128)
        _ = afterStop.withUnsafeMutableBufferPointer {
            patch.aToB.render($0.baseAddress!, frames: 64, channels: 2)
        }
        #expect(afterStop.allSatisfy { $0 == 0 })
    }
}

@Test func t60CancellationAndTransportFailureStopBothLanes() throws {
    for failure in [false, true] {
        let transport = T60Transport()
        let clip = ListeningClip(stereo: [Float](repeating: 0.2, count: 9_600), rate: 48_000)
        #expect(throws: (any Error).self) {
            try ListeningSession(clip: clip, conversation: true).runBody(
                transport: transport, mix: { ListeningMix() },
                started: { transport.failure = failure }, cancelled: { !failure && transport.time >= 0.02 })
        }
        let patch = try #require(transport.patch)
        #expect(lab_voice_media_frames(patch.aToB.handle) < 4_800)
        #expect(lab_voice_media_frames(patch.bToA.handle) < 4_800)
    }
}

@Test func t60TimeoutStopsBothLanesWithoutCompleting() throws {
    for halted in [false, true] {
        let transport = T60Transport()
        transport.haltB = halted
        transport.jumpAfterRender = !halted
        let clip = ListeningClip(stereo: [Float](repeating: 0.2, count: 1_920), rate: 48_000)
        do {
            _ = try ListeningSession(clip: clip, conversation: false).runBody(
                transport: transport, mix: { ListeningMix() }, started: {}, cancelled: { false })
            Issue.record("A run beyond its deadline must not succeed")
        } catch ListeningSession.Problem.timeout {
            // Expected for both a stalled lane and completion observed after the deadline.
        } catch {
            Issue.record("Expected timeout, got \(error)")
        }
        let patch = try #require(transport.patch)
        for lane in [patch.aToB, patch.bToA] {
            var output = [Float](repeating: 1, count: 128)
            _ = output.withUnsafeMutableBufferPointer {
                lane.render($0.baseAddress!, frames: 64, channels: 2)
            }
            #expect(output.allSatisfy { $0 == 0 })
        }
    }
}

@Test func t60StartedFailureDisablesBothLanes() throws {
    struct Rejected: Error {}
    let transport = T60Transport()
    let clip = ListeningClip(stereo: [Float](repeating: 0.2, count: 9_600), rate: 48_000)
    #expect(throws: Rejected.self) {
        try ListeningSession(clip: clip, conversation: false).runBody(
            transport: transport, mix: { ListeningMix() },
            started: { throw Rejected() }, cancelled: { false })
    }
    let patch = try #require(transport.patch)
    #expect(lab_voice_media_frames(patch.aToB.handle) == 0)
    #expect(lab_voice_media_frames(patch.bToA.handle) == 0)
}

@Test func t60RejectsInvalidClipBeforeConnecting() {
    let transport = T60Transport()
    let clip = ListeningClip(stereo: [0, .nan], rate: 48_000)
    #expect(throws: ListeningSession.Problem.self) {
        try ListeningSession(clip: clip, conversation: false).runBody(
            transport: transport, mix: { ListeningMix() }, started: {}, cancelled: { false })
    }
    #expect(transport.patch == nil)
}

@Test func t60LiveMixRoutesOppositeMicrophonesDuringClip() throws {
    let transport = T60Transport()
    transport.microphoneA = 0.04
    transport.microphoneB = -0.04
    let clip = ListeningClip(stereo: [Float](repeating: 0.5, count: 960 * 2 * 13), rate: 48_000)
    var linked = ListeningMix()
    linked.ducking = false
    linked.movieA = 0.5
    linked.movieB = 0.5
    linked.partnerA = 0.5
    linked.partnerB = 0.5
    var independent = linked
    independent.partnerA = 0
    independent.partnerB = 1
    var reversed = independent
    reversed.partnerA = 1
    reversed.partnerB = 0
    var muted = reversed
    muted.muted = true

    let result = try ListeningSession(clip: clip, conversation: true).runBody(
        transport: transport,
        mix: {
            switch transport.outputsA.count / 1_920 {
            case 0...3: linked
            case 4, 5: independent
            case 6, 7: reversed
            case 8: muted
            default: linked
            }
        },
        started: {}, cancelled: { false })
    expectLiveMix(transport, result: result)
}

private func expectLiveMix(_ transport: T60Transport, result: ListeningSession.BodyResult) {
    func average(_ samples: [Float], block: Int) -> Float {
        let start = block * 1_920
        let slice = samples[(start + 960)..<(start + 1_920)]
        return slice.reduce(0, +) / Float(slice.count)
    }
    #expect(result.outputA.sourceFrames == 12_480 && result.outputB.sourceFrames == 12_480)
    for block in [0, 1, 9, 10] {
        #expect(abs(average(transport.outputsA, block: block) - 0.02) < 0.002)
        #expect(abs(average(transport.outputsB, block: block) - 0.02) < 0.002)
    }
    let linkedA = average(transport.outputsA, block: 3)
    let linkedB = average(transport.outputsB, block: 3)
    let independentA = average(transport.outputsA, block: 5)
    let independentB = average(transport.outputsB, block: 5)
    let reversedA = average(transport.outputsA, block: 7)
    let reversedB = average(transport.outputsB, block: 7)
    #expect(linkedA < linkedB)
    #expect(independentA > linkedA && independentB > linkedB)
    #expect(reversedA < linkedA && reversedB < linkedB)
    #expect(abs(linkedA - 0.015) < 0.002)
    #expect(abs(linkedB - 0.025) < 0.002)
    #expect(abs(independentA - 0.02) < 0.002)
    #expect(abs(independentB - 0.03) < 0.002)
    #expect(abs(reversedA - 0.01) < 0.002)
    #expect(abs(reversedB - 0.02) < 0.002)
    #expect(abs(average(transport.outputsA, block: 8) - 0.02) < 0.005)
    #expect(abs(average(transport.outputsB, block: 8) - 0.02) < 0.005)
    let unmutedA = average(transport.outputsA, block: 12)
    let unmutedB = average(transport.outputsB, block: 12)
    #expect(unmutedA < unmutedB)
    #expect(abs(unmutedA - 0.015) < 0.002)
    #expect(abs(unmutedB - 0.025) < 0.002)
}
