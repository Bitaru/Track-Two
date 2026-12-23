import ConversationCore
import Foundation

// Synthetic routes and time never inspect or modify the host's audio devices.
final class DirectHiddenFixture {
    enum Fault: Error { case injected }
    var time: TimeInterval = 0
    var pairB = false
    var state: RouteEndpoint.State = .hidden
    var profile: RouteSnapshot.Profile = .virtual
    var peerConnected = true
    var isAuthorized = true
    var isCancelled = false
    var defaults = AudioDefaults(input: 21, output: 22, systemOutput: 22)
    var format = DirectOutputFormat(rate: 48_000, channels: 2)
    var targetInputID: UInt32 = 11
    var targetOutputID: UInt32 = 12
    var peerInputID: UInt32 = 21
    var peerOutputID: UInt32 = 22
    var targetIdle = true
    var peerIdle = true
    var events: [(String, String)] = []
    var sinkIDs: [UInt32] = []
    var starts = 0
    var stops = 0
    var disposals = 0
    var running = false
    var startTime: TimeInterval?
    var stopTime: TimeInterval?
    var disposeTime: TimeInterval?
    var callbacks: UInt64 = 0
    var frames: UInt64 = 0
    var snapshotRate: Double = 48_000
    var snapshotChannels = 2
    var fault: String?
    var onPump: ((DirectHiddenFixture) -> Void)?
    var onSample: ((DirectHiddenFixture) -> Void)?
    var onBind: ((DirectHiddenFixture) -> Void)?
    var onStart: ((DirectHiddenFixture) -> Void)?
    var onEvent: ((DirectHiddenFixture, String, String) throws -> Void)?
    var samples = 0
    var snapshots = 0

    init(pairB: Bool = false) {
        self.pairB = pairB
        if pairB {
            targetInputID = 21
            targetOutputID = 22
            peerInputID = 11
            peerOutputID = 12
            defaults = AudioDefaults(input: 11, output: 12, systemOutput: 12)
        }
    }

    func sample() -> DirectRouteSnapshot {
        let input = RouteEndpoint(state: state, id: targetInputID, idle: targetIdle)
        let output = RouteEndpoint(state: state, id: targetOutputID, idle: targetIdle)
        let peerInput = RouteEndpoint(state: .visible, id: peerInputID, idle: peerIdle)
        let peerOutput = RouteEndpoint(state: .visible, id: peerOutputID, idle: peerIdle)
        let routes = RouteSnapshot(aInput: pairB ? peerInput : input, aOutput: pairB ? peerOutput : output,
            bInput: pairB ? input : peerInput, bOutput: pairB ? output : peerOutput,
            aProfile: pairB ? .media : profile, bProfile: pairB ? profile : .media,
            bIsDefaultOutput: !pairB)
        return DirectRouteSnapshot(routes: routes, aFormat: format, bFormat: format)
    }

    func environment() -> DirectHiddenEnvironment {
        DirectHiddenEnvironment(now: { self.time }, pump: { interval in
            self.time += interval
            self.onPump?(self)
        }, authorized: { self.isAuthorized }, connected: { _ in self.peerConnected }, sample: { _ in
            self.samples += 1
            self.onSample?(self)
            if self.fault == "route" { throw Fault.injected }
            return self.sample()
        }, defaults: {
            if self.fault == "defaults" { throw Fault.injected }
            return self.defaults
        }, makeSink: { id in
            self.sinkIDs.append(id)
            self.onBind?(self)
            if let fault = self.fault, ["binding", "readback", "initialization"].contains(fault) {
                throw SilentSinkError(operation: fault, status: -50, stopStatus: nil)
            }
            return DirectHiddenFixtureSink(self)
        })
    }

    func run(deadline: TimeInterval = 10) throws -> (RunOutcome, String) {
        try DirectHiddenDiagnostic.run(selection: ArbiterFixture.selection, deadline: deadline,
            cancelled: { self.isCancelled }, event: { kind, value in
                self.events.append((kind, value))
                try self.onEvent?(self, kind, value)
            }, environment: environment())
    }
}

private final class DirectHiddenFixtureSink: DirectOutputSink {
    let fixture: DirectHiddenFixture
    init(_ fixture: DirectHiddenFixture) { self.fixture = fixture }

    func start() throws {
        fixture.starts += 1
        fixture.startTime = fixture.time
        fixture.running = true
        fixture.onStart?(fixture)
        if fixture.fault == "start" { throw error("start") }
    }

