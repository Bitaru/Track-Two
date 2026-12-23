import Foundation
import Testing
@testable import LabControl

private final class FakeAdapter: ProbeAdapter {
    let isLive = false
    var time = 0.0
    var sessions: [FakeSession] = []
    var available = true
    var disappearAt: Double?
    var changeAt: Double?
    func devices() throws -> [Endpoint] {
        guard available else { return [] }
        return [Endpoint(uid: "A", deviceID: 11, name: "A", transport: 0, inputChannels: 1, outputChannels: 1),
                Endpoint(uid: "B", deviceID: 22, name: "B", transport: 0, inputChannels: 1, outputChannels: 1)]
    }
    func makeSession(device: Endpoint) throws -> any ProbeSession {
        let session = FakeSession(adapter: self, uid: device.uid)
        sessions.append(session)
        return session
    }
    func now() -> Double { time }
    func sleep(_ seconds: Double) {
        time += seconds
        if let disappearAt, time >= disappearAt { available = false }
    }
}

private final class FakeSession: ProbeSession {
    unowned let adapter: FakeAdapter
    let uid: String
    var started: Double?
    var stops = 0
    init(adapter: FakeAdapter, uid: String) { self.adapter = adapter; self.uid = uid }
    func start() -> Int32 { started = adapter.time; return 0 }
    func stop() -> Int32 { stops += 1; return 0 }
    func counters() -> InputCounters {
        let count = started.map { UInt64((adapter.time - $0) * 4) } ?? 0
        var result = InputCounters(generation: 1, renders: count, frames: count * 100, timestamp: count * 1000)
        if let changeAt = adapter.changeAt, adapter.time >= changeAt { result.propertyChanged = true }
        return result
    }
    func hardware() -> InputHardwareSnapshot {
        let format = InputHardwareFormat(sampleRate: 48000, formatID: 0, formatFlags: 0,
            bytesPerPacket: 4, framesPerPacket: 1, bytesPerFrame: 4, channelsPerFrame: 1, bitsPerChannel: 32)
        return InputHardwareSnapshot(hardwareFormat: format, clientFormat: format,
            hardwareFormatStatus: 0, clientFormatStatus: 0, nominalRate: 48000, nominalRateStatus: 0,
            channels: 1, channelsStatus: 0, bufferFrames: 128, bufferFramesStatus: 0,
            deviceLatency: 0, deviceLatencyStatus: 0, streamLatency: 0, streamLatencyStatus: 0,
            safetyOffset: 0, safetyOffsetStatus: 0)
    }
}

private let probeSelection = Data("""
{"schemaVersion":1,"a":{"inputUID":"A","outputUID":"A"},"b":{"inputUID":"B","outputUID":"B"}}
""".utf8)

@Test func probeRunsSeparateOrdersAndNeverPromotesSyntheticEvidence() throws {
    let adapter = FakeAdapter()
    var progress: [String] = []
    let result = try InputProbe.run(selectionJSON: probeSelection, duration: 60, adapter: adapter,
                                    onEvent: { kind, detail in
                                        if kind == "progress" { progress.append(detail) }
                                    }, cancelled: { false })
    #expect(["A alone", "B alone", "A->B", "B->A"].allSatisfy { name in
        progress.contains { $0.hasPrefix(name + ":") }
    })
    #expect(result.stages.map(\.name) == ["A alone", "B alone", "A->B", "B->A"])
    #expect(result.stages.allSatisfy { $0.status == .pass })
    #expect(result.stages[2].overlapSeconds >= 60 && result.stages[3].overlapSeconds >= 60)
    #expect(adapter.sessions.map(\.uid) == ["A", "B", "A", "B", "B", "A"])
    #expect(adapter.sessions.allSatisfy { $0.stops == 1 })
    #expect(result.inputTransport.status == .inconclusive)
    #expect(result.inputTransport.kind == .syntheticTest)
    #expect(result.microphoneIndependence.status == .notTested)
    let decoded = try JSONDecoder().decode(InputProbeReport.self, from: JSONEncoder().encode(result))
    #expect(decoded.stages.count == 4)
}

@Test func probeStopsCaptureOnCancellationAndRejectsShortDuration() throws {
    let adapter = FakeAdapter()
    #expect(throws: InputProbe.Problem.self) {
        try InputProbe.run(selectionJSON: probeSelection, duration: 59, adapter: adapter,
                           onEvent: { _, _ in }, cancelled: { false })
    }
    #expect(throws: InputProbe.Problem.self) {
        try InputProbe.run(selectionJSON: probeSelection, duration: 60, adapter: adapter,
                           onEvent: { _, _ in }, cancelled: { adapter.time >= 0.5 })
    }
    #expect(adapter.sessions.count == 1)
    #expect(adapter.sessions.first?.stops == 1)
}

@Test func probeStopsOnRemovalOrFormatChange() throws {
    for removal in [false, true] {
        let adapter = FakeAdapter()
        if removal { adapter.disappearAt = 0.5 } else { adapter.changeAt = 0.5 }
        let result = try InputProbe.run(selectionJSON: probeSelection, duration: 60, adapter: adapter,
                                        onEvent: { _, _ in }, cancelled: { false })
        #expect(result.stages[0].status == .fail)
        #expect(result.stages.dropFirst().allSatisfy { $0.status == .notTested })
        #expect(adapter.sessions.first?.stops == 1)
    }
}

@Test func probeDoesNotOpenNextMicrophoneUntilIdle() throws {
    let adapter = FakeAdapter()
    let output = RouteIsolation.Output(rate: 48_000, channels: 2)
    let isolation = RouteIsolation {
        adapter.sessions.isEmpty ? .init(first: output, second: output) : nil
    }
    let result = try InputProbe.run(selectionJSON: probeSelection, duration: 60, adapter: adapter,
                                    isolation: isolation, onEvent: { _, _ in }, cancelled: { false })
    #expect(result.stages.map(\.status) == [.pass, .notTested, .notTested, .notTested])
    #expect(adapter.sessions.map(\.uid) == ["A"])
    #expect(result.inputTransport.status == .notTested)
    #expect(result.inputTransport.reason == RouteIsolation.Blocked.unstable.rawValue)
}

@Test func probeReportsMissingHardwareWithoutOpeningCapture() throws {
    let adapter = FakeAdapter()
    adapter.available = false
    let result = try InputProbe.run(selectionJSON: probeSelection, duration: 60, adapter: adapter,
                                    onEvent: { _, _ in }, cancelled: { false })
    #expect(result.missingHardware == ["A", "B"])
    #expect(result.inputTransport.status == .notTested)
    #expect(result.stages.allSatisfy { $0.status == .notTested })
    #expect(adapter.sessions.isEmpty)
}
