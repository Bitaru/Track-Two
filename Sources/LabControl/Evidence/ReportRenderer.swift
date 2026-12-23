import ConversationCore
import Foundation

private func outputInputStageMarkdown(_ preflight: OutputPreflight, mode: OutputMode) -> [String] {
    var lines: [String] = []
    for (index, stage) in (preflight.inputStages ?? []).enumerated() {
        var detail =
            "- Input stage \(index + 1): \(stage.seconds) seconds; "
            + "B microphone \(stage.bFrames) frames, \(stage.bNonzeroSamples) nonzero samples"
        if let frames = stage.aFrames, let nonzero = stage.aNonzeroSamples {
            detail += "; A microphone \(frames) frames, \(nonzero) nonzero samples"
        }
        detail += "; B output \(stage.outputFrames) frames, \(stage.outputCallbacks) callbacks."
        lines.append(detail)
        if mode.startsALast && index == 2 {
            let start = preflight.starts[1]
            lines.append(
                "  - Simultaneous four-path stage; A output \(start.frames) frames, "
                    + "\(start.callbacks) callbacks; B output \(stage.outputFrames) frames, "
                    + "\(stage.outputCallbacks) callbacks.")
        }
    }
    return lines
}

private func outputScheduleNote(_ measurement: VoiceMeasurement) -> [String] {
    guard
        measurement.phases.contains(where: {
            $0.timingAToB?.outputSchedule != nil || $0.timingBToA?.outputSchedule != nil
        })
    else { return [] }
    return [
        "Output schedule values retain signed times. A negative commit-to-buffer-start or "
            + "commit-to-frame value means the output timeline timestamp precedes the app's decision, "
            + "not that a playback deadline was missed. Frame offset is measured from the buffer start."
    ]
}

/// Renders completed, internally consistent retained run artifacts.
public enum ReportRenderer {
    private struct NamedGate: Encodable {
        let name: String
        let status: GateStatus
        let reason: String
        let kind: EvidenceKind
        let reference: String?

        init(_ name: String, _ gate: GateEvidence, secrets: [String]) {
            func redact(_ value: String) -> String {
                secrets.reduce(value) { $0.replacingOccurrences(of: $1, with: "[redacted]") }
            }
            self.name = name
            status = gate.status
            reason = redact(gate.reason)
            kind = gate.kind
            reference = gate.reference.map(redact)
        }
    }

    private struct Stage: Encodable {
        let name: String
        let status: GateStatus
        let reason: String
        let overlapSeconds: Double
    }

    private struct Probe: Encodable {
        let provenance: String
        let stages: [Stage]
        let findings: [NamedGate]
        let missingHardware: [String]
        let firstFailingTransition: String?
    }

    private struct DualOrder: Encodable {
        let order: String
        let status: GateStatus
        let overlapSeconds: Double
        let signal: GateStatus
        let reason: String
        let firstBackend: String?
        let secondBackend: String?
        let windowCount: Int
        let windowStartSeconds: Double?
        let windowEndSeconds: Double?
    }

    private struct DualEvidence: Encodable {
        let provenance: String
        let microphoneIndependence: GateStatus
        let orders: [DualOrder]
    }

    private struct TransitionWindowEvidence: Encodable {
        let startSeconds: Double
        let endSeconds: Double
        let firstFrames: UInt64?
        let firstNonzeroSamples: UInt64?
        let secondFrames: UInt64
        let secondNonzeroSamples: UInt64
    }

    private struct TransitionStageEvidence: Encodable {
        let name: String
        let windowCount: Int
        let startSeconds: Double?
        let endSeconds: Double?
        let secondFrames: UInt64
        let secondNonzeroSamples: UInt64
        let windows: [TransitionWindowEvidence]
    }

    private struct TransitionEvidence: Encodable {
        let provenance: String
        let microphoneIndependence: GateStatus
        let finding: String
        let firstStartSeconds: Double?
        let firstStopSeconds: Double?
        let firstStartDurationSeconds: Double?
        let firstStopDurationSeconds: Double?
        let stages: [TransitionStageEvidence]
    }

    private struct AggregateEvidence: Encodable {
        let provenance: String
        let outcome: RunOutcome
        let finding: String
        let microphoneIndependence: GateStatus
        let cleanupVerified: Bool
        let windowCount: Int
        let firstFrames: UInt64
        let firstNonzeroSamples: UInt64
        let secondFrames: UInt64
        let secondNonzeroSamples: UInt64
    }

    private struct ReportRequest: Encodable {
        let resumedFrom: VoiceResume
    }

    private struct Report: Encodable {
        let runID: String
        let command: String
        let outcome: RunOutcome
        let gates: [NamedGate]
        let limitations: [String]
        let inputProbe: Probe?
        let dualCapture: DualEvidence?
        let transition: TransitionEvidence?
        let aggregate: AggregateEvidence?
        let handoff: HandoffEvidence?
        let staged: StagedEvidence?
        let silent: SilentEvidence?
        let voice: VoiceEvidence?
        let outputControl: OutputEvidence?
        let recovery: RecoveryEvidence?
        let request: ReportRequest?
        let nextAction: String?
    }