    func snapshot() throws -> SilentTotals {
        fixture.snapshots += 1
        if fixture.fault == "snapshot" && fixture.snapshots > 1 {
            throw error("snapshot")
        }
        return SilentTotals(callbacks: fixture.callbacks, frames: fixture.frames,
                            rate: fixture.snapshotRate, channels: fixture.snapshotChannels)
    }

    func stop() throws {
        fixture.stops += 1
        fixture.stopTime = fixture.time
        fixture.running = false
        if fixture.fault == "stop" { throw error("stop") }
    }

    func dispose() throws {
        fixture.disposals += 1
        fixture.disposeTime = fixture.time
        if fixture.fault == "dispose" { throw error("dispose") }
    }

    private func error(_ operation: String) -> SilentSinkError {
        SilentSinkError(operation: operation, status: -50, stopStatus: nil)
    }
}

public enum DirectHiddenRehearsal {
    private static let scenarios = ["direct-hidden", "direct-hidden-b", "direct-hidden-stuck",
                                    "direct-hidden-virtual", "direct-hidden-rejected"]

    public static func run(scenario: String) throws -> ArbiterRehearsal {
        guard scenarios.contains(scenario) else { throw AudioSimulation.Problem.invalidScenario }
        let fixture = DirectHiddenFixture(pairB: scenario == "direct-hidden-b")
        configure(fixture, scenario: scenario)
        let (outcome, summary) = try fixture.run()
        let observations = fixture.events.map { ArbiterRehearsal.Observation(kind: $0.0, value: $0.1) }
        return ArbiterRehearsal(scenario: scenario, outcome: outcome, summary: summary,
            requestCount: 0, leaveCount: 0, captureCount: 0, observations: observations,
            matchedExpectation: matches(fixture, scenario: scenario, outcome: outcome, observations: observations))
    }

    private static func configure(_ fixture: DirectHiddenFixture, scenario: String) {
        if scenario == "direct-hidden-rejected" { fixture.fault = "binding" }
        if scenario == "direct-hidden-b" {
            fixture.onStart = { $0.state = .visible; $0.profile = .media }
        }
        fixture.onPump = { fixture in
            guard fixture.running else { return }
            fixture.callbacks += 1
            fixture.frames += 480
            if scenario != "direct-hidden-stuck" {
                fixture.state = .visible
                fixture.profile = scenario == "direct-hidden-virtual" ? .virtual : .media
            }
        }
    }

    private static func matches(_ fixture: DirectHiddenFixture, scenario: String, outcome: RunOutcome,
                                observations: [ArbiterRehearsal.Observation]) -> Bool {
        let kinds = observations.map(\.kind)
        let rejected = scenario == "direct-hidden-rejected"
        let pending = scenario == "direct-hidden-stuck" || scenario == "direct-hidden-virtual"
        let expected: RunOutcome = rejected ? .failed : pending ? .pending : .passed
        let common = outcome == expected && fixture.time <= 10.000_001
            && fixture.sinkIDs == [fixture.pairB ? 22 : 12]
            && kinds.contains("routes") && kinds.contains("defaults") && kinds.contains("eligibility")
            && kinds.contains("binding") && !kinds.contains("capture") && !kinds.contains("arbitration")
            && !kinds.contains("leave") && !kinds.contains("finding")
        if rejected {
            return common && fixture.starts == 0 && fixture.stops == 0 && fixture.disposals == 0
                && observations.contains { $0.kind == "failure" && $0.value.contains("-50") }
        }
        guard let start = kinds.firstIndex(of: "outputStart"), let progress = kinds.lastIndex(of: "outputProgress"),
              let stop = kinds.firstIndex(of: "outputStop"), let dispose = kinds.firstIndex(of: "dispose"),
              let cleanup = kinds.firstIndex(of: "cleanup"), let startTime = fixture.startTime,
              let stopTime = fixture.stopTime, let disposeTime = fixture.disposeTime else { return false }
        let expectedProgress = "Output callbacks: \(fixture.callbacks); frames: \(fixture.frames)."
        let progressMatches = observations.contains { $0.kind == "outputProgress" && $0.value == expectedProgress }
        let frameMatches = fixture.pairB ? fixture.frames == 0 : fixture.frames > 0 && fixture.callbacks > 0
        return common && fixture.starts == 1 && fixture.stops == 1 && fixture.disposals == 1 && !fixture.running
            && kinds.contains("readback") && kinds.contains("initialization") && progressMatches && frameMatches
            && start < progress && progress < stop && stop < dispose && dispose < cleanup
            && stopTime - startTime <= 5.000_001 && fixture.time - disposeTime >= 0.5
    }
}
