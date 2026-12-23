import ConversationCore
import Foundation

// A virtual clock and route source shared by the public rehearsal and policy tests.
final class ArbiterFixture {
    enum Fault: Error { case injected }
    var time: TimeInterval = 0
    var submitted = 0
    var left = 0
    var captures = 0
    var events: [(String, String)] = []
    var isAuthorized = true
    var isConnected = true
    var isCancelled = false
    var initial = ArbiterFixture.hiddenB
    var returned = ArbiterFixture.ready
    var returnAt: TimeInterval = 0.2
    var callbackAt: TimeInterval? = 0.1
    var callbackChanged = true
    var callbackFailed = false
    var callbackTwice = false
    var callback: (@Sendable (Bool, Bool) -> Void)?
    var defaultsBefore = AudioDefaults(input: 11, output: 12, systemOutput: 12)
    var defaultsAfter = AudioDefaults(input: 21, output: 22, systemOutput: 22)
    var defaultsAt: TimeInterval = 0.2
    var report: StagedCapture.Measurement
    private let hidden: Bool
    var duringCapture: ((ArbiterFixture, () -> Bool) throws -> Void)?
    var onPump: ((ArbiterFixture) -> Void)?
    var onSample: ((ArbiterFixture) -> Void)?
    var onDefaults: ((ArbiterFixture) -> Void)?
    var onEvent: ((String, String) throws -> Void)?
    var defaultsError = false
    var sinkIDs: [UInt32] = []
    var sinkStarts = 0
    var sinkStops = 0
    var sinkReleases = 0
    var sinkRunning = false
    var sinkStartTime: TimeInterval?
    var sinkStopTime: TimeInterval?
    var captureTime: TimeInterval?
    var leaveTime: TimeInterval?
    var sinkFault: String?
    var sinkCallbacks: UInt64 = 0
    var sinkFrames: UInt64 = 0
    var sinkRate: Double = 48_000
    var sinkChannels = 2
    var onSinkCreate: ((ArbiterFixture) -> Void)?
    var onSinkStart: ((ArbiterFixture) -> Void)?
    var onSinkStop: ((ArbiterFixture) -> Void)?

    init(silent: Bool = false, hidden: Bool = false) throws {
        self.hidden = hidden
        report = try StagedSimulation.run(scenario: silent ? "staged-silent" : "staged-slow").report
    }

    static let selection = Selection(schemaVersion: 1,
        participantA: .init(inputUID: "11-22-33-44-55-66:input", outputUID: "11-22-33-44-55-66:output"),
        participantB: .init(inputUID: "AA-BB-CC-DD-EE-FF:input", outputUID: "AA-BB-CC-DD-EE-FF:output"))
    static func visible(_ id: UInt32, idle: Bool = true) -> RouteEndpoint { .init(state: .visible, id: id, idle: idle) }
    static let hidden = RouteEndpoint(state: .hidden)
    static let ready = RouteSnapshot(
        aInput: visible(11), aOutput: visible(12), bInput: visible(21), bOutput: visible(22),
        aProfile: .voice, bProfile: .voice, bIsDefaultOutput: true)
    static let hiddenB = RouteSnapshot(
        aInput: visible(11), aOutput: visible(12), bInput: hidden, bOutput: hidden,
        aProfile: .voice, bProfile: .unknown, bIsDefaultOutput: false)
    static let hiddenA = RouteSnapshot(
        aInput: hidden, aOutput: hidden, bInput: visible(21), bOutput: visible(22),
        aProfile: .unknown, bProfile: .voice, bIsDefaultOutput: true)
    static let virtualA = RouteSnapshot(
        aInput: visible(11), aOutput: visible(12), bInput: visible(21), bOutput: visible(22),
        aProfile: .virtual, bProfile: .voice, bIsDefaultOutput: true)
    static let virtualB = RouteSnapshot(
        aInput: visible(11), aOutput: visible(12), bInput: visible(21), bOutput: visible(22),
        aProfile: .voice, bProfile: .virtual, bIsDefaultOutput: true)

