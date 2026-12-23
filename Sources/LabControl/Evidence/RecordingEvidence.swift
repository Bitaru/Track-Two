import Foundation

/// Offline evidence only; identifiers and original trace lines are never reported.
public enum RecordingEvidence {
    public struct Decision: Codable {
        public let status: String
        public let reason: String
    }
    public struct Observation: Codable {
        public let kind: String
        public let timestamp: String
        public let attribution: String
    }
    public struct Checkpoint: Codable {
        public let phase: String
        public let timestamp: Double
        public let inputMatch: Bool
        public let outputMatch: Bool
        public let strict: Bool
        public let rate: Double
        public let supported: String
        public let enabled: String
        public let hfpLabel: Bool
    }
    public struct Report: Codable {
        public let scope: String
        public let capture: Decision
        public let separateLink: Decision
        public let attribution: String
        public let counts: [String: Int]
        public let observations: [Observation]
        public let checkpoints: [Checkpoint]
        public let candidates: [String]
    }
    public enum AnalysisError: Error { case invalidPath, invalidFile }

    private struct Trace: Decodable {
        let timestamp: String
        let category: String
        let eventMessage: String
    }
    private struct TimedTrace {
        let time: Double
        let record: Trace
    }
    private struct Profile: Decodable {
        let timestamp: String
        let category: String
        let message: String
        enum CodingKeys: String, CodingKey {
            case timestamp = "t", category = "c", message
        }
    }
    private struct NativeCapture: Decodable { let nonzeroSamples: Int }
    private struct Capture {
        var valid = false
        var firstWindow = 0.0
        var lastWindow = 0.0
        var windows = 0
        var signalWindows = 0
        var frames = 0
        var nonzero = 0
        var checkpoints: [Checkpoint] = []
    }
    private struct Transport {
        var registrations: [TimedTrace] = []
        var starts: [TimedTrace] = []
        var incoming: [TimedTrace] = []
        var releases: [TimedTrace] = []
        var earlyReleases: [TimedTrace] = []
        var inputs: [TimedTrace] = []
        var codec129: [TimedTrace] = []
        var codec128: [TimedTrace] = []
        var configured129: [TimedTrace] = []
        var configured128: [TimedTrace] = []
        var connections: [TimedTrace] = []
        var statuses: [TimedTrace] = []
        var physicalCounts: [(TimedTrace, Int)] = []
        var streamStarts: [TimedTrace] = []
        var streamStops: [TimedTrace] = []
        var hciReleases: [TimedTrace] = []
        var candidates = false
    }