    private static func validate(_ order: DualCaptureOrder, first: String, second: String) throws {
        if order.status == .notTested {
            guard order.windows.isEmpty, order.overlapSeconds == 0, order.first == nil, order.second == nil,
                order.signal == .inconclusive, RouteIsolation.Blocked(rawValue: order.reason) != nil
            else {
                throw RunContractError.invalidIdentity
            }
            return
        }
        guard order.overlapSeconds.isFinite, order.overlapSeconds >= 0,
            order.status == .pass || order.status == .fail,
            order.signal == .pass || order.signal == .inconclusive
        else {
            throw RunContractError.invalidIdentity
        }
        for (capture, uid) in [(order.first, first), (order.second, second)] {
            if let capture {
                guard capture.requestedUID == uid, capture.resolvedUniqueID == uid else {
                    throw RunContractError.invalidIdentity
                }
            } else if order.status == .pass {
                throw RunContractError.invalidIdentity
            }
        }
        var previousEnd = 0.0
        for window in order.windows {
            guard window.first.uid == first, window.second.uid == second,
                window.startSeconds.isFinite, window.endSeconds.isFinite,
                window.startSeconds >= previousEnd, window.endSeconds > window.startSeconds
            else {
                throw RunContractError.invalidIdentity
            }
            previousEnd = window.endSeconds
        }
    }

    private static func dualEvidence(
        directory: URL, request: RunRequest, result: RunResult,
        selection: Selection?, redact: (String) -> String
    ) throws -> DualEvidence? {
        let url = directory.appendingPathComponent("dual-capture.json")
        guard request.command == "capture-control-both", FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        guard let selection, selection.schemaVersion == 1 else { throw RunContractError.invalidIdentity }
        let first = selection.participantA.inputUID
        let second = selection.participantB.inputUID
        guard !first.isEmpty, !second.isEmpty, first != second else { throw RunContractError.invalidIdentity }
        let evidence = try JSONDecoder().decode(DualCaptureReport.self, from: Data(contentsOf: url))
        guard !evidence.synthetic, evidence.outcome == result.outcome,
            evidence.microphoneIndependence == .notTested,
            evidence.orders.map(\.order) == ["A->B", "B->A"],
            evidence.orders[0].status != .notTested || evidence.orders[1].status == .notTested
        else {
            throw RunContractError.invalidIdentity
        }
        for order in evidence.orders { try validate(order, first: first, second: second) }
        let expected: RunOutcome =
            evidence.orders.contains { $0.status == .fail }
            ? .failed : (evidence.orders.allSatisfy { $0.signal == .pass } ? .passed : .pending)
        guard evidence.outcome == expected else { throw RunContractError.invalidIdentity }
        return DualEvidence(
            provenance: "dual-capture.json is not independently bound to the run identity",
            microphoneIndependence: evidence.microphoneIndependence,
            orders: evidence.orders.map {
                DualOrder(
                    order: $0.order, status: $0.status, overlapSeconds: $0.overlapSeconds,
                    signal: $0.signal, reason: redact($0.reason),
                    firstBackend: $0.first.map { redact($0.backend) },
                    secondBackend: $0.second.map { redact($0.backend) },
                    windowCount: $0.windows.count, windowStartSeconds: $0.windows.first?.startSeconds,
                    windowEndSeconds: $0.windows.last?.endSeconds)
            })
    }

    private static func transitionEvidence(
        directory: URL, request: RunRequest, result: RunResult,
        selection: Selection?
    ) throws -> TransitionEvidence? {
        let url = directory.appendingPathComponent("transition.json")
        guard request.command == "capture-control-transition",
            FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        guard let selection, selection.schemaVersion == 1 else { throw RunContractError.invalidIdentity }
        let first = selection.participantA.inputUID
        let second = selection.participantB.inputUID
        guard !first.isEmpty, !second.isEmpty, first != second else { throw RunContractError.invalidIdentity }
        let evidence = try JSONDecoder().decode(TransitionReport.self, from: Data(contentsOf: url))
        let names = ["before", "together", "after"]
        guard !evidence.synthetic, evidence.outcome == result.outcome,
            evidence.firstUID == first, evidence.secondUID == second,
            evidence.microphoneIndependence == .notTested,
            [
                "persistent", "recovered", "not-recovered", "silent-baseline",
                "transport-failure", "silent-peer", "intermittent"
            ].contains(evidence.finding),
            evidence.stages.count <= names.count,
            evidence.stages.map(\.name) == Array(names.prefix(evidence.stages.count))
        else {
            throw RunContractError.invalidIdentity
        }
        let expected: RunOutcome =
            evidence.finding == "transport-failure" ? .failed : (evidence.finding == "persistent" ? .passed : .pending)
        guard evidence.outcome == expected,
            ["transport-failure", "silent-baseline"].contains(evidence.finding) || evidence.stages.count == 3,
            [
                evidence.firstStartSeconds, evidence.firstStopSeconds,
                evidence.firstStartDurationSeconds, evidence.firstStopDurationSeconds
            ]
            .allSatisfy({ $0.map { $0.isFinite && $0 >= 0 } ?? true })
        else {
            throw RunContractError.invalidIdentity
        }
        var stages: [TransitionStageEvidence] = []
        for stage in evidence.stages {
            var previousEnd = 0.0
            var frames: UInt64 = 0
            var nonzero: UInt64 = 0
            var windows: [TransitionWindowEvidence] = []
            for window in stage.windows {
                guard window.startSeconds.isFinite, window.endSeconds.isFinite,
                    window.startSeconds >= previousEnd, window.endSeconds > window.startSeconds,
                    window.second.uid == second,
                    stage.name == "together"
                        ? (window.first.map { $0.uid == first } ?? true) : (window.first.map { _ in false } ?? true)
                else {
                    throw RunContractError.invalidIdentity
                }
                let (nextFrames, framesOverflow) = frames.addingReportingOverflow(window.second.frames)
                let (nextNonzero, nonzeroOverflow) = nonzero.addingReportingOverflow(window.second.nonzeroSamples)
                guard !framesOverflow, !nonzeroOverflow else { throw RunContractError.invalidIdentity }
                frames = nextFrames
                nonzero = nextNonzero
                previousEnd = window.endSeconds
                windows.append(
                    TransitionWindowEvidence(
                        startSeconds: window.startSeconds,
                        endSeconds: window.endSeconds, firstFrames: window.first?.frames,
                        firstNonzeroSamples: window.first?.nonzeroSamples, secondFrames: window.second.frames,
                        secondNonzeroSamples: window.second.nonzeroSamples))
            }
            stages.append(
                TransitionStageEvidence(
                    name: stage.name, windowCount: stage.windows.count,
                    startSeconds: stage.windows.first?.startSeconds, endSeconds: stage.windows.last?.endSeconds,
                    secondFrames: frames, secondNonzeroSamples: nonzero, windows: windows))
        }
        return TransitionEvidence(
            provenance: "transition.json is not independently bound to the run identity",
            microphoneIndependence: .notTested, finding: evidence.finding,
            firstStartSeconds: evidence.firstStartSeconds,
            firstStopSeconds: evidence.firstStopSeconds,
            firstStartDurationSeconds: evidence.firstStartDurationSeconds,
            firstStopDurationSeconds: evidence.firstStopDurationSeconds, stages: stages)
    }

