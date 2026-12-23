import ConversationCore

@testable import LabControl

// Virtual sessions preserve the underlying preflight counters and inject role-specific PCM.
final class BridgeFixture: IndependentAdapter {
    let silent = SilentTrialFixture()
    private(set) var sessions: [BridgeFixtureInput] = []
    var failInputUID: String?
    var failInputStartUID: String?
    var failInputConstructionUID: String?
    var inputCheck: (String) throws -> Void = { _ in }
    var inputReport: (String, IndependentCaptureReport) -> IndependentCaptureReport = { _, report in report }
    var onInputConstruction: (String) -> Void = { _ in }
    var onInputStart: (String) -> Void = { _ in }
    var onInputAttach: (String) -> Void = { _ in }
    var onSinkStart: (UInt32) -> Void = { _ in }
    var onSinkAttach: (UInt32) -> Void = { _ in }
    var defaultsOverride: (() -> AudioDefaults)?
    var onSleep: () -> Void = {}
    var renderedA: [Float] = []
    var renderedB: [Float] = []

    func transport() throws -> OutputTransport {
        let trial = try silent.trial(defaults: defaultsOverride)
        return OutputTransport(
            endpoints: trial.endpoints, isolation: trial.isolation, routes: trial.routes,
            makeSink: { id in
                BridgeFixtureSink(base: try trial.makeSink(id), id: id, fixture: self)
            }, now: now, sleep: sleep, synthetic: true, inputAdapter: self)
    }

    func makeSession(uid: String) throws -> any IndependentSession {
        if failInputConstructionUID == uid {
            throw IndependentCapture.Problem.unavailable("Synthetic input construction failed")
        }
        let session = BridgeFixtureInput(base: try silent.adapter.makeSession(uid: uid), uid: uid, fixture: self)
        sessions.append(session)
        onInputConstruction(uid)
        return session
    }

    func now() -> Double { silent.adapter.now() }

    func sleep(_ seconds: Double) {
        silent.adapter.sleep(seconds)
        onSleep()
        let frames = Int((seconds * 48_000).rounded())
        guard frames > 0 else { return }
        for session in sessions { session.push(frames: frames) }
        for sink in silent.sinks where sink.running {
            guard let lane = sink.voice else { continue }
            var samples = [Float](repeating: 0, count: frames * 2)
            _ = samples.withUnsafeMutableBufferPointer { lane.render($0.baseAddress!, frames: frames, channels: 2) }
            let audible = samples.filter { $0 != 0 }
            if sink.id == silent.endpoints["aOutput"]?.deviceID { renderedA.append(contentsOf: audible) }
            if sink.id == silent.endpoints["bOutput"]?.deviceID { renderedB.append(contentsOf: audible) }
        }
    }

    func clearRendered() {
        renderedA.removeAll()
        renderedB.removeAll()
    }
}

final class BridgeFixtureInput: IndependentSession, VoiceInput {
    let base: any IndependentSession
    let uid: String
    unowned let fixture: BridgeFixture
    private(set) var lane: VoiceLane?
    private(set) var running = false
    private(set) var stops = 0

    init(base: any IndependentSession, uid: String, fixture: BridgeFixture) {
        self.base = base
        self.uid = uid
        self.fixture = fixture
    }

    func start() throws {
        if fixture.failInputStartUID == uid {
            throw IndependentCapture.Problem.unavailable("Synthetic input start failed")
        }
        try base.start()
        running = true
        fixture.onInputStart(uid)
    }
    func stop() {
        stops += 1
        running = false
        base.stop()
    }
    func check() throws {
        try fixture.inputCheck(uid)
        try base.check()
    }
    func report(uid: String, elapsed: Double) -> IndependentCaptureReport {
        fixture.inputReport(uid, base.report(uid: uid, elapsed: elapsed))
    }
    func attachVoice(_ lane: VoiceLane) throws {
        guard fixture.failInputUID != uid, self.lane == nil else {
            throw IndependentCapture.Problem.unavailable("Synthetic input attachment failed")
        }
        self.lane = lane
        fixture.onInputAttach(uid)
    }
    func push(frames: Int) {
        guard running, let lane else { return }
        let value: Float = uid == SimulatedAdapter.firstUID ? 0.2 : -0.2
        let samples = [Float](repeating: value, count: frames)
        _ = samples.withUnsafeBytes { lane.push($0.baseAddress!, frames: frames, float32: true) }
    }
}

final class BridgeFixtureSink: SilentSink, VoiceOutput {
    let base: any SilentSink
    let id: UInt32
    unowned let fixture: BridgeFixture

    init(base: any SilentSink, id: UInt32, fixture: BridgeFixture) {
        self.base = base
        self.id = id
        self.fixture = fixture
    }

    func start() throws {
        try base.start()
        fixture.onSinkStart(id)
    }

    func stop() throws { try base.stop() }
    func snapshot() throws -> SilentTotals { try base.snapshot() }

    func attachVoice(_ lane: VoiceLane) throws {
        guard let output = base as? any VoiceOutput else {
            throw IndependentCapture.Problem.unavailable("Synthetic output attachment failed")
        }
        try output.attachVoice(lane)
        fixture.onSinkAttach(id)
    }
}