    private static func lines(_ data: Data) -> [String] {
        (String(data: data, encoding: .utf8) ?? "").split(separator: "\n").map(String.init)
    }
    private static func matches(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<found.numberOfRanges).map {
            Range(found.range(at: $0), in: text).map { String(text[$0]) } ?? ""
        }
    }
    private static func timestamp(_ text: String) -> Double? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date.timeIntervalSince1970 }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text) { return date.timeIntervalSince1970 }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss.SSSSSSZ", "yyyy-MM-dd HH:mm:ss.SSSZ", "yyyy-MM-dd HH:mm:ssZ"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date.timeIntervalSince1970 }
        }
        return nil
    }
    private static func loadStore(_ directory: URL) throws -> RunStore {
        let decoder = JSONDecoder()
        let request = try decoder.decode(RunRequest.self, from: Data(contentsOf: directory.appendingPathComponent("request.json")))
        let manifest = try decoder.decode(RunManifest.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        let store = try RunStore.open(directory: directory, runID: request.runID, token: request.token,
                                      requestHash: manifest.requestHash, configHash: request.configHash,
                                      buildHash: request.buildHash)
        let result = try store.readResult()
        let heartbeat = try store.readHeartbeat()
        guard request.command == "recording-once", result.complete, result.outcome == .pending,
              heartbeat.progress == "finished", heartbeat.workerPID > 1, heartbeat.sequence > 0 else {
            throw RunContractError.invalidIdentity
        }
        let events = try Data(contentsOf: directory.appendingPathComponent("events.jsonl"))
        let parsed = try lines(events).map { try decoder.decode(RunEvent.self, from: Data($0.utf8)) }
        guard parsed.contains(where: { $0.name == "cleanup" }), parsed.last?.name == "finished" else {
            throw RunContractError.invalidIdentity
        }
        return store
    }
    private static func readCapture(_ directory: URL, store: RunStore) throws -> Capture {
        let data = try Data(contentsOf: directory.appendingPathComponent("probe.log"))
        guard let text = String(data: data, encoding: .utf8), text.hasSuffix("\n") else {
            throw AnalysisError.invalidFile
        }
        let rawLines = lines(data)
        guard let first = rawLines.first, first.hasPrefix("R32 ") else { throw AnalysisError.invalidFile }
        let decoder = JSONDecoder()
        let initial = try decoder.decode(RecordingEvent.self, from: Data(first.dropFirst(4).utf8))
        var wire = RecordingWire(id: store.request.runID, authorize: false, launched: initial.timestamp)
        var result = Capture()
        var firstSignal: Double?, lastSignal: Double?
        var sampled = 0.0
        for line in rawLines {
            try wire.accept(line, now: Date().timeIntervalSince1970)
            let event = try decoder.decode(RecordingEvent.self, from: Data(line.dropFirst(4).utf8))
            if ["active", "first", "steady"].contains(event.phase),
               let input = event.inputMatch, let output = event.outputMatch, let strict = event.strict,
               let rate = event.rate, let supported = event.supported, let enabled = event.enabled,
               let label = event.hfpLabel {
                result.checkpoints.append(Checkpoint(phase: event.phase, timestamp: event.timestamp,
                    inputMatch: input, outputMatch: output, strict: strict, rate: rate,
                    supported: supported, enabled: enabled, hfpLabel: label))
            }
            if event.phase == "window", let frames = event.frames, let nonzero = event.nonzero,
               let rate = event.rate {
                if result.windows == 0 { result.firstWindow = event.timestamp }
                result.lastWindow = event.timestamp
                result.windows += 1
                let (frameTotal, frameOverflow) = result.frames.addingReportingOverflow(frames)
                let (sampleTotal, sampleOverflow) = result.nonzero.addingReportingOverflow(nonzero)
                guard !frameOverflow, !sampleOverflow else { throw AnalysisError.invalidFile }
                result.frames = frameTotal
                result.nonzero = sampleTotal
                sampled += Double(frames) / rate
                if frames > 0 && nonzero > 0 {
                    result.signalWindows += 1
                    if firstSignal == nil { firstSignal = event.timestamp }
                    lastSignal = event.timestamp
                }
            }
            if event.phase == "end", let seconds = event.seconds, seconds < 2.9 {
                throw AnalysisError.invalidFile
            }
        }
        guard wire.ended, wire.granted, wire.stage == 4 else { throw AnalysisError.invalidFile }
        if let early = firstSignal, let late = lastSignal {
            result.valid = result.windows >= 8 && result.signalWindows >= 3 && sampled >= 1 &&
                result.lastWindow - result.firstWindow >= 2 && late - early >= 2 &&
                early - result.firstWindow <= 0.75 && result.lastWindow - late <= 0.75
        }
        return result
    }
    private static func traceRecords(_ data: Data) -> ([TimedTrace], Int) {
        let decoder = JSONDecoder()
        var result: [TimedTrace] = []
        var malformed = 0
        for line in lines(data) {
            let bytes = Data(line.utf8)
            if let record = try? decoder.decode(Trace.self, from: bytes), let time = timestamp(record.timestamp) {
                result.append(TimedTrace(time: time, record: record))
            } else if let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      object["eventMessage"] == nil {
                continue
            } else { malformed += 1 }
        }
        return (result.sorted { $0.time < $1.time }, malformed)
    }
}

