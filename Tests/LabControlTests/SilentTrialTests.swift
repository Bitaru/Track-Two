import ConversationCore
import CoreAudio
import Testing

@testable import LabControl

final class SilentTrialFixture {
    let adapter = SimulatedAdapter(scenario: "silent-simulation", leakLevel: 0)
    var sinks: [SilentTrialSink] = []
    var failStart = false
    var failStop = false
    var slowStart = false
    var stale = false
    var lostBaseline = false
    var phase = ""
    var onInputConstruction: () -> Void = {}
    var onSinkConstruction: () -> Void = {}
    var idleDelay = 0.0
    var idleSince: Double?
    var busyInput = false
    var externalOutput: UInt32?
    var routeRate = 48_000.0
    var routeAlive = true
    var routeLostUID: String?
    var routeUIDChanged = false
    var defaultChanged = false
    var routeObservations = 0
    let endpoints: [String: Endpoint]

    init() {
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        let uids = [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID, "out-a", "out-b"]
        endpoints = Dictionary(
            uniqueKeysWithValues: roles.enumerated().map { index, role in
                (
                    role,
                    Endpoint(
                        uid: uids[index], deviceID: UInt32(index + 10), name: role,
                        transport: kAudioDeviceTransportTypeBluetooth,
                        inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
                )
            })
        adapter.silentInput = { [unowned self] uid in
            self.lostBaseline && self.phase == "baseline" && uid == SimulatedAdapter.secondUID
                ? .missing : .signal
        }
    }

    func trial(defaults: (() throws -> AudioDefaults)? = nil) throws -> SilentTrial {
        let output = RouteIsolation.Output(rate: 48_000, channels: 2)
        let isolation = RouteIsolation { [unowned self] in
            guard !self.adapter.sessions.contains(where: \.running),
                !self.sinks.contains(where: \.running)
            else { return nil }
            if !self.adapter.sessions.isEmpty && self.idleDelay > 0 {
                if self.idleSince == nil { self.idleSince = self.adapter.now() }
                if self.adapter.now() - self.idleSince! < self.idleDelay { return nil }
            }
            return .init(first: output, second: output)
        }
        let routes = try SilentRoutes(
            endpoints: endpoints,
            defaults: defaults ?? { [unowned self] in
                AudioDefaults(input: self.defaultChanged ? 93 : 90, output: 91, systemOutput: 92)
            },
            observe: { [unowned self] endpoint, input in
                self.routeObservations += 1
                let running =
                    input
                    ? self.adapter.sessions.contains { $0.uid == endpoint.uid && $0.running }
                    : self.sinks.contains { $0.id == endpoint.deviceID && $0.running }
                let settling =
                    input && self.idleDelay > 0 && self.adapter.sessions.contains { $0.starts > 0 }
                    && !self.adapter.sessions.contains(where: \.running)
                    && (self.idleSince.map { self.adapter.now() - $0 < self.idleDelay } ?? true)
                return .init(
                    uid: self.routeUIDChanged ? "different" : endpoint.uid,
                    alive: self.routeAlive && self.routeLostUID != endpoint.uid, transport: endpoint.transport,
                    rate: self.routeRate, channels: input ? 1 : 2,
                    busy: running || settling || (input ? self.busyInput : self.externalOutput == endpoint.deviceID))
            })
        let wrapper = SilentConstructionAdapter(base: adapter) { [unowned self] in self.onInputConstruction() }
        let makeSink: (UInt32) throws -> any SilentSink = { [unowned self] id in
            let sink = SilentTrialSink(id: id, fixture: self)
            self.sinks.append(sink)
            self.onSinkConstruction()
            return sink
        }
        return SilentTrial(
            endpoints: endpoints, adapter: wrapper, isolation: isolation, routes: routes, makeSink: makeSink)
    }

    func event(_ kind: String, _ detail: String) {
        if kind == "silentStage" { phase = detail }
    }
}

private struct SilentConstructionAdapter: IndependentAdapter {
    let base: SimulatedAdapter
    let onMake: () -> Void

    func makeSession(uid: String) throws -> any IndependentSession {
        let session = try base.makeSession(uid: uid)
        onMake()
        return session
    }
    func now() -> Double { base.now() }
    func sleep(_ seconds: Double) { base.sleep(seconds) }
}

final class SilentTrialSink: SilentSink, VoiceOutput {
    let id: UInt32
    unowned let fixture: SilentTrialFixture
    var running = false
    var starts = 0
    var stops = 0
    var startTime = 0.0
    var voice: VoiceLane?

    func attachVoice(_ lane: VoiceLane) throws { voice = lane }