    private static func aggregateEvidence(
        directory: URL, request: RunRequest, result: RunResult,
        selection: Selection?
    ) throws -> AggregateEvidence? {
        let url = directory.appendingPathComponent("aggregate.json")
        guard request.command == "capture-control-aggregate",
            FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        guard let selection, selection.schemaVersion == 1 else { throw RunContractError.invalidIdentity }
        let first = selection.participantA.inputUID
        let second = selection.participantB.inputUID
        let evidence = try JSONDecoder().decode(AggregateReport.self, from: Data(contentsOf: url))
        guard !first.isEmpty, !second.isEmpty, first != second, !evidence.synthetic,
            evidence.firstUID == first, evidence.secondUID == second,
            evidence.microphoneIndependence == .notTested, evidence.outcome == result.outcome,
            [
                "both-active", "silent-both", "silent-a", "silent-b", "intermittent",
                "capture-failed", "cleanup-failed"
            ].contains(evidence.finding)
        else {
            throw RunContractError.invalidIdentity
        }
        let expected: RunOutcome =
            ["capture-failed", "cleanup-failed"].contains(evidence.finding)
            ? .failed : (evidence.finding == "both-active" ? .passed : .pending)
        guard evidence.outcome == expected,
            evidence.cleanupVerified == (evidence.finding != "cleanup-failed")
        else {
            throw RunContractError.invalidIdentity
        }
        var previousEnd = 0.0
        var totals: [UInt64] = [0, 0, 0, 0]
        for window in evidence.windows {
            guard window.first.uid == first, window.second.uid == second,
                window.startSeconds.isFinite, window.endSeconds.isFinite,
                window.startSeconds >= previousEnd, window.endSeconds > window.startSeconds
            else {
                throw RunContractError.invalidIdentity
            }
            for (index, value) in [
                window.first.frames, window.first.nonzeroSamples,
                window.second.frames, window.second.nonzeroSamples
            ].enumerated() {
                let (sum, overflow) = totals[index].addingReportingOverflow(value)
                guard !overflow else { throw RunContractError.invalidIdentity }
                totals[index] = sum
            }
            previousEnd = window.endSeconds
        }
        return AggregateEvidence(
            provenance: "aggregate.json is not independently bound to the run identity",
            outcome: evidence.outcome, finding: evidence.finding, microphoneIndependence: .notTested,
            cleanupVerified: evidence.cleanupVerified, windowCount: evidence.windows.count,
            firstFrames: totals[0], firstNonzeroSamples: totals[1],
            secondFrames: totals[2], secondNonzeroSamples: totals[3])
    }

}

