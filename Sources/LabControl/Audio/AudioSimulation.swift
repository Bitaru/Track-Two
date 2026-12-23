import Foundation

public struct SimulationDiagnostics: Codable, Sendable {
    public let firstBuffers: UInt64
    public let secondBuffers: UInt64
    public let firstFrames: UInt64
    public let secondFrames: UInt64
    public let firstNonzeroSamples: UInt64
    public let secondNonzeroSamples: UInt64
    public let droppedBlocks: UInt64
    public let underflows: UInt64
    public let staleBlocks: UInt64
    public let reconnects: UInt64
    public let outageCallbacks: UInt64
    public let outageSeconds: Double
    public let resumedFrames: UInt64
    public let callbackGaps: UInt64
    public let formatChanges: UInt64
    public let disconnects: UInt64
    public let startupFailures: UInt64
    public let soloBlocks: UInt64
    public let overlapBlocks: UInt64
    public let leakBlocks: UInt64
    public let leakLevel: Double
}

public struct SimulationReport: Codable, Sendable {
    public let scenario: String
    public let synthetic: Bool
    public let matchedExpectation: Bool
    public let diagnostics: SimulationDiagnostics
    public let report: DualCaptureReport
}

public enum AudioSimulation {
    public enum Problem: Error {
        case invalidScenario
        case invalidDuration
        case invalidLeakLevel
    }

    public static func run(scenario: String, duration: Double) throws -> SimulationReport {
        try run(scenario: scenario, duration: duration, leakLevel: 0.04)
    }

    // Leak is the fraction of the other simulated speaker's signal, from zero to one.
    public static func run(scenario: String, duration: Double, leakLevel: Double) throws -> SimulationReport {
        let scenarios: Set<String> = ["normal", "silent-microphone", "clock-drift", "callback-gap",
            "format-change", "disconnect", "reconnect", "startup-failure", "conversation",
            "buffer-overflow", "starvation"]
        guard scenarios.contains(scenario) else { throw Problem.invalidScenario }
        guard duration.isFinite, (1...1800).contains(duration) else { throw Problem.invalidDuration }
        guard leakLevel.isFinite, (0...1).contains(leakLevel) else { throw Problem.invalidLeakLevel }
        let adapter = SimulatedAdapter(scenario: scenario, leakLevel: Float(leakLevel))
        let report = try DualCapture.run(firstUID: SimulatedAdapter.firstUID, secondUID: SimulatedAdapter.secondUID,
            duration: duration, adapter: adapter, onEvent: { _, _ in }, cancelled: { false })
        let first = adapter.sessions.filter { $0.uid == SimulatedAdapter.firstUID }
        let second = adapter.sessions.filter { $0.uid == SimulatedAdapter.secondUID }
        func sum(_ sessions: [SimulatedSession], _ value: (SimulatedSession) -> UInt64) -> UInt64 {
            sessions.reduce(0) { $0 + value($1) }
        }
        let firstReports = first.map { $0.report(uid: $0.uid, elapsed: 0) }
        let secondReports = second.map { $0.report(uid: $0.uid, elapsed: 0) }
        let diagnostics = SimulationDiagnostics(
            firstBuffers: firstReports.reduce(0) { $0 + $1.sampleBuffers },
            secondBuffers: secondReports.reduce(0) { $0 + $1.sampleBuffers },
            firstFrames: firstReports.reduce(0) { $0 + $1.frames },
            secondFrames: secondReports.reduce(0) { $0 + $1.frames },
            firstNonzeroSamples: firstReports.reduce(0) { $0 + $1.nonzeroSamples },
            secondNonzeroSamples: secondReports.reduce(0) { $0 + $1.nonzeroSamples },
            droppedBlocks: sum(second) { $0.droppedBlocks }, underflows: sum(second) { $0.underflows },
            staleBlocks: sum(second) { $0.staleBlocks }, reconnects: sum(second) { $0.reconnects },
            outageCallbacks: sum(second) { $0.outageCallbacks },
            outageSeconds: second.reduce(0) { $0 + $1.outageSeconds },
            resumedFrames: sum(second) { $0.resumedFrames },
            callbackGaps: sum(second) { $0.callbackGaps }, formatChanges: sum(second) { $0.formatChanges },
            disconnects: sum(second) { $0.disconnects }, startupFailures: sum(second) { $0.startupFailures },
            soloBlocks: sum(adapter.sessions) { $0.soloBlocks },
            overlapBlocks: sum(adapter.sessions) { $0.overlapBlocks },
            leakBlocks: sum(adapter.sessions) { $0.leakBlocks }, leakLevel: leakLevel)
        let failed = ["callback-gap", "format-change", "disconnect", "startup-failure"].contains(scenario)
        let transportMatches = report.synthetic && report.microphoneIndependence == .notTested &&
            report.orders.count == 2 && report.outcome == (failed ? .failed : .pending) &&
            report.orders.allSatisfy { $0.status == (failed ? .fail : .pass) }
        let observed: Bool
        switch scenario {
        case "normal":
            observed = diagnostics.firstNonzeroSamples > 0 && diagnostics.secondNonzeroSamples > 0 &&
                diagnostics.firstFrames == diagnostics.firstBuffers * 480 && diagnostics.secondFrames == diagnostics.secondBuffers * 320 &&
                report.orders.allSatisfy { $0.signal == .pass }
        case "silent-microphone":
            observed = diagnostics.firstNonzeroSamples > 0 && diagnostics.secondFrames > 0 && diagnostics.secondNonzeroSamples == 0 &&
                report.orders.allSatisfy { $0.signal == .inconclusive }
        case "clock-drift":
            observed = diagnostics.secondBuffers > diagnostics.firstBuffers && diagnostics.firstFrames > 0 && diagnostics.secondFrames > 0
        case "callback-gap": observed = diagnostics.callbackGaps > 0
        case "format-change": observed = diagnostics.formatChanges == 2
        case "disconnect": observed = diagnostics.disconnects == 2
        case "startup-failure": observed = diagnostics.startupFailures == 2
        case "reconnect":
            observed = diagnostics.reconnects == 2 && diagnostics.staleBlocks == 2 &&
                diagnostics.outageCallbacks > 0 && diagnostics.outageSeconds > 0 && diagnostics.resumedFrames > 0
        case "conversation":
            observed = diagnostics.soloBlocks > 0 && diagnostics.overlapBlocks > 0 && diagnostics.leakBlocks > 0 &&
                diagnostics.firstNonzeroSamples > 0 && diagnostics.secondNonzeroSamples > 0 &&
                report.orders.allSatisfy { $0.signal == .pass }
        case "buffer-overflow": observed = diagnostics.droppedBlocks > 0 && diagnostics.secondFrames > 0
        case "starvation": observed = diagnostics.underflows > 0 && diagnostics.secondFrames > 0
        default: observed = false
        }
        return SimulationReport(scenario: scenario, synthetic: true,
                                matchedExpectation: transportMatches && observed, diagnostics: diagnostics, report: report)
    }
}