    func environment(mode: ArbiterMode) -> ArbiterEnvironment {
        ArbiterEnvironment(
            mode: mode, now: { self.time },
            pump: { interval in
                self.time += interval
                if let callbackTime = self.callbackAt, self.time >= callbackTime, let callback = self.callback {
                    self.callbackAt = nil
                    callback(self.callbackChanged, self.callbackFailed)
                    if self.callbackTwice { callback(self.callbackChanged, self.callbackFailed) }
                }
                self.onPump?(self)
            },
            authorized: { self.isAuthorized }, connected: { _ in self.isConnected },
            sample: { _ in
                self.onSample?(self)
                return self.submitted > 0 && self.time >= self.returnAt ? self.returned : self.initial
            },
            defaults: {
                self.onDefaults?(self)
                if self.defaultsError { throw Fault.injected }
                return self.submitted > 0 && self.time >= self.defaultsAt ? self.defaultsAfter : self.defaultsBefore
            },
            begin: { callback in self.submitted += 1; self.callback = callback },
            leave: { self.left += 1; self.leaveTime = self.time },
            capture: { _, _, cancelled, event in
                self.captures += 1
                guard !self.hidden else { throw Fault.injected }
                self.captureTime = self.time
                try self.duringCapture?(self, cancelled)
                if cancelled() { throw Fault.injected }
                try event("synthetic", "Private synthetic payload must not appear.")
                return self.report
            },
            makeSink: { id in
                self.sinkIDs.append(id)
                self.onSinkCreate?(self)
                if self.sinkFault == "create" { throw Fault.injected }
                return ArbiterFixtureSink(fixture: self)
            })
    }

    func run(mode: ArbiterMode = .observe, deadline: TimeInterval = 70) throws -> (RunOutcome, String) {
        try ArbiterDiagnostic.run(selection: Self.selection, deadline: deadline,
            cancelled: { self.isCancelled }, event: { kind, value in
                self.events.append((kind, value))
                try self.onEvent?(kind, value)
            }, environment: environment(mode: mode))
    }
}

private final class ArbiterFixtureSink: SilentSink {
    unowned let fixture: ArbiterFixture

    init(fixture: ArbiterFixture) { self.fixture = fixture }
    deinit { fixture.sinkReleases += 1 }

    func start() throws {
        fixture.sinkStarts += 1
        if fixture.sinkFault == "start" { throw ArbiterFixture.Fault.injected }
        fixture.sinkRunning = true
        fixture.sinkStartTime = fixture.time
        fixture.onSinkStart?(fixture)
    }

    func snapshot() throws -> SilentTotals {
        if fixture.sinkFault == "snapshot" { throw ArbiterFixture.Fault.injected }
        return SilentTotals(callbacks: fixture.sinkCallbacks, frames: fixture.sinkFrames,
                            rate: fixture.sinkRate, channels: fixture.sinkChannels)
    }

    func stop() throws {
        fixture.sinkStops += 1
        fixture.sinkRunning = false
        fixture.sinkStopTime = fixture.time
        fixture.onSinkStop?(fixture)
        if fixture.sinkFault == "stop" { throw ArbiterFixture.Fault.injected }
    }
}

public struct ArbiterRehearsal: Encodable, Sendable {
    let scenario: String
    let synthetic = true
    let outcome: RunOutcome
    let summary: String
    let requestCount: Int
    let leaveCount: Int
    let captureCount: Int
    let observations: [Observation]
    public let matchedExpectation: Bool

    struct Observation: Encodable, Sendable {
        let kind: String
        let value: String
    }