private extension RecordingEvidence {
    private static func collect(_ records: [TimedTrace], capture: Capture) -> Transport {
        var transport = Transport()
        for item in records where item.time >= capture.firstWindow - 3 && item.time <= capture.lastWindow + 6 {
            let message = item.record.eventMessage
            switch item.record.category {
            case "Server.Handsfree": collectHandsfree(item, into: &transport)
            case "BTAudio": collectBluetoothAudio(item, capture: capture, into: &transport)
            case "Server.Audio": collectServerAudio(item, capture: capture, into: &transport)
            case "Server.HID": collectPhysicalCount(item, into: &transport)
            case "Stack.HCI":
                if message.contains("Releasing SCO connection") { transport.hciReleases.append(item) }
            default: break
            }
            if matches("\\b(AoS|BT_TRANSPORT_TYPE_[A-Z_]+|tacl)\\b", message) != nil {
                transport.candidates = true
            }
        }
        return transport
    }
    private static func collectHandsfree(_ item: TimedTrace, into transport: inout Transport) {
        let message = item.record.eventMessage
        if message.contains("Making outgoing audio connection to device") { transport.connections.append(item) }
        if matches("\\bRegisterScoChannel\\b", message) != nil {
            transport.registrations.append(item)
            if matches("\\bcodecID\\s*:\\s*AAC-ELD-Stereo48K\\b", message) != nil {
                transport.codec129.append(item)
            } else if matches("\\bcodecID\\s*:\\s*AAC-ELD-Stereo\\b(?!48K)", message) != nil {
                transport.codec128.append(item)
            }
        }
        if matches("stereoCodecID\\s+129,\\s*new codec\\s+AAC-ELD-Stereo48K\\b", message) != nil {
            transport.configured129.append(item)
        }
        if matches("stereoCodecID\\s+128,\\s*new codec\\s+AAC-ELD-Stereo\\b(?!48K)", message) != nil {
            transport.configured128.append(item)
        }
    }
    private static func collectBluetoothAudio(_ item: TimedTrace, capture: Capture, into transport: inout Transport) {
        let message = item.record.eventMessage
        if message.contains("Request eSCO creation") { transport.starts.append(item) }
        if message.contains("Starting IO on profile tsco") { transport.inputs.append(item) }
        if message.contains("Set SCOStatus") { transport.statuses.append(item) }
        if message.contains("Request eSCO tear down") || message.contains("Disconnect eSCO") {
            if item.time >= capture.lastWindow {
                transport.releases.append(item)
            } else {
                transport.earlyReleases.append(item)
            }
        }
    }
    private static func collectServerAudio(_ item: TimedTrace, capture: Capture, into transport: inout Transport) {
        let message = item.record.eventMessage
        if message.contains("HFP Stream State: Start") { transport.streamStarts.append(item) }
        if message.contains("HFP Stream State: Stop") { transport.streamStops.append(item) }
        if item.time >= capture.firstWindow && item.time <= capture.lastWindow,
           let found = matches("Received SCO count\\s*=\\s*(\\d+).*AudioInput\\s*:\\s*(\\d+)", message),
           let sco = Int(found[1]), let audio = Int(found[2]), sco > 0, audio > 0 {
            transport.incoming.append(item)
        }
    }
    private static func collectPhysicalCount(_ item: TimedTrace, into transport: inout Transport) {
        if let found = matches("Number of SCO Connections\\s*:\\s*(\\d+)", item.record.eventMessage),
           let count = Int(found[1]) {
            transport.physicalCounts.append((item, count))
        }
    }
    private static func selectedAddress(_ store: RunStore) -> String? {
        guard let data = store.request.selectionJSON,
              let selection = try? JSONDecoder().decode(Selection.self, from: data) else { return nil }
        func address(_ uid: String, suffix: String) -> String? {
            guard uid.hasSuffix(suffix) else { return nil }
            let value = String(uid.dropLast(suffix.count))
            guard matches("^[0-9a-f]{2}([:-][0-9a-f]{2}){5}$", value) != nil else { return nil }
            return value.replacingOccurrences(of: "-", with: ":").uppercased()
        }
        guard let input = address(selection.participantA.inputUID, suffix: ":input"),
              let output = address(selection.participantA.outputUID, suffix: ":output"),
              input == output else { return nil }
        return input
    }
    private static func connectionAddress(_ item: TimedTrace) -> String? {
        guard let found = matches("Making outgoing audio connection to device\\s+([0-9a-f]{2}(?:[:-][0-9a-f]{2}){5})(?=\\s|$)",
                                  item.record.eventMessage) else { return nil }
        return found[1].replacingOccurrences(of: "-", with: ":").uppercased()
    }
    private static func physicalLifecycle(_ transport: Transport, store: RunStore) -> Bool {
        guard let address = selectedAddress(store), transport.connections.count == 1,
              connectionAddress(transport.connections[0]) == address,
              !transport.inputs.isEmpty, !transport.starts.isEmpty,
              transport.inputs.allSatisfy({ matches("mAudioObjectID\\s*:\\s*(\\d+)", $0.record.eventMessage) != nil }),
              transport.physicalCounts.allSatisfy({ $0.1 <= 1 }),
              transport.statuses.count == 5,
              transport.streamStarts.count == 1, transport.streamStops.count == 1,
              transport.hciReleases.count == 1, !transport.releases.isEmpty,
              transport.earlyReleases.isEmpty else { return false }
        let transitions = transport.statuses.compactMap {
            matches("Set SCOStatus\\s+(\\d+)\\s*--->\\s*(\\d+)", $0.record.eventMessage)
                .map { "\($0[1])-\($0[2])" }
        }
        guard transitions == ["0-1", "1-2", "2-3", "3-4", "4-0"],
              let firstStart = transport.starts.first, let lastStart = transport.starts.last,
              let firstRegistration = transport.registrations.first,
              let lastRegistration = transport.registrations.last,
              let firstIncoming = transport.incoming.first, let lastIncoming = transport.incoming.last,
              let one = transport.physicalCounts.first(where: { $0.1 == 1 }),
              let zero = transport.physicalCounts.first(where: { $0.1 == 0 && $0.0.time >= transport.statuses[4].time })
        else { return false }
        let connection = transport.connections[0].time
        let status = transport.statuses.map(\.time)
        let release = transport.releases[0].time
        guard transport.releases.contains(where: {
            $0.record.eventMessage.contains("Request eSCO tear down") && $0.time <= status[2]
        }), transport.releases.allSatisfy({ $0.time <= transport.hciReleases[0].time }) else { return false }
        return firstStart.time <= status[0] && lastStart.time <= firstRegistration.time &&
            status[0] <= firstRegistration.time && lastRegistration.time <= connection &&
            transport.inputs.allSatisfy { $0.time >= firstStart.time && $0.time <= connection } &&
            connection <= status[1] && status[1] <= transport.streamStarts[0].time &&
            transport.streamStarts[0].time <= one.0.time && one.0.time <= firstIncoming.time &&
            lastIncoming.time <= release && release <= status[2] && status[2] <= status[3] &&
            status[3] <= transport.hciReleases[0].time && transport.hciReleases[0].time <= status[4] &&
            status[4] <= zero.0.time && zero.0.time <= transport.streamStops[0].time &&
            transport.physicalCounts.allSatisfy {
                ($0.1 == 1 && $0.0.time >= status[1] && $0.0.time <= release) ||
                ($0.1 == 0 && $0.0.time >= status[4] && $0.0.time <= transport.streamStops[0].time)
            }
    }
    private static func attribute(_ transport: Transport, store: RunStore) -> (String, Bool) {
        let total = transport.registrations.count
        guard total > 0, transport.codec128.count + transport.codec129.count == total,
              transport.codec128.isEmpty || transport.codec129.isEmpty else {
            return ("ambiguous, competing or unsupported registration", false)
        }
        let ids = transport.inputs.compactMap { matches("mAudioObjectID\\s*:\\s*(\\d+)", $0.record.eventMessage)?[1] }
        guard Set(ids).count <= 1 else { return ("conflicting object IDs", false) }
        guard transport.physicalCounts.allSatisfy({ $0.1 <= 1 }) else {
            return ("multiple physical SCO connections observed", false)
        }
        if total > 1 {
            let competingConfiguration = (transport.codec129.isEmpty ? transport.configured129 : transport.configured128)
                .contains { configured in
                    guard let start = transport.starts.first?.time,
                          let end = transport.incoming.last?.time else { return true }
                    return configured.time >= start && configured.time <= end
                }
            guard !competingConfiguration else { return ("conflicting codec configuration during input", false) }
            return physicalLifecycle(transport, store: store)
                ? ("selected A physical SCO lifecycle; device redacted", true)
                : ("repeated registrations lack a single selected A physical SCO lifecycle", false)
        }
        if let selected = selectedAddress(store),
           transport.connections.contains(where: {
               guard let address = connectionAddress($0) else { return false }
               return address != selected
           }) {
            return ("outgoing connection conflicts with selected A", false)
        }
        if let input = store.manifest.environment["aInputID"], ids.contains(input) {
            return ("matched selected input object ID", true)
        }
        if let output = store.manifest.environment["aOutputID"], ids.contains(output) {
            return ("matched selected output object ID", true)
        }
        if transport.codec129.count == 1 {
            return ("isolated A-only timing correlation; device redacted", true)
        }
        return ("unresolved", false)
    }
    private static func ordered(_ transport: Transport) -> Bool {
        transport.starts.contains { start in
            transport.registrations.contains { registration in
                transport.incoming.contains { incoming in
                    transport.releases.contains { release in
                        start.time <= registration.time && registration.time <= incoming.time &&
                            incoming.time <= release.time
                    }
                }
            }
        }
    }
    private static func observations(_ transport: Transport, method: String, capture: Capture) -> [Observation] {
        var output: [Observation] = []
        func add(_ records: [TimedTrace], _ kind: String) {
            output += records.map { Observation(kind: kind, timestamp: $0.record.timestamp, attribution: method) }
        }
        add(transport.starts, "esco_activation")
        add(transport.codec129, "registered_codec_129")
        add(transport.codec128, "registered_codec_128")
        add(transport.inputs, "tsco_io")
        add(transport.incoming, "positive_received_sco_and_audio_input_during_capture")
        add(transport.releases, "esco_release")
        add(transport.connections, "outgoing_audio_connection")
        for record in transport.statuses {
            if let transition = matches("Set SCOStatus\\s+(\\d+)\\s*--->\\s*(\\d+)", record.record.eventMessage) {
                add([record], "sco_status_\(transition[1])_to_\(transition[2])")
            } else {
                add([record], "sco_status_transition")
            }
        }
        add(transport.streamStarts, "hfp_stream_start")
        add(transport.streamStops, "hfp_stream_stop")
        add(transport.hciReleases, "physical_sco_release")
        for (record, count) in transport.physicalCounts {
            add([record], "physical_sco_connections_\(count)")
        }
        add(transport.configured129, "configured_codec_129")
        for record in transport.configured128 {
            let kind = record.time <= capture.lastWindow ? "configured_codec_128_during_input" : "codec_128_after_input"
            add([record], kind)
        }
        return output.sorted { $0.timestamp < $1.timestamp }
    }
}