extension ReportRenderer {
    private static func report(directory: URL) throws -> Report {
        let decoder = JSONDecoder()
        let requestData = try Data(contentsOf: directory.appendingPathComponent("request.json"))
        let manifestData = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        let request = try decoder.decode(RunRequest.self, from: requestData)
        let manifest = try decoder.decode(RunManifest.self, from: manifestData)
        let store = try RunStore.open(
            directory: directory, runID: request.runID, token: request.token,
            requestHash: manifest.requestHash, configHash: manifest.configHash,
            buildHash: manifest.buildHash, forReport: true)
        let result = try store.readResult()
        var secrets = [request.token]
        var selection: Selection?
        if let data = request.selectionJSON {
            selection = try? decoder.decode(Selection.self, from: data)
            if let selection {
                secrets += [
                    selection.participantA.inputUID, selection.participantA.outputUID,
                    selection.participantB.inputUID, selection.participantB.outputUID
                ].filter { !$0.isEmpty }
            }
        }
        func redacted(_ value: String) -> String {
            secrets.reduce(value) { $0.replacingOccurrences(of: $1, with: "[redacted]") }
        }
        let dual = try dualEvidence(
            directory: directory, request: request, result: result,
            selection: selection, redact: redacted)
        let transition = try transitionEvidence(
            directory: directory, request: request, result: result,
            selection: selection)
        let aggregate = try aggregateEvidence(
            directory: directory, request: request, result: result,
            selection: selection)
        let handoff: HandoffEvidence?
        let handoffURL = directory.appendingPathComponent("handoff.json")
        if request.command == "capture-control-handoff", FileManager.default.fileExists(atPath: handoffURL.path) {
            let evidence = try decoder.decode(HandoffEvidence.self, from: Data(contentsOf: handoffURL))
            try evidence.validate(store: store, result: result)
            handoff = evidence
        } else {
            if request.command == "capture-control-handoff", result.outcome == .passed {
                throw RunContractError.incompleteResult
            }
            handoff = nil
        }
        let probeURL = directory.appendingPathComponent("probe.json")
        let probe: Probe?
        if request.command == "probe", FileManager.default.fileExists(atPath: probeURL.path) {
            let evidence = try decoder.decode(InputProbeReport.self, from: Data(contentsOf: probeURL))
            probe = Probe(
                provenance: "probe.json is not independently bound to the run identity",
                stages: evidence.stages.map {
                    Stage(
                        name: redacted($0.name), status: $0.status, reason: redacted($0.reason),
                        overlapSeconds: $0.overlapSeconds)
                },
                findings: [
                    NamedGate("inputTransport", evidence.inputTransport, secrets: secrets),
                    NamedGate("microphoneIndependence", evidence.microphoneIndependence, secrets: secrets),
                    NamedGate("outputs", evidence.outputs, secrets: secrets)
                ], missingHardware: evidence.missingHardware.map(redacted),
                firstFailingTransition: evidence.firstFailingTransition.map(redacted))
        } else {
            probe = nil
        }
        let voice = try VoiceEvidence.read(store: store, result: result)
        let recovery = try RecoveryEvidence.read(store: store, result: result)
        let limitations = result.limitations.map(redacted)
        return Report(
            runID: redacted(result.runID), command: redacted(request.command), outcome: result.outcome,
            gates: GateName.allCases.map { NamedGate($0.rawValue, result.gates[$0]!, secrets: secrets) },
            limitations: limitations, inputProbe: probe, dualCapture: dual,
            transition: transition, aggregate: aggregate, handoff: handoff,
            staged: try StagedEvidence.read(store: store, result: result),
            silent: try SilentEvidence.read(store: store, result: result),
            voice: voice, outputControl: try OutputEvidence.read(store: store, result: result),
            recovery: recovery, request: request.resumedFrom.map { ReportRequest(resumedFrom: $0) },
            nextAction: result.outcome == .pending
                ? (recovery?.measurement.detail ?? pendingAction(limitations, voice: voice)) : nil)
    }

    private static func pendingAction(_ limitations: [String], voice: VoiceEvidence?) -> String {
        if voice?.measurement.issue == .responseTimeout {
            return "Start a new run and answer each prompt before it times out."
        }
        for limitation in limitations {
            if limitation.contains("Readiness timed out.") {
                return "Start a new run and confirm readiness before it times out."
            }
            if limitation == "The output trial was not approved." {
                return "Start a new run and approve the output trial when ready."
            }
            let prefixes = ["Run authorize ", "Allow ", "Ask your administrator ", "Check microphone ", "Connect "]
            if prefixes.contains(where: { limitation.hasPrefix($0) }) { return limitation }
        }
        return "Review the limitations and start a new run when ready."
    }

