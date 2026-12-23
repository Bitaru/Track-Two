import ConversationCore
import Foundation
import Testing

@testable import LabControl

private struct SilentSimulationCase {
    let suffix: String
    let finding: SilentPlayback.Finding?
    let issue: SilentIssue?
    let stage: SilentPlayback.Stage
}

@Test func silentSimulationExercisesBothOrdersAndFaults() throws {
    for (name, order) in [("silent-ab", StagedOrder.ab), ("silent-ba", .ba)] {
        let cases: [SilentSimulationCase] = [
            .init(suffix: "", finding: .sustained, issue: nil, stage: .recovery),
            .init(suffix: "-drop", finding: .lostB, issue: nil, stage: .both),
            .init(suffix: "-gap", finding: .missingAFrames, issue: nil, stage: .first),
            .init(suffix: "-stall", finding: .stalledAOutput, issue: nil, stage: .both),
            .init(suffix: "-format", finding: nil, issue: .format, stage: .both),
            .init(suffix: "-disconnect", finding: nil, issue: .route, stage: .both),
            .init(suffix: "-startup", finding: nil, issue: .output, stage: .both),
            .init(suffix: "-recovery", finding: .sustained, issue: .cleanup, stage: .recovery)
        ]
        for testCase in cases {
            let suffix = testCase.suffix
            let simulation = try SilentSimulation.run(scenario: name + suffix)
            let report = simulation.report
            #expect(simulation.synthetic && simulation.matchedExpectation)
            #expect(report.synthetic && report.order == order && report.outcome != .passed)
            #expect(report.finding == testCase.finding && report.issue == testCase.issue)
            #expect(report.stage == testCase.stage)
            #expect(report.recovered == (suffix != "-recovery"))
            let baseline = report.windows.filter { $0.stage == .baseline }
            #expect(baseline.reduce(0) { $0 + $1.seconds } >= 10)
            #expect(
                baseline.allSatisfy {
                    $0.aInput.frames > 0 && $0.aInput.nonzeroSamples > 0
                        && ($0.bInput?.frames ?? 0) > 0 && ($0.bInput?.nonzeroSamples ?? 0) > 0
                        && $0.aOutput == nil && $0.bOutput == nil
                })
            let last = try #require(report.windows.last)
            switch suffix {
            case "-drop":
                let peer = try #require(last.bInput)
                #expect(last.stage == .both && peer.frames > 0 && peer.nonzeroSamples == 0 && peer.rms == 0)
                #expect(last.aInput.frames > 0 && last.aInput.nonzeroSamples > 0)
            case "-gap":
                #expect(last.stage == .first && last.aInput.frames == 0)
                #expect((last.bInput?.nonzeroSamples ?? 0) > 0)
            case "-stall":
                #expect(last.stage == .both && last.aOutput?.frames == 0 && last.aOutput?.callbacks == 0)
                #expect((last.bOutput?.frames ?? 0) > 0 && (last.bOutput?.callbacks ?? 0) > 0)
                #expect(last.aInput.nonzeroSamples > 0 && (last.bInput?.nonzeroSamples ?? 0) > 0)
            default:
                break
            }
        }
    }
}

@Test func silentSimulationReportsFreshProgressAndDeterministicWindows() throws {
    for name in ["silent-ab", "silent-ba"] {
        let first = try SilentSimulation.run(scenario: name)
        let second = try SilentSimulation.run(scenario: name)
        let report = first.report
        #expect(first.matchedExpectation && second.matchedExpectation)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(first) == encoder.encode(second))
        #expect(report.transitions.map(\.stage) == [.anchor, .baseline, .first, .both, .second, .recovery])
        for transition in report.transitions {
            #expect(transition.routes.aInput.rate == 24_000 && transition.routes.aInput.channels == 1)
            #expect(transition.routes.bInput.rate == 16_000 && transition.routes.bInput.channels == 1)
            #expect(transition.routes.aOutput.rate == 48_000 && transition.routes.bOutput.rate == 48_000)
        }
        for window in report.windows {
            #expect(window.seconds == 0.25)
            #expect(window.aInput.frames > 0 && window.aInput.nonzeroSamples > 0)
            if window.stage != .anchor {
                #expect((window.bInput?.frames ?? 0) > 0 && (window.bInput?.nonzeroSamples ?? 0) > 0)
            }
            let wantsA =
                window.stage == .both
                || (window.stage == .first && report.order == StagedOrder.ab)
                || (window.stage == .second && report.order == StagedOrder.ba)
            let wantsB =
                window.stage == .both
                || (window.stage == .first && report.order == StagedOrder.ba)
                || (window.stage == .second && report.order == StagedOrder.ab)
            #expect((window.aOutput != nil) == wantsA && (window.bOutput != nil) == wantsB)
            if let output = window.aOutput { #expect(output.callbacks > 0 && output.frames > 0) }
            if let output = window.bOutput { #expect(output.callbacks > 0 && output.frames > 0) }
        }
        let durations: [(SilentPlayback.Stage, Double)] = [
            (.first, 3), (.both, 10), (.second, 3), (.recovery, 3)
        ]
        for (stage, duration) in durations {
            #expect(report.windows.filter { $0.stage == stage }.reduce(0) { $0 + $1.seconds } == duration)
        }
    }
}

@Test func silentSimulationRejectsUnknownNames() {
    for name in ["silent", "silent-ab-", "silent-ab-drop-extra", "silent-ab-unknown", "silent-AB", "staged-ab"] {
        #expect(throws: AudioSimulation.Problem.self) { try SilentSimulation.run(scenario: name) }
    }
}