    public static func run(scenario: String) throws -> Self {
        if ArbiterHiddenRehearsal.scenarios.contains(scenario) {
            return try ArbiterHiddenRehearsal.run(scenario: scenario)
        }
        guard ["arbitrate-audio", "arbitrate-audio-hidden", "arbitrate-audio-silent",
               "arbitrate-output", "arbitrate-output-b", "arbitrate-output-virtual",
               "arbitrate-output-silent", "arbitrate-output-rapid"].contains(scenario) else {
            throw AudioSimulation.Problem.invalidScenario
        }
        let output = scenario.hasPrefix("arbitrate-output")
        let fixture = try ArbiterFixture(silent: scenario.hasSuffix("-silent"))
        configure(fixture, scenario: scenario)
        let (outcome, summary) = try fixture.run(mode: output ? .silentOutput : .observe)
        let observations = fixture.events.map { Observation(kind: $0.0, value: $0.1) }
        let completion = observations.filter { $0.kind == "completion" }
        let defaults = observations.filter { $0.kind == "defaults" }.map(\.value)
        let changedDefaults = defaults.contains("Input: B; playback: B; alert: B.")
        let roleOnlyDefaults = defaults.allSatisfy(isRoleOnlyDefaults)
        let finding = observations.first { $0.kind == "finding" }?.value ?? ""
        let cleanup = observations.contains { $0.kind == "cleanup" }
        let expected: Bool
        switch scenario {
        case "arbitrate-output", "arbitrate-output-b", "arbitrate-output-virtual",
             "arbitrate-output-silent", "arbitrate-output-rapid":
            expected = outputMatches(fixture, scenario: scenario, outcome: outcome, observations: observations)
        case "arbitrate-audio-hidden":
            expected = outcome == .pending && fixture.captures == 0 && !cleanup && !changedDefaults
                && defaults.count == 1
        case "arbitrate-audio-silent":
            expected = outcome == .failed && fixture.captures == 1 && changedDefaults
                && finding.contains("silentPeer") && cleanup && defaults.count == 2
        default:
            expected = outcome == .passed && fixture.captures == 1 && changedDefaults
                && finding.contains("sustained") && cleanup && summary.contains("ownership")
                && defaults.count == 2
        }
        let expectedFlag = ["arbitrate-audio-hidden", "arbitrate-output-rapid"].contains(scenario)
            ? "changed flag no" : "changed flag yes"
        let matched = expected && roleOnlyDefaults && fixture.submitted == 1 && fixture.left == 1
            && completion.count == 1 && completion[0].value.contains(expectedFlag)
            && fixture.report.synthetic && fixture.report.identity == nil && fixture.report.order == nil
        return Self(scenario: scenario, outcome: outcome, summary: summary, requestCount: fixture.submitted,
                    leaveCount: fixture.left, captureCount: fixture.captures, observations: observations,
                    matchedExpectation: matched)
    }

    private static func outputMatches(
        _ fixture: ArbiterFixture, scenario: String, outcome: RunOutcome, observations: [Observation]
    ) -> Bool {
        let virtual = scenario == "arbitrate-output-virtual"
        let silent = scenario == "arbitrate-output-silent"
        let rapid = scenario == "arbitrate-output-rapid"
        let expectedID: UInt32 = scenario == "arbitrate-output-b" ? 22 : 12
        let start = observations.firstIndex { $0.kind == "outputStart" }
        let progress = observations.firstIndex { $0.kind == "outputProgress" }
        let stop = observations.firstIndex { $0.kind == "outputStop" }
        let capture = observations.firstIndex { $0.kind == "capture" }
        let leave = observations.firstIndex { $0.kind == "leave" }
        let ordered = start != nil && progress != nil && stop != nil && leave != nil
            && start! < progress! && progress! < stop! && stop! < leave!
            && (virtual ? capture == nil : capture != nil && stop! < capture!)
        let duration = (fixture.sinkStopTime ?? 0) - (fixture.sinkStartTime ?? 0)
        let stable = virtual || ((fixture.captureTime ?? 0) - (fixture.sinkStopTime ?? 0) >= 0.5)
        let role = expectedID == 12 ? "A" : "B"
        let cleanup = observations.contains { $0.kind == "cleanup" }
        let finding = observations.first { $0.kind == "finding" }?.value ?? ""
        let progressMatches = rapid
            ? fixture.sinkCallbacks == 0 && fixture.sinkFrames == 0
                && progress.map { observations[$0].value == "Output callbacks: 0; frames: 0." } == true
            : fixture.sinkCallbacks > 0 && fixture.sinkFrames > 0
        let rapidDefaults = !rapid || observations.filter { $0.kind == "defaults" }
            .allSatisfy { $0.value == "Input: A; playback: A; alert: B." }
        return outcome == (virtual ? .pending : silent ? .failed : .passed)
            && fixture.captures == (virtual ? 0 : 1)
            && fixture.sinkIDs == [expectedID] && fixture.sinkStarts == 1 && fixture.sinkStops == 1
            && fixture.sinkReleases == 1 && !fixture.sinkRunning && duration <= 5.000_001
            && progressMatches && rapidDefaults && ordered && stable
            && observations[start!].value.contains(role)
            && (virtual ? !cleanup : cleanup && finding.contains(silent ? "silentPeer" : "sustained"))
    }

