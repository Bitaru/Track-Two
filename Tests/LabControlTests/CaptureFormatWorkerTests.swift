import Foundation
import Testing

@testable import LabControl

private func formatWorkerPreflight(_ issue: CaptureFormatIssue?, bridge: Bool = false) -> OutputPreflight {
    let counts = InputFailure.Counts(sampleBuffers: 6, frames: 2_880, nonzeroSamples: 0)
    return OutputPreflight(
        synthetic: false, starts: [], issue: .format, recovered: true, inputStages: [],
        localStopSucceeded: bridge ? nil : true,
        inputFailure: .init(stage: .inputB, role: .bInput, reason: .formatChanged,
                            aInput: nil, bInput: counts, formatIssue: issue))
}

private func formatWorkerReport(
    store: RunStore, result: RunResult, failure: InputFailure, section: String, preflight: String
) throws {
    let detail = failure.diagnostic
    #expect(result.limitations.contains { $0.contains(detail) })
    let events = try String(contentsOf: store.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
    #expect(events.contains(detail))
    for format in ["json", "markdown"] {
        let report = try ReportRenderer.render(directory: store.directory, format: format)
        let replay = try ReportRenderer.render(directory: store.directory, format: format)
        #expect(report.exitCode == 0 && report.data == replay.data)
        let text = try #require(String(data: report.data, encoding: .utf8))
        #expect(text.contains(detail))
        for secret in [store.request.token, "11-22-33-44-55-66", "AA-BB-CC-DD-EE-FF"] {
            #expect(!text.contains(secret) && !events.contains(secret) && !detail.contains(secret))
        }
        if format == "json" {
            let root = try #require(JSONSerialization.jsonObject(with: report.data) as? [String: Any])
            let evidence = try #require(root[section] as? [String: Any])
            let measurement = try #require(evidence["measurement"] as? [String: Any])
            let saved = try #require(measurement[preflight] as? [String: Any])
            let input = try #require(saved["inputFailure"] as? [String: Any])
            #expect(input["formatIssue"] as? String == failure.formatIssue?.rawValue)
            #expect(input["role"] as? String == "bInput")
            let counts = try #require(input["bInput"] as? [String: Any])
            #expect(counts["sampleBuffers"] as? Int == 6 && counts["frames"] as? Int == 2_880)
            #expect(counts["nonzeroSamples"] as? Int == 0 && input["aInput"] == nil)
        }
    }
}

@Test func t40FormatWorkerRecoveryAndBridgeReplayTypedFailures() throws {
    let cases: [(CaptureFormatIssue, String)] = [
        (.changed, "changed its input format"),
        (.malformedBuffer, "provided malformed audio data"),
        (.missingDescription, "provided no audio format description"),
        (.bufferSizing, "could not determine the audio buffer size"),
        (.bufferRead, "could not read the audio buffer")
    ]
    for bridge in [false, true] {
        for (issue, description) in cases {
            let store = try bridge ? voiceWorkerStore() : physicalWorkerStore(.sleepWake)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            let preflight = formatWorkerPreflight(issue, bridge: bridge)
            var recovery = RecoveryMeasurement(scenario: .sleepWake, synthetic: false)
            recovery.finding = .preflightFailed
            recovery.first = preflight
            let voice = VoiceMeasurement(
                preflight: nil, phases: [], rounds: [], issue: .preflight, outputPreflight: preflight)
            var releases = 0
            let code = try Worker.execute(
                store: store, now: Date.init, sleep: { _ in }, acquire: { { releases += 1 } }, collect: { Data() },
                collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
                captureInventory: voiceWorkerDevices, collectVoice: { _, _, _, _, _ in voice },
                collectRecovery: { _, _, _, _ in recovery })
            #expect(code == RunOutcome.failed.exitCode && releases == 1)
            let result = try store.readResult()
            let saved: OutputPreflight?
            if bridge {
                saved = try VoiceEvidence.read(store: store, result: result)?.measurement.outputPreflight
            } else {
                let readEvidence = try RecoveryEvidence.read(store: store, result: result)
                let evidence = try #require(readEvidence)
                #expect(!evidence.measurement.armed && evidence.measurement.second == nil)
                saved = evidence.measurement.first
            }
            let failure = try #require(saved?.inputFailure)
            #expect(failure.formatIssue == issue && failure.diagnostic.contains(description))
            #expect(failure.diagnostic.contains("Microphone B"))
            #expect(failure.diagnostic.contains("6 buffers, 2880 frames, 0 nonzero samples"))
            #expect(saved?.localStopSucceeded == (bridge ? nil : true) && saved?.recovered == true)
            #expect(result.gates.values.allSatisfy { $0.status == .notTested })
            try formatWorkerReport(store: store, result: result, failure: failure,
                                   section: bridge ? "voice" : "recovery",
                                   preflight: bridge ? "outputPreflight" : "first")
        }
    }
}

@Test func t40FormatWorkerLegacyFailureEncodingRemainsUnchanged() throws {
    let failure = try #require(formatWorkerPreflight(nil).inputFailure)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let encoded = try encoder.encode(failure)
    let expected = """
        {"bInput":{"frames":2880,"nonzeroSamples":0,"sampleBuffers":6},\
        "reason":"formatChanged","role":"bInput","stage":"inputB"}
        """
    #expect(encoded == Data(expected.utf8))
    #expect(try JSONDecoder().decode(InputFailure.self, from: encoded) == failure)
    #expect(failure.diagnostic.contains("had an unsupported or changed input format"))
}