extension RecordingEvidence {
    public static func run(directory: URL, trace: URL) throws -> Report {
        guard directory.path.hasPrefix("/"), trace.path.hasPrefix("/") else { throw AnalysisError.invalidPath }
        let store = try loadStore(directory)
        let capture = try readCapture(directory, store: store)
        let (records, malformed) = traceRecords(try Data(contentsOf: trace))
        let transport = collect(records, capture: capture)
        let (method, attributed) = attribute(transport, store: store)
        let affirmative = capture.valid && attributed && ordered(transport) && malformed == 0
        let captureDecision = Decision(status: capture.valid ? "PASS" : "INCONCLUSIVE",
            reason: capture.valid ? "Completed matched capture with sustained signal and cleanup." :
                "Sustained nonzero input was not established.")
        let linkDecision = Decision(status: affirmative ? "FAIL" : "INCONCLUSIVE",
            reason: affirmative ? "Attributed ordinary SCO/eSCO carried incoming audio during input." :
                "Ordinary-link evidence for this recording is incomplete (\(method)); absence does not prove a separate link.")
        var counts = ["windows": capture.windows, "signalWindows": capture.signalWindows,
                      "frames": capture.frames, "nonzeroSamples": capture.nonzero,
                      "registrations": transport.registrations.count, "codec129Registrations": transport.codec129.count,
                      "codec128Registrations": transport.codec128.count, "incomingDuringCapture": transport.incoming.count,
                      "malformedTraceEvents": malformed]
        let selected = selectedAddress(store)
        counts["selectedConnectionRequests"] = transport.connections.filter {
            guard let selected else { return false }
            return connectionAddress($0) == selected
        }.count
        if let maximum = transport.physicalCounts.map(\.1).max() {
            counts["maxSCOConnections"] = maximum
        }
        let candidates = transport.candidates ? ["Transport indicators require operator review; they do not prove a separate input link."] : []
        return Report(scope: "R32 recording only", capture: captureDecision, separateLink: linkDecision,
                      attribution: method, counts: counts, observations: observations(transport, method: method, capture: capture),
                      checkpoints: capture.checkpoints, candidates: candidates)
    }
}