    private static func encode(_ report: Report) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(report)
    }

    /// Returns a deterministic JSON report without the run token.
    public static func json(directory: URL) throws -> Data {
        try encode(report(directory: directory))
    }

    /// Renders one validated report and returns its report command exit code.
    public static func render(directory: URL, format: String) throws -> (data: Data, exitCode: Int32) {
        guard format == "json" || format == "markdown" else { throw RunContractError.invalidIdentity }
        let value = try report(directory: directory)
        let data = try format == "json" ? encode(value) : Data(markdown(value).utf8)
        return (data, value.outcome == .pending ? 3 : 0)
    }

    private static func dualMarkdown(_ dual: DualEvidence, text: (String) -> String) -> [String] {
        var lines = [
            "", "## Dual capture", "", text(dual.provenance),
            "Microphone independence: \(dual.microphoneIndependence.rawValue)", ""
        ]
        for order in dual.orders {
            var line = "- \(text(order.order)): \(order.status.rawValue); overlap seconds: \(order.overlapSeconds)"
            line += "; signal: \(order.signal.rawValue); windows: \(order.windowCount)"
            if let start = order.windowStartSeconds, let end = order.windowEndSeconds {
                line += " (\(start)–\(end) seconds)"
            }
            if let backend = order.firstBackend { line += "; A backend: \(text(backend))" }
            if let backend = order.secondBackend { line += "; B backend: \(text(backend))" }
            line += "; reason: \(text(order.reason))"
            lines.append(line)
        }
        return lines
    }

    private static func identityMarkdown(_ identity: StagedIdentity, text: (String) -> String) -> [String] {
        var lines = [
            "", "### Cue-level diagnostic", "",
            "Finding: \(identity.finding.rawValue)",
            "These level comparisons do not prove microphone identity or independence.",
            "Scored intervals are relative to the first joint signal.", ""
        ]
        for segment in identity.segments {
            let interval = "\(segment.start)–\(segment.start + segment.duration)"
            lines.append(
                "- \(text(segment.cue)): \(interval) seconds; "
                    + "A RMS: \(segment.firstRMS); B RMS: \(segment.secondRMS)")
        }
        return lines
    }

    private static func orderedMarkdown(_ staged: StagedCapture.Measurement, order: StagedOrder) -> [String] {
        var paired = 0
        var anchorSignal = 0
        var peerSignal = 0
        for window in staged.windows {
            guard let peer = window.second else { continue }
            paired += 1
            if window.first.nonzeroSamples > 0 { anchorSignal += 1 }
            if peer.nonzeroSamples > 0 { peerSignal += 1 }
        }
        return [
            "Order: \(order.rawValue). \(order.anchor) started first and stayed open while \(order.peer) joined.",
            "In paired windows, first means \(order.anchor) and second means \(order.peer).",
            "Paired signal windows for \(order.anchor): \(anchorSignal) of \(paired).",
            "Paired signal windows for \(order.peer): \(peerSignal) of \(paired).",
            "The finding covers signal in this run only. It does not establish microphone identity or playback."
        ]
    }

    private static func silentMarkdown(_ measurement: SilentMeasurement) -> [String] {
        let windows = measurement.windows
        let bothSeconds = windows.reduce(0.0) { $0 + ($1.stage == .both ? $1.seconds : 0) }
        let counts = windows.reduce(into: [0, 0, 0, 0]) { counts, window in
            if window.aInput.nonzeroSamples > 0 { counts[0] += 1 }
            if (window.bInput?.nonzeroSamples ?? 0) > 0 { counts[1] += 1 }
            if (window.aOutput?.frames ?? 0) > 0 { counts[2] += 1 }
            if (window.bOutput?.frames ?? 0) > 0 { counts[3] += 1 }
        }
        var lines = [
            "", "## Silent playback", "",
            "Output order: \(measurement.order.rawValue). Input A starts first in both orders.",
            "Both outputs elapsed: \(bothSeconds) seconds.",
            "Stop stage: \(measurement.stage.rawValue).",
            "Signal windows: A \(counts[0]), B \(counts[1]). "
                + "Output progress windows: A \(counts[2]), B \(counts[3]).",
            "Finding: \(measurement.finding?.rawValue ?? "none"); issue: \(measurement.issue?.rawValue ?? "none").",
            "Idle restored: \(measurement.recovered).",
            "Silence only; output destinations and voices are untested."
        ]
        for transition in measurement.transitions {
            let route = transition.routes
            func format(_ value: SilentRoutes.Format) -> String {
                "\(value.rate) Hz / \(value.channels) channels"
            }
            lines.append(
                "- \(transition.stage.rawValue): input A \(format(route.aInput)), "
                    + "input B \(format(route.bInput)), output A \(format(route.aOutput)), "
                    + "output B \(format(route.bOutput)).")
        }
        return lines
    }

    private static func voiceMarkdown(_ measurement: VoiceMeasurement, command: String) -> [String] {
        if let preflight = measurement.outputPreflight {
            return bridgeMarkdown(measurement, preflight: preflight, acoustic: AcousticProgram(command: command) != nil)
        }
        guard let preflight = measurement.preflight else { return [] }
        var lines = [
            "", "## Voice", "",
            "Output opening order: \(preflight.order.rawValue).",
            "Preflight stop stage: \(preflight.stage.rawValue); finding: \(preflight.finding?.rawValue ?? "none"); "
                + "preflight issue: \(preflight.issue?.rawValue ?? "none").",
            "Preflight stages: \(preflight.transitions.map { $0.stage.rawValue }.joined(separator: ", ")).",
            "Issue: \(measurement.issue?.rawValue ?? "none"); idle restored: \(preflight.recovered).",
            command == "bridge"
                ? "Automatic progress only; this does not prove physical cross-routing or voice quality."
                : "Blind answers cover output identification only; partner speech and voice quality are untested.",
            "No audio samples are stored."
        ]
        for phase in measurement.phases {
            lines.append("- \(phase.direction.rawValue): \(phase.seconds) seconds.")
            for (name, stats) in [("A to B", phase.aToB), ("B to A", phase.bToA)] {
                lines.append(
                    "  - \(name): queue \(stats.queuedFrames)/\(stats.capacityFrames), "
                        + "high water \(stats.highWaterFrames); correction \(stats.correctionPPM) ppm; "
                        + "peak \(stats.peak); underflows \(stats.underflows), overflows \(stats.overflows), "
                        + "dropped \(stats.droppedFrames), discontinuities \(stats.discontinuities); "
                        + "nonzero frames \(stats.nonzeroFrames).")
            }
        }
        for round in measurement.rounds {
            lines.append(
                "- Answer: \(round.answer.rawValue); intended: \(round.direction.rawValue); match: \(round.matches).")
        }
        return lines
    }

    private static func bridgeMarkdown(
        _ measurement: VoiceMeasurement, preflight: OutputPreflight, acoustic: Bool
    ) -> [String] {
        var lines = [
            "", "## Voice", "",
            "Requested startup order: microphone B, output B, microphone A, output A.",
            "Stage durations are measured intervals; individual start timestamps are not recorded.",
            "Preflight issue: \(preflight.issue?.rawValue ?? "none"); "
                + "issue: \(measurement.issue?.rawValue ?? "none"); idle restored: \(preflight.recovered).",
            "Automatic progress only; this does not prove physical cross-routing or voice quality.",
            "Digital peak limit: 0.08; queue limit: about 120 ms; correction limit: ±2000 ppm.",
            "These limits do not establish acoustic volume, delay, comfort or conversation.",
            "No audio samples are stored."
        ]
        if acoustic {
            lines.append("One-person transport checks only; acoustic delay and physical routing are NOT_TESTED.")
        }
        for (index, stage) in (preflight.inputStages ?? []).enumerated() {
            if index == 0 {
                lines.append("- Microphone B: \(stage.routes.bInput.rate) Hz; initial interval not retained.")
            } else if index == 1 {
                lines.append("- Microphone A: \(stage.routes.aInput.rate) Hz; \(stage.seconds) seconds.")
            }
            if index != 1 {
                let start = preflight.starts[index == 0 ? 0 : 1]
                let format = start.destinationA ? start.routes.aOutput : start.routes.bOutput
                lines.append(
                    "- Output \(start.destinationA ? "A" : "B"): \(start.seconds) seconds; "
                        + "\(format.rate) Hz / \(format.channels) channels; "
                        + "\(start.frames) frames, \(start.callbacks) callbacks.")
            }
            lines.append(
                "  - Stage \(index + 1): \(stage.seconds) seconds; B microphone \(stage.bFrames) frames, "
                    + "\(stage.bNonzeroSamples) nonzero; B output \(stage.outputFrames) frames, "
                    + "\(stage.outputCallbacks) callbacks.")
            if let frames = stage.aFrames, let nonzero = stage.aNonzeroSamples {
                lines.append("  - A microphone: \(frames) frames, \(nonzero) nonzero.")
            }
        }
        for phase in measurement.phases {
            lines += bridgePhaseMarkdown(phase)
        }
        if measurement.phases.contains(where: { $0.timingAToB != nil || $0.timingBToA != nil }) {
            lines.append(
                "Timing describes retained software contributions and the audio unit timeline, not sound at the ear. "
                    + "Missing or invalid clock anchors, reversed times and lost records are excluded from "
                    + "affected earlier-interval distributions.")
            lines += outputScheduleNote(measurement)
        }
        return lines
    }

    private static func bridgePhaseMarkdown(_ phase: VoicePhase) -> [String] {
        var lines: [String]
        if let block = phase.acousticBlock, let frames = phase.delayFrames {
            let rate = phase.direction == .bToA ? phase.bToA.outputRate : phase.aToB.outputRate
            let milliseconds = Double(frames) * 1000 / rate
            lines = [
                "- \(block.rawValue), \(phase.direction.rawValue): \(phase.seconds) seconds; "
                    + "delay \(frames) frames (\(milliseconds) ms)."
            ]
        } else {
            lines = ["- \(phase.direction.rawValue): \(phase.seconds) seconds."]
        }
        for (name, stats) in [("A to B", phase.aToB), ("B to A", phase.bToA)] {
            lines.append(
                "  - \(name): \(stats.inputRate) Hz to \(stats.outputRate) Hz; "
                    + "accepted \(stats.acceptedFrames), rendered \(stats.renderedFrames), "
                    + "nonzero \(stats.nonzeroFrames); queue \(stats.queuedFrames)/\(stats.capacityFrames), "
                    + "high water \(stats.highWaterFrames); correction \(stats.correctionPPM) ppm; "
                    + "peak \(stats.peak); underflows \(stats.underflows), overflows \(stats.overflows), "
                    + "dropped \(stats.droppedFrames), discontinuities \(stats.discontinuities).")
        }
        for (name, timing) in [("A to B", phase.timingAToB), ("B to A", phase.timingBToA)] {
            guard let timing else { continue }
            lines.append(
                "  - \(name) timing: tracked \(timing.tracked), matched \(timing.matched), "
                    + "unmatched \(timing.tracked - timing.matched), lost \(timing.lost); "
                    + "\(timing.missingCapture) missing or invalid capture anchors, "
                    + "\(timing.missingUnit) missing or invalid unit anchors; "
                    + "delay \(timing.delayFrames) frames.")
            var distributions: [(String, VoiceTiming.Distribution)] = [
                ("capture to delivery", timing.captureToDelivery),
                ("delivery to enqueue", timing.deliveryToEnqueue),
                ("enqueue to commit", timing.enqueueToCommit),
                ("capture to unit", timing.captureToUnit),
                ("enqueue to unit", timing.enqueueToUnit)
            ]
            if let schedule = timing.outputSchedule {
                distributions += [
                    ("commit to output buffer start (signed)", schedule.commitToBufferStart),
                    ("output buffer start to frame (offset)", schedule.frameOffset),
                    ("commit to output frame (signed, paired)", schedule.commitToFrame)
                ]
            }
            for (label, distribution) in distributions {
                let median = distribution.medianMS.map { String($0) } ?? "unavailable"
                let p95 = distribution.p95MS.map { String($0) } ?? "unavailable"
                lines.append("    - \(label): \(distribution.count) samples; median \(median) ms; p95 \(p95) ms.")
            }
        }
        return lines
    }

    private static func outputMarkdown(_ evidence: OutputEvidence) -> [String] {
        let measurement = evidence.measurement
        var lines = [
            "", "## Output control", "",
            "Mode: \(measurement.mode.rawValue).",
            "Issue: \(measurement.issue?.rawValue ?? "none").",
            "Blind answers cover output identification only, not partner speech or voice quality.",
            "Digital delivery does not establish acoustic volume. No audio samples are stored."
        ]
        if let preflight = measurement.outputPreflight {
            lines.append(
                "Idle restored: \(preflight.recovered); preflight issue: \(preflight.issue?.rawValue ?? "none").")
            lines += outputInputStageMarkdown(preflight, mode: measurement.mode)
            for start in preflight.starts {
                let format = start.destinationA ? start.routes.aOutput : start.routes.bOutput
                let ear = start.destinationA ? "A (left)" : "B (right)"
                lines.append(
                    "- Started \(ear): \(start.seconds) seconds; \(format.rate) Hz / "
                        + "\(format.channels) channels; \(start.frames) frames, \(start.callbacks) callbacks.")
            }
        }
        if let preflight = measurement.microphonePreflight {
            lines.append(
                "Microphone preflight order: \(preflight.order.rawValue); "
                    + "stop stage: \(preflight.stage.rawValue); issue: \(preflight.issue?.rawValue ?? "none"); "
                    + "idle restored: \(preflight.recovered).")
            for transition in preflight.transitions {
                lines.append(
                    "- \(transition.stage.rawValue): output A \(transition.routes.aOutput.rate) Hz; "
                        + "output B \(transition.routes.bOutput.rate) Hz.")
            }
        }
        let trials = evidence.trials
        let references = measurement.mode == .pitchPairs ? min(2, measurement.phases.count) : 0
        for (index, phase) in measurement.phases.enumerated() {
            if index < references {
                let label = phase.toneCue == .referenceLow ? "low" : "high"
                let frequency = phase.toneCue?.left?.rawValue ?? 0
                lines.append(
                    "- Example \(index + 1): \(label), both ears at \(frequency) Hz; \(phase.seconds) seconds.")
                lines += outputStatsMarkdown(phase)
            } else {
                lines += outputTrialMarkdown(phase, trial: trials[index - references], index: index - references)
            }
        }
        if measurement.mode == .pitchPairs {
            let score = trials.filter { $0.matches == true }.count
            lines.append("Pitch score: \(score) / 16; \(measurement.rounds.count) answered.")
            lines.append("Pitch identification is a listening result for this run, not proof of voice quality.")
        }
        return lines
    }

    private static func outputTrialMarkdown(
        _ phase: VoicePhase, trial: OutputEvidence.Trial, index: Int
    ) -> [String] {
        var lines = ["- Trial \(index + 1): target \(trial.targetEar); \(phase.seconds) seconds."]
        if let pitch = trial.targetPitch {
            lines.append(
                "  - Target pitch: \(pitch); left: \(trial.leftHz.map { "\($0) Hz" } ?? "silent"); "
                    + "right: \(trial.rightHz.map { "\($0) Hz" } ?? "silent").")
        }
        lines += outputStatsMarkdown(phase)
        if let response = trial.response, let matches = trial.matches {
            lines.append("  - Response: \(response); match: \(matches).")
        } else {
            lines.append("  - Response: no answer.")
        }
        return lines
    }

    private static func outputStatsMarkdown(_ phase: VoicePhase) -> [String] {
        [("A to B", phase.aToB), ("B to A", phase.bToA)].map { name, stats in
            "  - \(name): accepted \(stats.acceptedFrames), rendered \(stats.renderedFrames), "
                + "nonzero \(stats.nonzeroFrames) frames; peak \(stats.peak); "
                + "underflows \(stats.underflows), overflows \(stats.overflows), "
                + "dropped \(stats.droppedFrames), discontinuities \(stats.discontinuities)."
        }
    }

    private static func captureMarkdown(_ report: Report, text: (String) -> String) -> [String] {
        var lines: [String] = []
        if let dual = report.dualCapture { lines += dualMarkdown(dual, text: text) }
        if let silent = report.silent { lines += silentMarkdown(silent.measurement) }
        if let voice = report.voice { lines += voiceMarkdown(voice.measurement, command: report.command) }
        if let output = report.outputControl { lines += outputMarkdown(output) }
        if let recovery = report.recovery { lines += recoveryMarkdown(recovery.measurement) }
        if let staged = report.staged?.measurement {
            lines += [
                "", "## Staged simultaneous capture", "", "Finding: \(staged.finding.rawValue)",
                "Sustained paired signal: \(staged.sustainedSeconds) seconds",
                "Idle restored: \(staged.recovered)"
            ]
            if let order = staged.order { lines += orderedMarkdown(staged, order: order) }
            if let identity = staged.identity { lines += identityMarkdown(identity, text: text) }
        }
        return lines
    }

    private static func recoveryMarkdown(_ value: RecoveryMeasurement) -> [String] {
        var lines = [
            "", "## Recovery", "", "Scenario: \(value.scenario.rawValue)",
            "Finding: \(value.finding.rawValue)", value.detail,
            "Armed: \(value.armed); A lost: \(value.lostA); will sleep: \(value.willSleep); "
                + "did wake: \(value.didWake); fresh readiness: \(value.verifiedReady)."
        ]
        if let seconds = value.actionSeconds { lines.append("Action after \(seconds) seconds.") }
        if let seconds = value.returnSeconds { lines.append("Return to idle after \(seconds) seconds.") }
        if let seconds = value.wakeSeconds { lines.append("Wake observed after \(seconds) seconds.") }
        lines += recoveryDefaultsMarkdown(value)
        if let shutdown = value.shutdown {
            let label = value.second == nil && value.beforeBRestart == nil ? "Original" : "Fresh"
            lines.append(
                "\(label) shutdown timed out in \(shutdown.phase.rawValue) after \(shutdown.elapsedSeconds) seconds.")
        }
        if !value.beforeIDs.isEmpty { lines.append("Original runtime IDs: \(value.beforeIDs).") }
        if !value.afterIDs.isEmpty { lines.append("Fresh runtime IDs: \(value.afterIDs).") }
        if let idle = value.beforeIdle { lines += recoveryFormats(idle, label: "Original idle") }
        if let idle = value.afterIdle { lines += recoveryFormats(idle, label: "Fresh idle") }
        if let first = value.first { lines += recoveryPreflight(first, label: "Original preflight") }
        lines += recoveryRestartPreflights(value)
        return lines
    }

    private static func recoveryRestartPreflights(_ value: RecoveryMeasurement) -> [String] {
        var lines: [String] = []
        if let prior = value.beforeBRestart {
            lines += recoveryPreflight(prior, label: "Before B restart")
            if let failure = prior.inputFailure { lines.append("- \(failure.diagnostic)") }
            if value.second == nil { lines.append("Final fresh preflight: not completed.") }
        }
        if let second = value.second {
            lines += recoveryPreflight(second, label: "Fresh preflight")
            if value.beforeBRestart != nil, let failure = second.inputFailure {
                lines.append("- \(failure.diagnostic)")
            }
        }
        return lines
    }

    private static func recoveryFormats(_ snapshot: SilentRoutes.Snapshot, label: String) -> [String] {
        let formats = [snapshot.aInput, snapshot.bInput, snapshot.aOutput, snapshot.bOutput]
        let names = ["A input", "B input", "A output", "B output"]
        return ["\(label) formats:"]
            + zip(names, formats).map { name, format in
                "- \(name): \(format.rate) Hz, \(format.channels) channels."
            }
    }

    private static func recoveryPreflight(_ preflight: OutputPreflight, label: String) -> [String] {
        var lines = [
            "\(label): issue \(preflight.issue?.rawValue ?? "none"); "
                + "local stop \(preflight.localStopSucceeded.map(String.init) ?? "unknown"); "
                + "idle restored \(preflight.recovered)."
        ]
        lines += outputInputStageMarkdown(preflight, mode: .bAddOutputA)
        return lines
    }

    /// Returns a human-readable report without the run token.
    public static func markdown(directory: URL) throws -> String {
        try markdown(report(directory: directory))
    }

    private static func reportHeader(_ report: Report, text: (String) -> String) -> [String] {
        var lines = [
            "# Run report", "", "Run: \(text(report.runID))", "Command: \(text(report.command))",
            "Outcome: \(report.outcome.rawValue)"
        ]
        if let action = report.nextAction { lines.append("Next action: \(text(action))") }
        if let resume = report.request?.resumedFrom {
            lines.append("Resumed from run: \(text(resume.runID))")
            lines.append("Resumed from request hash: \(text(resume.requestHash))")
        }
        lines += ["", "## Gates", ""]
        return lines
    }

    private static func markdown(_ report: Report) -> String {
        func text(_ value: String) -> String {
            var value = value.replacingOccurrences(of: "\\", with: "\\\\")
            for character in ["`", "*", "_", "[", "]", "<", ">", "#", "|"] {
                value = value.replacingOccurrences(of: character, with: "\\" + character)
            }
            return value.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        }
        func gate(_ value: NamedGate) -> String {
            var line = "- \(text(value.name)): \(value.status.rawValue)"
            line += "; kind: \(value.kind.rawValue); reason: \(text(value.reason))"
            if let reference = value.reference { line += "; reference: \(text(reference))" }
            return line
        }
        var lines = reportHeader(report, text: text)
        lines += report.gates.map(gate)
        lines += ["", "## Limitations", ""]
        lines += report.limitations.isEmpty ? ["- None recorded."] : report.limitations.map { "- \(text($0))" }
        if let probe = report.inputProbe {
            lines += [
                "", "## Input probe", "",
                "Probe findings come from probe.json and are not independently bound to the run identity.",
                "", "### Stages", ""
            ]
            lines += probe.stages.map {
                "- \(text($0.name)): \($0.status.rawValue); overlap seconds: \($0.overlapSeconds)"
                    + "; reason: \(text($0.reason))"
            }
            lines += ["", "### Findings", ""]
            lines += probe.findings.map(gate)
            if !probe.missingHardware.isEmpty {
                lines += ["", "Missing hardware: \(probe.missingHardware.map(text).joined(separator: ", "))"]
            }
            if let transition = probe.firstFailingTransition {
                lines += ["First failing transition: \(text(transition))"]
            }
        }
        lines += captureMarkdown(report, text: text)
        if let handoff = report.handoff {
            lines += ["", "## Sequential microphone handoff", "", "Finding: \(handoff.finding.rawValue)"]
            for turn in handoff.report.turns {
                let input = turn.input
                lines.append(
                    "- \(turn.role.rawValue.uppercased()): \(input.frames) frames, "
                        + "\(input.nonzeroSamples) nonzero samples. Idle observed at \(turn.idleObservedSeconds) s. "
                        + "Guard ended at \(turn.guardSeconds) s.")
                if let time = input.firstFramesSeconds { lines.append("  - First frames observed at \(time) s.") }
                if let time = input.firstSignalSeconds { lines.append("  - First signal observed at \(time) s.") }
            }
        }
        if let aggregate = report.aggregate {
            lines += [
                "", "## Aggregate capture", "", text(aggregate.provenance),
                "Outcome: \(aggregate.outcome.rawValue)",
                "Finding: \(text(aggregate.finding))",
                "Microphone independence: \(aggregate.microphoneIndependence.rawValue)",
                "Cleanup verified: \(aggregate.cleanupVerified)",
                "Windows: \(aggregate.windowCount)",
                "A frames: \(aggregate.firstFrames); A nonzero samples: \(aggregate.firstNonzeroSamples)",
                "B frames: \(aggregate.secondFrames); B nonzero samples: \(aggregate.secondNonzeroSamples)"
            ]
        }
        if let transition = report.transition {
            lines += [
                "", "## Transition capture", "", text(transition.provenance),
                "Microphone independence: \(transition.microphoneIndependence.rawValue)",
                "Finding: \(text(transition.finding))"
            ]
            if let start = transition.firstStartSeconds { lines.append("A started at \(start) seconds") }
            if let stop = transition.firstStopSeconds { lines.append("A stopped at \(stop) seconds") }
            if let duration = transition.firstStartDurationSeconds {
                lines.append("A startup duration: \(duration) seconds")
            }
            if let duration = transition.firstStopDurationSeconds {
                lines.append("A stop duration: \(duration) seconds")
            }
            lines.append("")
            for stage in transition.stages {
                lines.append(
                    "- \(text(stage.name)): windows: \(stage.windowCount); B frames: \(stage.secondFrames)"
                        + "; B nonzero samples: \(stage.secondNonzeroSamples)")
                for window in stage.windows {
                    var line = "  - \(window.startSeconds)–\(window.endSeconds) seconds"
                    line += "; B frames: \(window.secondFrames); B nonzero samples: \(window.secondNonzeroSamples)"
                    if let frames = window.firstFrames, let nonzero = window.firstNonzeroSamples {
                        line += "; A frames: \(frames); A nonzero samples: \(nonzero)"
                    }
                    lines.append(line)
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
