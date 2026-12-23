import ConversationCore
import CoreAudio

public struct SilentSimulation: Encodable, Sendable {
    let scenario: String
    let synthetic = true
    public let matchedExpectation: Bool
    let report: SilentMeasurement

    public static func run(scenario: String) throws -> Self {
        let parts = scenario.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3, parts[0] == "silent",
            parts[1] == "ab" || parts[1] == "ba"
        else { throw AudioSimulation.Problem.invalidScenario }
        let order: StagedOrder = parts[1] == "ab" ? .ab : .ba
        let fault = parts.count == 3 ? String(parts[2]) : ""
        guard parts.count == 2 || !fault.isEmpty,
            ["", "drop", "gap", "stall", "format", "disconnect", "startup", "recovery"].contains(fault)
        else { throw AudioSimulation.Problem.invalidScenario }

        let fixture = SilentSimulationFixture(order: order, fault: fault)
        let report = try fixture.run()
        return Self(scenario: scenario, matchedExpectation: fixture.matches(report), report: report)
    }
}

private final class SilentSimulationFixture {
    let order: StagedOrder
    let fault: String
    let adapter = SimulatedAdapter(scenario: "silent-simulation", leakLevel: 0)
    let endpoints: [String: Endpoint]
    var stage: SilentPlayback.Stage = .anchor
    var stageStart = 0.0
    var stages: [SilentPlayback.Stage] = []
    var sinks: [UInt32: SilentSimulationSink] = [:]
    var starts: [UInt32] = []

    init(order: StagedOrder, fault: String) {
        self.order = order
        self.fault = fault
        let roles = ["aInput", "bInput", "aOutput", "bOutput"]
        let uids = [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID, "synthetic-output-A", "synthetic-output-B"]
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
    }

    func run() throws -> SilentMeasurement {
        adapter.silentInput = { [unowned self] uid in
            if self.fault == "drop", self.stage == .both, uid == SimulatedAdapter.secondUID { return .silence }
            if self.fault == "gap", self.stage == .first, uid == SimulatedAdapter.firstUID { return .missing }
            return .signal
        }
        let output = RouteIsolation.Output(rate: 48_000, channels: 2)
        let isolation = RouteIsolation { [unowned self] in
            if self.adapter.sessions.contains(where: \.running) || self.sinks.values.contains(where: \.running) {
                return nil
            }
            if self.fault == "recovery" && !self.adapter.sessions.isEmpty { return nil }
            return .init(first: output, second: output)
        }
        let routes = try SilentRoutes(
            endpoints: endpoints,
            defaults: {
                AudioDefaults(input: 90, output: 91, systemOutput: 92)
            },
            observe: { [unowned self] endpoint, input in
                let affected =
                    self.stage == .both && self.adapter.now() - self.stageStart >= 0.1
                    && self.adapter.sessions.contains(where: \.running)
                let active =
                    input
                    ? self.adapter.sessions.contains { $0.uid == endpoint.uid && $0.running }
                    : self.sinks[endpoint.deviceID]?.running == true
                let changed = affected && self.fault == "format" && endpoint.deviceID == 12
                let disconnected = affected && self.fault == "disconnect" && endpoint.deviceID == 11
                let rate: Double = input ? (endpoint.deviceID == 10 ? 24_000 : 16_000) : (changed ? 44_100 : 48_000)
                return SilentRoutes.Observation(
                    uid: endpoint.uid, alive: !disconnected, transport: endpoint.transport,
                    rate: rate, channels: input ? 1 : 2, busy: active)
            })
        let trial = SilentTrial(
            endpoints: endpoints, adapter: adapter, isolation: isolation, routes: routes
        ) { [unowned self] deviceID in
            let sink = SilentSimulationSink(fixture: self, deviceID: deviceID)
            self.sinks[deviceID] = sink
            return sink
        }
        return try trial.run(
            order: order,
            event: { [unowned self] kind, value in
                if kind == "silentStage", let next = SilentPlayback.Stage(rawValue: value) {
                    self.stage = next
                    self.stageStart = self.adapter.now()
                    self.stages.append(next)
                }
            }, cancelled: { false })
    }

    func matches(_ report: SilentMeasurement) -> Bool {
        let expectedFinding: SilentPlayback.Finding?
        let expectedIssue: SilentIssue?
        let expectedStage: SilentPlayback.Stage
        switch fault {
        case "drop": (expectedFinding, expectedIssue, expectedStage) = (.lostB, nil, .both)
        case "gap": (expectedFinding, expectedIssue, expectedStage) = (.missingAFrames, nil, .first)
        case "stall": (expectedFinding, expectedIssue, expectedStage) = (.stalledAOutput, nil, .both)
        case "format": (expectedFinding, expectedIssue, expectedStage) = (nil, .format, .both)
        case "disconnect": (expectedFinding, expectedIssue, expectedStage) = (nil, .route, .both)
        case "startup": (expectedFinding, expectedIssue, expectedStage) = (nil, .output, .both)
        case "recovery": (expectedFinding, expectedIssue, expectedStage) = (.sustained, .cleanup, .recovery)
        default: (expectedFinding, expectedIssue, expectedStage) = (.sustained, nil, .recovery)
        }
        let first: UInt32 = order == .ab ? 12 : 13
        let second: UInt32 = order == .ab ? 13 : 12
        let expectedStarts = fault == "gap" ? [first] : [first, second]
        let allStages: [SilentPlayback.Stage] = [.anchor, .baseline, .first, .both, .second, .recovery]
        let end = allStages.firstIndex(of: expectedStage)!
        let expectedStages = Array(allStages[...end])
        let expectedTransitions = fault == "startup" ? Array(expectedStages.dropLast()) : expectedStages
        return report.synthetic && report.order == order && report.finding == expectedFinding
            && report.issue == expectedIssue && report.stage == expectedStage
            && report.recovered == (fault != "recovery") && report.outcome != .passed
            && starts == expectedStarts && stages == expectedStages
            && report.transitions.map(\.stage) == expectedTransitions
            && adapter.sessions.map(\.uid) == [SimulatedAdapter.firstUID, SimulatedAdapter.secondUID]
            && adapter.sessions.allSatisfy { $0.starts == 1 && !$0.running }
            && sinks.values.allSatisfy { !$0.running && $0.stops == $0.successfulStarts }
    }
}

private final class SilentSimulationSink: SilentSink {
    unowned let fixture: SilentSimulationFixture
    let deviceID: UInt32
    private(set) var running = false
    private(set) var successfulStarts = 0
    private(set) var stops = 0
    private var lastTime = 0.0
    private var activeSeconds = 0.0

    init(fixture: SilentSimulationFixture, deviceID: UInt32) {
        self.fixture = fixture
        self.deviceID = deviceID
    }

    func start() throws {
        fixture.starts.append(deviceID)
        if fixture.fault == "startup" && fixture.starts.count == 2 {
            throw SilentSinkError(operation: "synthetic start", status: -1, stopStatus: nil)
        }
        successfulStarts += 1
        running = true
        lastTime = fixture.adapter.now()
    }

    func snapshot() throws -> SilentTotals {
        let now = fixture.adapter.now()
        if running && !(fixture.fault == "stall" && fixture.stage == .both && deviceID == 12) {
            activeSeconds += now - lastTime
        }
        lastTime = now
        let callbacks = UInt64((activeSeconds * 50 + 0.000_001).rounded(.down))
        return SilentTotals(callbacks: callbacks, frames: callbacks * 960, rate: 48_000, channels: 2)
    }

    func stop() throws {
        if running { stops += 1 }
        running = false
    }
}
