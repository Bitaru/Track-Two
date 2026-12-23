import ConversationCore
import CoreAudio

// A fresh instance owns one generation and a virtual clock. It never queries hardware.
final class RecoveryAdapter: IndependentAdapter {
    let base = SimulatedAdapter(scenario: "silent-simulation", leakLevel: 0)
    let endpoints: [String: Endpoint]
    let rate: Double
    var defaults: () throws -> AudioDefaults = { AudioDefaults(input: 90, output: 91, systemOutput: 92) }
    var fault = ""
    var inputs: [RecoveryInput] = []
    var sinks: [RecoverySink] = []
    var inputStarts = 0
    var inputStops = 0
    var sinkStarts = 0
    var sinkStops = 0
    var voiceAttachments = 0
    var audibleA = 0
    var audibleB = 0
    var wrongA = 0
    var wrongB = 0
    var observedRates: [Double] = []
    var observedChannels: [Int] = []
    var onInputStart: (String) -> Void = { _ in }
    var onInputStop: (String) -> Void = { _ in }

    init(endpoints: [String: Endpoint], rate: Double) {
        self.endpoints = endpoints
        self.rate = rate
    }

    func makeSession(uid: String) throws -> any IndependentSession {
        let input = RecoveryInput(base: try base.makeSession(uid: uid), uid: uid, owner: self)
        inputs.append(input)
        return input
    }

    func now() -> Double { base.now() }

    func record(_ routes: SilentRoutes.Snapshot) {
        let formats = [routes.aInput, routes.bInput, routes.aOutput, routes.bOutput]
        observedRates = formats.map(\.rate)
        observedChannels = formats.map(\.channels)
    }

    func sleep(_ seconds: Double) {
        base.sleep(seconds)
        let frames = Int((seconds * rate).rounded())
        guard frames > 0 else { return }
        for input in inputs { input.push(frames: frames) }
        for sink in sinks { sink.render(frames: frames) }
    }

    func observation(_ endpoint: Endpoint, input: Bool) throws -> SilentRoutes.Observation {
        let active = input
            ? inputs.contains { $0.uid == endpoint.uid && $0.running }
            : sinks.contains { $0.id == endpoint.deviceID && $0.running }
        let affected = endpoint.uid == SimulatedAdapter.secondUID && active
        let changed = endpoint.uid == "recovery-output-A" && active && fault == "format"
        if endpoint.uid == SimulatedAdapter.secondUID && fault == "readDisconnect" {
            var failure = RecoveryReadFailure(
                status: kAudioHardwareBadObjectError, selector: kAudioDevicePropertyTransportType)
            failure.deviceID = endpoint.deviceID
            throw failure
        }
        return .init(
            uid: endpoint.uid, alive: !(affected && fault == "disconnect"),
            transport: endpoint.transport, rate: changed ? rate + 1_000 : rate,
            channels: input ? 1 : 2, busy: active)
    }

    func transport() throws -> OutputTransport {
        let output = RouteIsolation.Output(rate: rate, channels: 2)
        let isolation = RouteIsolation { [unowned self] in
            guard !self.inputs.contains(where: \.running), !self.sinks.contains(where: \.running) else { return nil }
            return .init(first: output, second: output)
        }
        let routes = try SilentRoutes(
            endpoints: endpoints, defaults: defaults,
            observe: { [unowned self] in try self.observation($0, input: $1) })
        return OutputTransport(
            endpoints: endpoints, isolation: isolation, routes: routes,
            makeSink: { [unowned self] id in
                let sink = RecoverySink(id: id, owner: self)
                self.sinks.append(sink)
                return sink
            }, now: now, sleep: sleep, synthetic: true, inputAdapter: self)
    }
}

final class RecoveryInput: IndependentSession, VoiceInput {
    let base: any IndependentSession
    let uid: String
    unowned let owner: RecoveryAdapter
    var running = false
    var starts = 0
    var stops = 0
    var lane: VoiceLane?

    init(base: any IndependentSession, uid: String, owner: RecoveryAdapter) {
        self.base = base
        self.uid = uid
        self.owner = owner
    }
    func start() throws {
        try base.start()
        running = true
        starts += 1
        owner.inputStarts += 1
        owner.onInputStart(uid)
    }
    func stop() {
        owner.onInputStop(uid)
        stops += 1
        owner.inputStops += 1
        running = false
        base.stop()
    }
    func check() throws { try base.check() }
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport { base.report(uid: uid, elapsed: elapsed) }
    func attachVoice(_ lane: VoiceLane) throws {
        owner.voiceAttachments += 1
        self.lane = lane
    }
    func push(frames: Int) {
        guard running, let lane else { return }
        let value: Float = uid == SimulatedAdapter.firstUID ? 0.2 : -0.2
        let samples = [Float](repeating: value, count: frames)
        _ = samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: frames, float32: true) }
    }
}

final class RecoverySink: SilentSink, VoiceOutput {
    let id: UInt32
    unowned let owner: RecoveryAdapter
    var running = false
    var startTime = 0.0
    var starts = 0
    var stops = 0
    var lane: VoiceLane?

    init(id: UInt32, owner: RecoveryAdapter) {
        self.id = id
        self.owner = owner
    }
    func start() throws {
        running = true
        startTime = owner.now()
        starts += 1
        owner.sinkStarts += 1
    }
    func stop() throws {
        stops += 1
        owner.sinkStops += 1
        running = false
    }
    func attachVoice(_ lane: VoiceLane) throws {
        owner.voiceAttachments += 1
        self.lane = lane
    }
    func snapshot() throws -> SilentTotals {
        let callbacks = UInt64(max(0, owner.now() - startTime) * 50)
        return .init(callbacks: callbacks, frames: callbacks * UInt64(owner.rate / 50), rate: owner.rate, channels: 2)
    }
    func render(frames: Int) {
        guard running, let lane else { return }
        var samples = [Float](repeating: 0, count: frames * 2)
        _ = samples.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: frames, channels: 2) }
        let destinationA = id == owner.endpoints["aOutput"]?.deviceID
        for sample in samples where sample != 0 {
            if destinationA {
                owner.audibleA += 1
                if sample > 0 { owner.wrongA += 1 }
            } else {
                owner.audibleB += 1
                if sample < 0 { owner.wrongB += 1 }
            }
        }
    }
}