extension RecordingEvidence {
    private static func profiles(_ directory: URL, _ name: String) throws -> [Profile] {
        let decoder = JSONDecoder()
        let data = try Data(contentsOf: directory.appendingPathComponent(name))
        return try lines(data).map { try decoder.decode(Profile.self, from: Data($0.utf8)) }
    }
    private static func archiveEvents(_ records: [Profile], category: String, pattern: String,
                                      kind: String) -> [Observation] {
        records.compactMap { record in
            guard record.category == category, matches(pattern, record.message) != nil,
                  matches("^\\d{2}:\\d{2}:\\d{2}\\.\\d{3}$", record.timestamp) != nil else { return nil }
            return Observation(kind: kind, timestamp: record.timestamp,
                               attribution: "archived isolated run; device redacted")
        }
    }
    public static func r25(directory: URL) throws -> Report {
        guard directory.path.hasPrefix("/") else { throw AnalysisError.invalidPath }
        let session = try String(contentsOf: directory.appendingPathComponent("public-session/stdout"), encoding: .utf8)
        let setup = session.contains("phase=start") && session.contains("phase=after_300ms")
        let publicRecords = try profiles(directory, "public-profile.jsonl")
        let nativeRecords = try profiles(directory, "native-profile.jsonl")
        let capture = try JSONDecoder().decode(NativeCapture.self,
            from: Data(contentsOf: directory.appendingPathComponent("airpods-idle/independent-capture.json")))
        let start = archiveEvents(nativeRecords, category: "BTAudio", pattern: "Request eSCO creation", kind: "native_activation")
        let reg = archiveEvents(nativeRecords, category: "Server.Handsfree", pattern: "\\bRegisterScoChannel\\b", kind: "native_registration")
        let incoming = archiveEvents(nativeRecords, category: "Server.Audio",
            pattern: "Received SCO count\\s*=\\s*[1-9]\\d*.*AudioInput\\s*:\\s*[1-9]\\d*", kind: "native_incoming")
        let stop = archiveEvents(nativeRecords, category: "BTAudio", pattern: "StopIO on profile tsco", kind: "native_stop")
        let release = archiveEvents(nativeRecords, category: "BTAudio", pattern: "Request eSCO tear down", kind: "native_release")
        let knownCodec = nativeRecords.contains { $0.category == "Server.Handsfree" &&
            matches("\\bRegisterScoChannel\\b.*codecID\\s*:\\s*AAC-ELD-Stereo\\b(?!48K)", $0.message) != nil }
        let native = capture.nonzeroSamples > 0 && reg.count == 1 && knownCodec && start.contains { first in
            reg.contains { registered in incoming.contains { sample in stop.contains { stopped in
                release.contains { ended in first.timestamp <= registered.timestamp &&
                    registered.timestamp <= sample.timestamp && sample.timestamp <= stopped.timestamp &&
                    stopped.timestamp <= ended.timestamp }
            } } }
        }
        let high = archiveEvents(publicRecords, category: "Server.Handsfree",
            pattern: "stereoCodecID 129, new codec AAC-ELD-Stereo48K", kind: "public_configured_codec_129")
        let low = archiveEvents(publicRecords, category: "Server.Handsfree",
            pattern: "stereoCodecID 128, new codec AAC-ELD-Stereo", kind: "public_restored_codec_128")
        return Report(scope: "R25 archived comparison",
            capture: Decision(status: "NOT_TESTED",
                              reason: setup ? "Public session configured only; input was not recorded." :
                                "Archived public input capture is not established."),
            separateLink: Decision(status: native ? "FAIL" : "INCONCLUSIVE",
                reason: native ? "Native recording correlates with ordinary SCO input." : "Native evidence is incomplete."),
            attribution: "archived isolated run; device redacted",
            counts: ["nativeNonzeroSamples": capture.nonzeroSamples, "nativeRegistrations": reg.count,
                     "nativePositiveIncoming": incoming.count],
            observations: high + low + start + reg + incoming + stop + release, checkpoints: [], candidates: [])
    }
}