    private static func isRoleOnlyDefaults(_ value: String) -> Bool {
        let fields = value.components(separatedBy: "; ")
        let roles = ["A", "B", "other"]
        return fields.count == 3
            && roles.contains { fields[0] == "Input: \($0)" }
            && roles.contains { fields[1] == "playback: \($0)" }
            && roles.contains { fields[2] == "alert: \($0)." }
    }

    private static func configureRapid(_ fixture: ArbiterFixture) {
        fixture.defaultsBefore = AudioDefaults(input: 11, output: 12, systemOutput: 22)
        fixture.callbackChanged = false
        func routes(virtual: Bool) -> RouteSnapshot {
            RouteSnapshot(
                aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
                bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
                aProfile: virtual ? .virtual : .media, bProfile: .media, bIsDefaultOutput: false)
        }
        fixture.initial = routes(virtual: true)
        fixture.onSinkStart = { fixture in fixture.initial = routes(virtual: false) }
    }

    private static func configure(_ fixture: ArbiterFixture, scenario: String) {
        if scenario.hasPrefix("arbitrate-output") {
            fixture.initial = scenario == "arbitrate-output-b" ? ArbiterFixture.virtualB : ArbiterFixture.virtualA
            fixture.returned = fixture.initial
            fixture.returnAt = .infinity
            fixture.defaultsAt = .infinity
            if scenario == "arbitrate-output-rapid" {
                configureRapid(fixture)
                return
            }
            fixture.onPump = { fixture in
                guard fixture.sinkRunning else { return }
                fixture.sinkCallbacks += 1
                fixture.sinkFrames += 960
                if scenario != "arbitrate-output-virtual",
                   fixture.time - (fixture.sinkStartTime ?? fixture.time) >= 0.3 {
                    fixture.initial = ArbiterFixture.ready
                }
            }
            return
        }
        if scenario == "arbitrate-audio-hidden" {
            fixture.returnAt = .infinity
            fixture.defaultsAt = .infinity
            fixture.callbackChanged = false
        }
        if scenario != "arbitrate-audio-hidden" {
            fixture.returned = RouteSnapshot(
                aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
                bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
                aProfile: .media, bProfile: .media, bIsDefaultOutput: true)
            fixture.duringCapture = { fixture, checkpoint in
                fixture.time += 0.2
                fixture.returned = RouteSnapshot(
                    aInput: ArbiterFixture.visible(11, idle: false), aOutput: ArbiterFixture.visible(12),
                    bInput: ArbiterFixture.visible(21, idle: false), bOutput: ArbiterFixture.visible(22),
                    aProfile: .voice, bProfile: .voice, bIsDefaultOutput: true)
                _ = checkpoint()
                fixture.time += 0.2
                fixture.returned = RouteSnapshot(
                    aInput: ArbiterFixture.visible(11), aOutput: ArbiterFixture.visible(12),
                    bInput: ArbiterFixture.visible(21), bOutput: ArbiterFixture.visible(22),
                    aProfile: .media, bProfile: .media, bIsDefaultOutput: true)
                _ = checkpoint()
            }
        }
    }
}