    init(id: UInt32, fixture: SilentTrialFixture) {
        self.id = id
        self.fixture = fixture
    }
    func start() throws {
        starts += 1
        if fixture.slowStart { fixture.adapter.sleep(0.6) }
        if fixture.failStart { throw SilentSinkError(operation: "start", status: -12, stopStatus: nil) }
        running = true
        startTime = fixture.adapter.now()
    }
    func snapshot() throws -> SilentTotals {
        let count = fixture.stale ? 0 : UInt64(max(0, fixture.adapter.now() - startTime) * 50)
        return .init(callbacks: count, frames: count * 960, rate: 48_000, channels: 2)
    }
    func stop() throws {
        stops += 1
        running = false
        if fixture.failStop { throw SilentSinkError(operation: "stop", status: -13, stopStatus: nil) }
    }
}
@Test func silentTrialWaitsForNormalDelayedIdle() throws {
    let fixture = SilentTrialFixture()
    fixture.idleDelay = 0.5
    let report = try fixture.trial().run(order: .ab, event: fixture.event, cancelled: { false })
    #expect(report.recovered && report.issue == nil && report.finding == .sustained)
}
@Test func silentTrialRejectsInputBecomingBusyDuringConstruction() throws {
    let fixture = SilentTrialFixture()
    fixture.onInputConstruction = { fixture.busyInput = true }
    let report = try fixture.trial().run(order: .ab, event: fixture.event, cancelled: { false })
    #expect(report.issue == .route && report.stage == .anchor && report.windows.isEmpty)
    #expect(fixture.adapter.sessions.count == 1 && fixture.adapter.sessions[0].starts == 0)
    #expect(fixture.sinks.isEmpty)
}
@Test func silentTrialCancelsDuringConstructionWithoutStartingResource() throws {
    for input in [true, false] {
        let fixture = SilentTrialFixture()
        var cancelled = false
        if input {
            fixture.onInputConstruction = { cancelled = true }
        } else {
            fixture.onSinkConstruction = { cancelled = true }
        }
        #expect(throws: IndependentCapture.Problem.self) {
            try fixture.trial().run(order: .ab, event: fixture.event, cancelled: { cancelled })
        }
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
        if input {
            #expect(fixture.adapter.sessions.count == 1 && fixture.adapter.sessions[0].starts == 0)
            #expect(fixture.sinks.isEmpty)
        } else {
            #expect(fixture.sinks.count == 1 && fixture.sinks[0].starts == 0 && fixture.sinks[0].stops == 1)
        }
    }
}
@Test func silentTrialBoundsStageEventDelayAndPreservesWindows() throws {
    let fixture = SilentTrialFixture()
    let report = try fixture.trial().run(
        order: .ab,
        event: { kind, detail in
            fixture.event(kind, detail)
            if kind == "silentStage" && detail == "baseline" { fixture.adapter.sleep(0.6) }
        }, cancelled: { false })
    #expect(report.stage == .baseline && report.issue == .timing && !report.windows.isEmpty)
    #expect(fixture.adapter.sessions.count == 1)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
    #expect(fixture.sinks.isEmpty)
}
@Test func silentTrialCancellationStopsOwnedInput() throws {
    let fixture = SilentTrialFixture()
    var cancel = false
    #expect(throws: IndependentCapture.Problem.self) {
        try fixture.trial().run(
            order: .ab,
            event: { kind, detail in
                fixture.event(kind, detail)
                if kind == "silentStage" && detail == "baseline" { cancel = true }
            }, cancelled: { cancel })
    }
    #expect(fixture.adapter.sessions.count == 1)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
    #expect(fixture.sinks.isEmpty)
}
@Test func silentTrialNeverRetriesFailedOutputStart() throws {
    let fixture = SilentTrialFixture()
    fixture.failStart = true
    let report = try fixture.trial().run(order: .ab, event: fixture.event, cancelled: { false })
    #expect(report.stage == .first && report.issue == .output)
    #expect(fixture.sinks.count == 1 && fixture.sinks[0].starts == 1 && fixture.sinks[0].stops == 1)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
}
@Test func silentTrialRejectsSlowStartAndStaleOutput() throws {
    for slow in [true, false] {
        let fixture = SilentTrialFixture()
        fixture.slowStart = slow
        fixture.stale = !slow
        let report = try fixture.trial().run(order: .ab, event: fixture.event, cancelled: { false })
        #expect(report.stage == .first)
        #expect(slow ? report.issue == .timing : report.finding == .stalledAOutput)
        #expect(fixture.sinks.count == 1 && fixture.sinks[0].stops == 1)
        #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
    }
}
@Test func silentTrialStopsBeforeOutputWhenBaselineFails() throws {
    let fixture = SilentTrialFixture()
    fixture.lostBaseline = true
    let report = try fixture.trial().run(order: .ba, event: fixture.event, cancelled: { false })
    #expect(report.stage == .baseline && report.finding != nil)
    #expect(fixture.sinks.isEmpty)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
}
@Test func silentTrialReportsUnsuccessfulCleanupWithoutRetry() throws {
    let fixture = SilentTrialFixture()
    fixture.failStop = true
    let report = try fixture.trial().run(order: .ab, event: fixture.event, cancelled: { false })
    #expect(report.stage == .second && report.issue == .cleanup && !report.recovered)
    #expect(fixture.sinks.count == 2)
    #expect(fixture.sinks.allSatisfy { $0.stops == 1 && !$0.running })
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
}

enum SilentTrialEventError: Error { case rejected }
@Test func silentTrialPropagatesEventErrorsAfterCleanup() throws {
    let fixture = SilentTrialFixture()
    #expect(throws: SilentTrialEventError.self) {
        try fixture.trial().run(
            order: .ab,
            event: { kind, detail in
                fixture.event(kind, detail)
                if kind == "silentStage" && detail == "both" { throw SilentTrialEventError.rejected }
            }, cancelled: { false })
    }
    #expect(fixture.sinks.count == 1 && fixture.sinks[0].stops == 1)
    #expect(fixture.adapter.sessions.allSatisfy { !$0.running })
}
