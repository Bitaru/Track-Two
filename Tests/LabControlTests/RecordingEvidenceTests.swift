import Foundation
import Testing
@testable import LabControl

private struct RecordingFixture {
    let directory: URL
    let trace: URL
    let store: RunStore
    let base = 1_700_000_000.0

    init(selectedAddress: String? = nil) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        self.directory = directory
        trace = directory.appendingPathComponent("trace.jsonl")
        let inputUID = selectedAddress.map { "\($0):input" } ?? "A"
        let outputUID = selectedAddress.map { "\($0):output" } ?? "A"
        let selection = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "a": ["inputUID": inputUID, "outputUID": outputUID],
            "b": ["inputUID": "B", "outputUID": "B"]
        ])
        var endpoints = [
            Endpoint(uid: inputUID, deviceID: 12, name: "A", transport: 0,
                     inputChannels: 1, outputChannels: selectedAddress == nil ? 1 : 0),
            Endpoint(uid: "B", deviceID: 22, name: "B", transport: 0, inputChannels: 1, outputChannels: 1)
        ]
        if selectedAddress != nil {
            endpoints.append(Endpoint(uid: outputUID, deviceID: 13, name: "A", transport: 0,
                                      inputChannels: 0, outputChannels: 1))
        }
        store = try RunStore.create(directory: directory, command: "recording-once", selectionJSON: selection,
                                    inventory: endpoints, build: Data("build".utf8), durationSeconds: 3,
                                    environment: ["aInputID": "12", "aOutputID": "13"])
        try store.appendEvent(name: "cleanup", detail: "cleanup")
        try store.appendEvent(name: "finished", detail: "complete")
        try store.writeHeartbeat(RunHeartbeat(request: store.request, requestHash: store.manifest.requestHash,
                                              workerPID: 123, sequence: 1, progress: "finished"))
        try store.writeResult(RunResult(request: store.request, requestHash: store.manifest.requestHash,
                                        complete: true, outcome: .pending))
    }
    func write(_ name: String, _ object: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            .write(to: directory.appendingPathComponent(name))
    }
    func writeLines(_ name: String, _ objects: [[String: Any]]) throws {
        let data = try objects.reduce(into: Data()) { data, object in
            data.append(try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            data.append(10)
        }
        try data.write(to: directory.appendingPathComponent(name))
    }
    func probe(signal: Bool = true, earlyOnly: Bool = false, wrongID: Bool = false,
               missingSteady: Bool = false) throws {
        func event(_ phase: String, _ offset: Double, _ fields: [String: Any] = [:]) -> [String: Any] {
            ["id": wrongID ? UUID().uuidString : store.request.runID, "pid": 123,
             "t": base + offset, "phase": phase].merging(fields) { _, rhs in rhs }
        }
        let checkpoint: [String: Any] = ["inputMatch": true, "outputMatch": true, "strict": true,
            "rate": 48000, "supported": "absent", "enabled": "absent", "hfpLabel": false]
        var rows = [event("permission", 0, ["granted": true]), event("active", 0.1, checkpoint),
                    event("first", 0.2, checkpoint)]
        for index in 0..<12 {
            if index == 6 && !missingSteady { rows.append(event("steady", 1.6, checkpoint)) }
            rows.append(event("window", 0.3 + Double(index) * 0.25,
                ["index": index, "frames": 12000, "channels": 1,
                 "nonzero": signal && (!earlyOnly || index < 3) ? 100 : 0, "rate": 48000]))
        }
        rows.append(event("end", 3.2, ["deactivated": true, "complete": true,
                                        "reason": "complete", "seconds": 3.0]))
        let data = try rows.reduce(into: Data()) { data, row in
            data.append(Data("R32 ".utf8))
            data.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
            data.append(10)
        }
        try data.write(to: directory.appendingPathComponent("probe.log"))
    }
    func logs(codec: String = "AAC-ELD-Stereo48K", objectID: String? = nil,
              incomingOffset: Double = 1.0, competing: Bool = false, release: Bool = true) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func event(_ offset: Double, _ category: String, _ message: String) -> [String: Any] {
            ["timestamp": formatter.string(from: Date(timeIntervalSince1970: base + offset)),
             "category": category, "eventMessage": message]
        }
        var rows = [event(0.0, "BTAudio", "TriggerSCOAudio: Request eSCO creation"),
                    event(0.05, "Server.Handsfree", "RegisterScoChannel codecID: \(codec)")]
        if let objectID {
            rows.append(event(0.06, "BTAudio", "Starting IO on profile tsco mAudioObjectID: \(objectID)"))
        }
        if competing {
            rows.append(event(0.07, "Server.Handsfree", "RegisterScoChannel codecID: AAC-ELD-Stereo"))
        }
        rows.append(event(incomingOffset, "Server.Audio", "Received SCO count = 66, AudioInput: 65"))
        if release { rows.append(event(3.2, "BTAudio", "TriggerSCOAudio: Request eSCO tear down")) }
        rows.append(["metadata": "tail"])
        try writeLines("trace.jsonl", rows)
    }
    func physicalLogs(address: String? = "12:34:56:78:9A:BC",
                      secondCodec: String = "AAC-ELD-Stereo48K",
                      secondObject: String = "438", maxConnections: Int = 1,
                      incoming: String = "2023-11-14 22:13:21.000000+0000",
                      teardown: String? = "2023-11-14 22:13:23.200000+0000",
                      release: String? = "2023-11-14 22:13:23.230000+0000",
                      secondSetup: Bool = false, repeatedRegistration: Bool = true) throws {
        func event(_ time: String, _ category: String, _ message: String) -> [String: Any] {
            ["timestamp": time, "category": category, "eventMessage": message]
        }
        var rows = [
            event("2023-11-14 22:13:20.000000+0000", "BTAudio", "TriggerSCOAudio: Request eSCO creation"),
            event("2023-11-14 22:13:20.010000+0000", "BTAudio", "Set SCOStatus 0 ---> 1"),
            event("2023-11-14 22:13:20.020000+0000", "BTAudio",
                  "Starting IO on profile tsco, activeIO:0 to <private> mAudioObjectID: 438 Wait IO Start 0"),
            event("2023-11-14 22:13:20.030000+0000", "BTAudio",
                  "HFPInputShimDevice: StartIO activeIO:0 [439] transfering to device  <private> Config Pending 0"),
            event("2023-11-14 22:13:20.040000+0000", "BTAudio", "TriggerSCOAudio: Request eSCO creation"),
            event("2023-11-14 22:13:20.050000+0000", "BTAudio",
                  "Starting IO on profile tsco, activeIO:1 to <private> mAudioObjectID: \(secondObject) Wait IO Start 0"),
            event("2023-11-14 22:13:20.060000+0000", "Server.Handsfree",
                  "RegisterScoChannel codecID: AAC-ELD-Stereo48K")
        ]
        if secondSetup {
            rows.append(event("2023-11-14 22:13:20.065000+0000", "BTAudio", "Set SCOStatus 1 ---> 2"))
            rows.append(event("2023-11-14 22:13:20.070000+0000", "BTAudio", "TriggerSCOAudio: Request eSCO tear down"))
            rows.append(event("2023-11-14 22:13:20.075000+0000", "BTAudio", "Set SCOStatus 4 ---> 0"))
            rows.append(event("2023-11-14 22:13:20.078000+0000", "BTAudio", "TriggerSCOAudio: Request eSCO creation"))
        }
        if repeatedRegistration {
            rows.append(event("2023-11-14 22:13:20.082000+0000", "Server.Handsfree",
                              "RegisterScoChannel codecID: \(secondCodec)"))
        }
        if let address {
            rows.append(event("2023-11-14 22:13:20.100000+0000", "Server.Handsfree",
                              "Making outgoing audio connection to device \(address)"))
        }
        rows += [
            event("2023-11-14 22:13:20.110000+0000", "BTAudio", "Set SCOStatus 1 ---> 2"),
            event("2023-11-14 22:13:20.120000+0000", "Server.Audio",
                  "HFP Stream State: Start Advanced Transport: disabled"),
            event("2023-11-14 22:13:20.130000+0000", "Server.HID",
                  "setPreferredSniffParamsOnConnectedTouchIDHIDs: Number of SCO Connections: \(maxConnections). A2DP Streaming State: 0."),
            event(incoming, "Server.Audio",
                  "HFP LinkQualityReport: Received SCO count = 65, AudioInput: 67"),
            event(incoming == "2023-11-14 22:13:21.000000+0000"
                  ? "2023-11-14 22:13:22.000000+0000" : incoming, "Server.Audio",
                  "HFP LinkQualityReport: Received SCO count = 67, AudioInput: 67")
        ]
        rows.append(event("2023-11-14 22:13:23.190000+0000", "BTAudio",
                          "Delayed Transport Disconnect: Disconnect Timer Fired..Disconnect eSCO"))
        if let teardown {
            rows.append(event(teardown, "BTAudio", "TriggerSCOAudio: Request eSCO tear down"))
        }
        rows.append(event("2023-11-14 22:13:23.210000+0000", "BTAudio", "Set SCOStatus 2 ---> 3"))
        if let teardown {
            let repeatedTeardown = teardown == "2023-11-14 22:13:23.200000+0000"
                ? "2023-11-14 22:13:23.215000+0000" : teardown
            rows.append(event(repeatedTeardown, "BTAudio", "TriggerSCOAudio: Request eSCO tear down"))
        }
        rows.append(event("2023-11-14 22:13:23.220000+0000", "BTAudio", "Set SCOStatus 3 ---> 4"))
        if let release {
            rows.append(event(release, "Stack.HCI", " Releasing SCO connection 0x0106"))
        }
        rows += [
            event("2023-11-14 22:13:23.240000+0000", "BTAudio", "Set SCOStatus 4 ---> 0"),
            event("2023-11-14 22:13:23.250000+0000", "Server.HID",
                  "setPreferredSniffParamsOnConnectedTouchIDHIDs: Number of SCO Connections: 0. A2DP Streaming State: 0."),
            event("2023-11-14 22:13:23.255000+0000", "Server.HID",
                  "setPreferredSniffParamsOnConnectedTouchIDHIDs: Number of SCO Connections: 0. A2DP Streaming State: 0."),
            event("2023-11-14 22:13:23.260000+0000", "Server.Audio",
                  "HFP Stream State: Stop Advanced Transport: disabled")
        ]
        try writeLines("trace.jsonl", rows)
    }
    func analyze() throws -> RecordingEvidence.Report {
        try RecordingEvidence.run(directory: directory, trace: trace)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

@Test func recordingEvidenceCorrelatesRepeatedRegistrationsWithSelectedPhysicalLink() throws {
    let fixture = try RecordingFixture(selectedAddress: "12-34-56-78-9A-BC")
    defer { fixture.remove() }
    try fixture.probe()
    try fixture.physicalLogs()
    let report = try fixture.analyze()
    #expect(report.capture.status == "PASS")
    #expect(report.separateLink.status == "FAIL")
    #expect(report.attribution.contains("selected"))
    #expect(report.counts["registrations"] == 2)
    #expect(report.counts["selectedConnectionRequests"] == 1)
    #expect(report.counts["maxSCOConnections"] == 1)
    let encoded = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
    for identifier in ["12-34-56-78-9A-BC", "12:34:56:78:9A:BC",
                       "438", "439", "0x0106", fixture.store.request.runID] {
        #expect(!encoded.contains(identifier))
    }
}

@Test func recordingEvidenceKeepsRepeatedRegistrationAmbiguitiesUnresolved() throws {
    let fixture = try RecordingFixture(selectedAddress: "12-34-56-78-9A-BC")
    defer { fixture.remove() }
    try fixture.probe()

    try fixture.physicalLogs(address: "AB:CD:EF:12:34:56")
    var report = try fixture.analyze()
    #expect(report.separateLink.status == "INCONCLUSIVE")
    #expect(report.counts["selectedConnectionRequests"] == 0)

    try fixture.physicalLogs(address: "AB:CD:EF:12:34:56", repeatedRegistration: false)
    report = try fixture.analyze()
    #expect(report.counts["registrations"] == 1)
    #expect(report.counts["selectedConnectionRequests"] == 0)
    #expect(report.separateLink.status == "INCONCLUSIVE")

    try fixture.physicalLogs(address: "<private>")
    report = try fixture.analyze()
    #expect(report.separateLink.status == "INCONCLUSIVE")
    #expect(report.counts["selectedConnectionRequests"] == 0)

    try fixture.physicalLogs(address: nil)
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.physicalLogs(maxConnections: 2)
    report = try fixture.analyze()
    #expect(report.separateLink.status == "INCONCLUSIVE")
    #expect(report.counts["maxSCOConnections"] == 2)
    try fixture.physicalLogs(secondCodec: "AAC-ELD-Stereo")
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.physicalLogs(secondObject: "440")
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.physicalLogs(secondSetup: true)
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
}

@Test func recordingEvidenceRequiresOrderedPhysicalIncomingAndTeardown() throws {
    let fixture = try RecordingFixture(selectedAddress: "12-34-56-78-9A-BC")
    defer { fixture.remove() }
    try fixture.probe()
    try fixture.physicalLogs(incoming: "2023-11-14 22:13:20.090000+0000")
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.physicalLogs(incoming: "2023-11-14 22:13:23.300000+0000")
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.physicalLogs(teardown: nil)
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.physicalLogs(teardown: "2023-11-14 22:13:20.150000+0000")
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.physicalLogs(release: nil)
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.physicalLogs(release: "2023-11-14 22:13:23.190000+0000")
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
}

@Test func recordingEvidenceCorrelatesRedactedOrdinaryLink() throws {
    let fixture = try RecordingFixture(); defer { fixture.remove() }
    try fixture.probe(); try fixture.logs(objectID: "370")
    let report = try fixture.analyze()
    #expect(report.capture.status == "PASS")
    #expect(report.separateLink.status == "FAIL")
    #expect(report.attribution.contains("timing"))
    #expect(report.counts["codec129Registrations"] == 1)
    let encoded = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
    #expect(!encoded.contains("370"))
    #expect(!encoded.contains(fixture.store.request.runID))
}

@Test func recordingEvidenceMatchesBothSelectedRolesAndFallback() throws {
    let fixture = try RecordingFixture(); defer { fixture.remove() }
    try fixture.probe()
    try fixture.logs(codec: "AAC-ELD-Stereo", objectID: "12")
    var report = try fixture.analyze()
    #expect(report.separateLink.status == "FAIL")
    #expect(report.attribution.contains("input"))
    #expect(report.counts["codec128Registrations"] == 1)
    try fixture.logs(codec: "AAC-ELD-Stereo", objectID: "13")
    report = try fixture.analyze()
    #expect(report.separateLink.status == "FAIL")
    #expect(report.attribution.contains("output"))
}

@Test func recordingEvidenceRejectsAmbiguousAndLateTransport() throws {
    let fixture = try RecordingFixture(); defer { fixture.remove() }
    try fixture.probe(); try fixture.logs(competing: true)
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.logs(incomingOffset: 3.1)
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.logs(incomingOffset: 0.2)
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.logs(release: false)
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.logs(codec: "AAC-ELD-Stereo")
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.logs(codec: "CVSD", objectID: "12")
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
}

@Test func recordingEvidenceSeparatesCleanupFromFallbackAndIgnoresUnregister() throws {
    let fixture = try RecordingFixture(); defer { fixture.remove() }
    try fixture.probe()
    func event(_ time: String, _ category: String, _ message: String) -> [String: Any] {
        ["timestamp": time, "category": category, "eventMessage": message]
    }
    let records = [
        event("2023-11-14T22:13:20.000Z", "BTAudio", "Request eSCO creation"),
        event("2023-11-14T22:13:20.050Z", "Server.Handsfree",
              "RegisterScoChannel codecID: AAC-ELD-Stereo48K"),
        event("2023-11-14T22:13:20.060Z", "Server.Handsfree",
              "setAudioCodec stereoCodecID 129, new codec AAC-ELD-Stereo48K"),
        event("2023-11-14T22:13:21.000Z", "Server.Audio",
              "Received SCO count = 66, AudioInput: 65"),
        event("2023-11-14T22:13:23.200Z", "BTAudio", "Request eSCO tear down"),
        event("2023-11-14T22:13:23.300Z", "Server.Handsfree",
              "UnregisterScoChannel codecID: AAC-ELD-Stereo48K"),
        event("2023-11-14T22:13:23.400Z", "Server.Handsfree",
              "setAudioCodec stereoCodecID 128, new codec AAC-ELD-Stereo")
    ]
    try fixture.writeLines("trace.jsonl", records)
    let report = try fixture.analyze()
    #expect(report.separateLink.status == "FAIL")
    #expect(report.counts["registrations"] == 1)
    #expect(report.observations.contains { $0.kind == "codec_128_after_input" })
    #expect(!report.observations.contains { $0.kind == "configured_codec_128_during_input" })
}

@Test func recordingEvidenceRejectsIncompleteResult() throws {
    let fixture = try RecordingFixture(); defer { fixture.remove() }
    try fixture.probe(); try fixture.logs()
    let resultURL = fixture.directory.appendingPathComponent("result.json")
    let data = try Data(contentsOf: resultURL)
    var result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    result["complete"] = false
    try fixture.write("result.json", result)
    #expect(throws: (any Error).self) { try fixture.analyze() }
}

@Test func recordingEvidenceRequiresSignalIdentityAndCheckpoints() throws {
    let fixture = try RecordingFixture(); defer { fixture.remove() }
    try fixture.logs()
    try fixture.probe(signal: false)
    #expect(try fixture.analyze().separateLink.status == "INCONCLUSIVE")
    try fixture.probe(earlyOnly: true)
    #expect(try fixture.analyze().capture.status == "INCONCLUSIVE")
    try fixture.probe(wrongID: true)
    #expect(throws: (any Error).self) { try fixture.analyze() }
    try fixture.probe(missingSteady: true)
    #expect(throws: (any Error).self) { try fixture.analyze() }
    try fixture.probe()
    let requestURL = fixture.directory.appendingPathComponent("request.json")
    let requestData = try Data(contentsOf: requestURL)
    var request = try #require(JSONSerialization.jsonObject(with: requestData) as? [String: Any])
    request["durationSeconds"] = 2
    try fixture.write("request.json", request)
    #expect(throws: (any Error).self) { try fixture.analyze() }
}

@Test func archivedRecordingDoesNotPromoteSetupAndRequiresIncomingBeforeStop() throws {
    let fixture = try RecordingFixture(); defer { fixture.remove() }
    let publicDirectory = fixture.directory.appendingPathComponent("public-session")
    let captureDirectory = fixture.directory.appendingPathComponent("airpods-idle")
    try FileManager.default.createDirectory(at: publicDirectory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: captureDirectory, withIntermediateDirectories: true)
    try Data("phase=start\nphase=after_300ms\n".utf8)
        .write(to: publicDirectory.appendingPathComponent("stdout"))
    try fixture.writeLines("public-profile.jsonl", [])
    try fixture.write("airpods-idle/independent-capture.json", ["nonzeroSamples": 10])
    func record(_ time: String, _ category: String, _ message: String) -> [String: Any] {
        ["t": time, "c": category, "message": message]
    }
    let start = record("13:48:03.026", "BTAudio", "Request eSCO creation")
    let registered = record("13:48:03.028", "Server.Handsfree", "RegisterScoChannel codecID: AAC-ELD-Stereo")
    let incoming = record("13:48:04.368", "Server.Audio", "Received SCO count = 66, AudioInput: 65")
    let stop = record("13:48:05.030", "BTAudio", "StopIO on profile tsco, activeIO:1")
    let end = record("13:48:07.126", "BTAudio", "Request eSCO tear down")
    try fixture.writeLines("native-profile.jsonl", [start, registered, incoming, stop, end])
    var report = try RecordingEvidence.r25(directory: fixture.directory)
    #expect(report.capture.status == "NOT_TESTED")
    #expect(report.separateLink.status == "FAIL")
    let late = record("13:48:05.373", "Server.Audio", "Received SCO count = 44, AudioInput: 45")
    try fixture.writeLines("native-profile.jsonl", [start, registered, stop, late, end])
    report = try RecordingEvidence.r25(directory: fixture.directory)
    #expect(report.separateLink.status == "INCONCLUSIVE")
}
