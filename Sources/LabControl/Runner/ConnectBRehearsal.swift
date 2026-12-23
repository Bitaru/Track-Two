import CoreAudio
import Foundation

// This fixture has no hardware dependencies. Its clock advances only when pumped.
final class ConnectBFixture {
    var time: TimeInterval = 0
    var requests = 0
    var events: [String] = []
    var authorized = true
    var paired = true
    var cancelledAt: TimeInterval = .infinity
    var callbackAt: TimeInterval = 0.2
    var inputAt: TimeInterval = 0.7
    var outputAt: TimeInterval = 1.1
    var callback: ConnectBCompletion = .success
    var submission: Int32 = 0
    var routeOverride: ((TimeInterval, [Endpoint]) -> [Endpoint])?
    var defaultsOverride: ((TimeInterval) throws -> AudioDefaults)?
    var idleOverride: ((Endpoint) -> Bool)?
    var pumpOverride: ((TimeInterval) -> TimeInterval)?
    var pumpTargets: [TimeInterval] = []
    var connectedOverride: ((TimeInterval) -> Bool)?
    var readyOverride: (() -> Bool)?
    var eventOverride: ((String, String) throws -> Void)?
    let selection = Selection(
        schemaVersion: 1,
        participantA: .init(inputUID: "AA-BB-CC-DD-EE-01:input", outputUID: "AA-BB-CC-DD-EE-01:output"),
        participantB: .init(inputUID: "AA-BB-CC-DD-EE-02:input", outputUID: "AA-BB-CC-DD-EE-02:output"))
    var defaults = AudioDefaults(input: 2, output: 3, systemOutput: 3)

    func routes() -> [Endpoint] {
        func endpoint(_ uid: String, _ id: UInt32, _ input: Bool) -> Endpoint {
            Endpoint(
                uid: uid, deviceID: id, name: "synthetic", transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: input ? 1 : 0, outputChannels: input ? 0 : 2)
        }
        var result = [
            endpoint(selection.participantA.inputUID, 2, true),
            endpoint(selection.participantA.outputUID, 3, false)
        ]
        if requests > 0 && time >= inputAt { result.append(endpoint(selection.participantB.inputUID, 4, true)) }
        if requests > 0 && time >= outputAt { result.append(endpoint(selection.participantB.outputUID, 5, false)) }
        return routeOverride?(time, result) ?? result
    }

    func run(deadline: TimeInterval = 20) throws -> ConnectBResult {
        let environment = ConnectBEnvironment(
            now: { self.time }, pump: { self.pump($0) }, authorized: { self.authorized },
            routes: { self.routes() }, defaults: { try self.defaultsOverride?(self.time) ?? self.defaults },
            idle: { self.idleOverride?($0) ?? true }, prepare: { _ in self.paired },
            ready: { _ in self.readyOverride?() ?? self.paired },
            start: {
                self.requests += 1
                return self.submission
            },
            state: { self.time >= self.callbackAt ? self.callback : .waiting },
            connected: {
                self.connectedOverride?(self.time) ?? (self.time >= self.callbackAt && self.callback == .success)
            })
        return try ConnectBDiagnostic.run(
            selection: selection, deadline: deadline,
            cancelled: { self.time >= self.cancelledAt },
            event: {
                try self.eventOverride?($0, $1)
                self.events.append("\($0):\($1)")
            }, environment: environment)
    }

    private func pump(_ duration: TimeInterval) {
        let next = time + (pumpOverride?(duration) ?? duration)
        time = pumpTargets.first(where: { $0 > time && $0 < next }) ?? next
    }
}

public struct ConnectBRehearsal: Encodable {
    public let synthetic: Bool
    public let matchedExpectation: Bool
    public let scenario: String
    public let requests: Int
    public let events: [String]
    public let outcome: RunOutcome
    public let reason: String
    let observation: ConnectBSummary?

    public static func run(defaultSwitch: Bool = false) throws -> Self {
        let fixture = ConnectBFixture()
        if defaultSwitch {
            fixture.callbackAt = 0.593
            fixture.inputAt = 0.9
            fixture.outputAt = 1.2
            fixture.defaults = AudioDefaults(input: 2, output: 3, systemOutput: 6)
            fixture.pumpTargets = [0.593, 0.723, 0.9, 1.0, 1.1, 1.2]
            fixture.defaultsOverride = { time in
                if time < 0.723 { return AudioDefaults(input: 2, output: 3, systemOutput: 6) }
                if time >= 1.0 && time < 1.1 { return AudioDefaults(input: 4, output: 5, systemOutput: 6) }
                return AudioDefaults(input: 4, output: 5, systemOutput: 5)
            }
        }
        let result = try fixture.run()
        let summary = result.observation
        let matched: Bool
        if defaultSwitch {
            matched =
                result.outcome == .failed && result.reason == .defaultsChanged && fixture.requests == 1
                && summary?.inputChanged == true && summary?.outputChanged == true
                && summary?.systemOutputChanged == true && summary?.routesStable == true
                && summary?.defaultsStable == true
        } else {
            matched = result.outcome == .passed && fixture.requests == 1
        }
        return Self(
            synthetic: true, matchedExpectation: matched,
            scenario: defaultSwitch ? "connect-b-default-switch" : "connect-b", requests: fixture.requests,
            events: fixture.events, outcome: result.outcome, reason: result.reason.rawValue, observation: summary)
    }
}
