import ConversationCore
import Foundation
import Testing
@testable import LabControl

@Test func unbundledWorkerRejectsDirectInvocation() throws {
    #expect(throws: RunContractError.invalidIdentity) {
        try Worker.run(requestPath: "/tmp/request.json")
    }
}

@Test func cancellationIsBoundToRunIdentity() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try RunStore.create(directory: directory, command: "doctor", selectionJSON: nil,
                                    inventory: nil, build: Data("build".utf8), durationSeconds: 1)
    try Controller.cancel(directory: directory)
    let cancellation = try JSONDecoder().decode(Cancellation.self, from: Data(contentsOf: directory.appendingPathComponent("cancel.json")))
    #expect(cancellation.runID == store.request.runID)
    #expect(cancellation.token == store.request.token)
}

private let aacpSelection = Data("""
    {"schemaVersion":1,"a":{"inputUID":"11-22-33-44-55-66:input","outputUID":"11-22-33-44-55-66:output"},
    "b":{"inputUID":"AA-BB-CC-DD-EE-FF:input","outputUID":"AA-BB-CC-DD-EE-FF:output"}}
    """.utf8)

@Test func aacpStoreValidatesSelectionAndFixedDurations() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    func create(_ name: String, _ command: String, _ selection: Data?, _ duration: Double) throws -> RunStore {
        try RunStore.create(directory: root.appendingPathComponent(name), command: command,
                            selectionJSON: selection, inventory: nil, build: Data(), durationSeconds: duration)
    }
    for command in ["aacp-channel", "aacp-connected"] {
        let beforeCreation = Date()
        let store = try create("valid-\(command)", command, aacpSelection, 10)
        let afterCreation = Date()
        #expect(store.request.selectionJSON == aacpSelection)
        #expect((beforeCreation.addingTimeInterval(20)...afterCreation.addingTimeInterval(20))
            .contains(store.request.deadline))
        #expect(throws: RunContractError.invalidDuration) {
            try create("duration-\(command)", command, aacpSelection, 9)
        }
        #expect(throws: RunContractError.invalidIdentity) { try create("missing-\(command)", command, nil, 10) }
    }
    #expect(throws: RunContractError.invalidDuration) { try create("auth-duration", "bluetooth-authorize", nil, 2) }
    #expect(throws: RunContractError.invalidIdentity) {
        try create("auth-selection", "bluetooth-authorize", aacpSelection, 1)
    }
    let invalid = Data("""
        {"schemaVersion":1,"a":{"inputUID":"A","outputUID":"A"},
        "b":{"inputUID":"B","outputUID":"B"}}
        """.utf8)
    for command in ["aacp-channel", "aacp-connected"] {
        #expect(throws: RunContractError.invalidIdentity) { try create("invalid-\(command)", command, invalid, 10) }
        let controllerDirectory = root.appendingPathComponent("controller-\(command)")
        #expect(throws: Controller.ConfigurationError.invalid) {
            try Controller.run(command: command, directory: controllerDirectory,
                               duration: 10, selectionJSON: invalid)
        }
        #expect(!FileManager.default.fileExists(atPath: controllerDirectory.path))
    }
}

@Test func bluetoothWorkerHandoffCancellationAndRedaction() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try RunStore.create(directory: directory, command: "bluetooth-authorize", selectionJSON: nil,
                                    inventory: nil, build: Data(), durationSeconds: 1)
    var released = false
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in },
        acquire: { { released = true } }, collect: { Issue.record("Unexpected doctor"); return Data() },
        collectPermission: { _, _, _ in Issue.record("Unexpected microphone access"); return nil },
        bluetoothAuthorize: { _, cancelled, pulse in
            try Controller.cancel(directory: directory)
            try pulse()
            #expect(cancelled())
            return (.cancelled, "Cancelled")
        })
    #expect(released)
    #expect(code == RunOutcome.cancelled.exitCode)
    let result = try store.readResult()
    #expect(result.outcome == .cancelled)
    #expect(result.gates.values.allSatisfy { $0.status == .notTested })
    let report = try #require(String(data: ReportRenderer.json(directory: directory), encoding: .utf8))
    #expect(!report.contains(store.request.token))
}

@Test func aacpWorkerFailureIsRedactedAndReleasesLease() throws {
    for start in [AACPStart.disconnected, .connected] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RunStore.create(directory: directory, command: start.rawValue, selectionJSON: aacpSelection,
                                        inventory: nil, build: Data(), durationSeconds: 10)
        var released = false
        let code = try Worker.execute(store: store, now: Date.init, monotonic: { 100 }, deadline: 150,
            sleep: { _ in }, acquire: { { released = true } },
            collect: { Issue.record("Unexpected doctor"); return Data() },
            collectPermission: { _, _, _ in Issue.record("Unexpected microphone access"); return nil },
            captureInventory: { Issue.record("Unexpected audio inventory"); return [] },
            bluetoothAuthorize: { _, _, _ in Issue.record("Unexpected authorization"); return (.error, "") },
            aacpChannel: { _, actualStart, deadline, _, event in
                #expect(actualStart == start)
                #expect(deadline == 120)
                try event("diagnostic", "Started")
                throw RunContractError.invalidIdentity
            })
        #expect(released)
        #expect(code == RunOutcome.error.exitCode)
        let result = try store.readResult()
        #expect(result.outcome == .error)
        #expect(result.gates.values.allSatisfy { $0.status == .notTested })
        let report = try #require(String(data: ReportRenderer.json(directory: directory), encoding: .utf8))
        #expect(report.contains(start.rawValue))
        #expect(!report.contains(store.request.token))
        #expect(!report.contains("11-22-33-44-55-66"))
        #expect(!report.contains("AA-BB-CC-DD-EE-FF"))
    }
}

private func workerStore() throws -> RunStore {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return try RunStore.create(directory: directory, command: "doctor", selectionJSON: nil,
                               inventory: nil, build: Data("build".utf8), durationSeconds: 1)
}

private func probeWorkerStore(command: String = "probe") throws -> RunStore {
    let selection = Data(#"{"schemaVersion":1,"a":{"inputUID":"A","outputUID":"A"},"b":{"inputUID":"B","outputUID":"B"}}"#.utf8)
    let devices = [
        Endpoint(uid: "A", deviceID: 1, name: "A", transport: 0, inputChannels: 1, outputChannels: 1),
        Endpoint(uid: "B", deviceID: 2, name: "B", transport: 0, inputChannels: 1, outputChannels: 1)
    ]
    return try RunStore.create(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                               command: command, selectionJSON: selection, inventory: devices,
                               build: Data("build".utf8),
        durationSeconds: command == "probe"
            ? 60
            : (command == "capture-control-identity"
                ? StagedIdentity.duration : (StagedOrder(command: command) != nil ? StagedOrder.duration : 10)))
}

private func captureDevices() -> [Endpoint] {
    [
        Endpoint(uid: "A", deviceID: 1, name: "A", transport: 0, inputChannels: 1, outputChannels: 1),
        Endpoint(uid: "B", deviceID: 2, name: "B", transport: 0, inputChannels: 1, outputChannels: 1)
    ]
}

private func captureReport(frames: UInt64, nonzero: UInt64) throws -> IndependentCaptureReport {
    let json = """
    {"requestedUID":"A","resolvedUniqueID":"A","resolvedName":"A","backend":"AVFoundation",
     "sampleBuffers":1,"frames":\(frames),"zeroSamples":0,"nonzeroSamples":\(nonzero),
     "rms":0,"peak":0,"observedFormat":"PCM","completedSeconds":10,
     "disposition":"measured","limitations":[]}
    """
    return try JSONDecoder().decode(IndependentCaptureReport.self, from: Data(json.utf8))
}

@Test func silentPlaybackRejectsInvalidDurationsAndCommands() throws {
    let selection = Data(
        #"{"schemaVersion":1,"a":{"inputUID":"A","outputUID":"A"},"b":{"inputUID":"B","outputUID":"B"}}"#.utf8)
    for command in ["silent-playback-ab", "silent-playback-ba", "silent-playback-AB"] {
        for duration in [0.0, 9.0, 11.0] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            #expect(throws: RunContractError.self) {
                try RunStore.create(
                    directory: directory, command: command, selectionJSON: selection,
                    inventory: captureDevices(), build: Data(), durationSeconds: duration)
            }
        }
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    #expect(throws: RunContractError.self) {
        try RunStore.create(
            directory: directory, command: "silent-playback-AB", selectionJSON: selection,
            inventory: captureDevices(), build: Data(), durationSeconds: 10)
    }
}

@Test func silentPlaybackPermissionAndTopologyNeverFallBack() throws {
    for command in ["silent-playback-ab", "silent-playback-ba"] {
        for authorized in [false, true] {
            let store = try probeWorkerStore(command: command)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            let code = try Worker.execute(
                store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
                collectPermission: { command, _, _ in
                    try Worker.selectPermission(
                        command: command,
                        status: {
                            PermissionSnapshot.map(authorized ? .authorized : .denied)
                        },
                        request: {
                            Issue.record("Unexpected permission request"); return nil
                        })
                },
                captureInventory: {
                    #expect(authorized)
                    return captureDevices()
                },
                collectCapture: { _, _, _, _ in
                    Issue.record("Unexpected solo capture")
                    throw IndependentCapture.Problem.cancelled
                })
            #expect(code == (authorized ? RunOutcome.invalid.exitCode : RunOutcome.pending.exitCode))
            #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
            #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("silent.json").path))
        }
    }
}

@Test func silentPlaybackChangedSelectionStopsBeforePanel() throws {
    let selected = captureDevices()
    let inventories = [Array(selected.prefix(1)), [selected[0], selected[0], selected[1]]]
    for devices in inventories {
        let store = try probeWorkerStore(command: "silent-playback-ab")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(
            store: store, now: Date.init, sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: { devices },
            collectCapture: { _, _, _, _ in
                Issue.record("Unexpected solo capture")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (devices.count == 1 ? RunOutcome.pending.exitCode : RunOutcome.invalid.exitCode))
        let result = try store.readResult()
        #expect(!result.limitations.joined().contains("A"))
        #expect(!result.limitations.joined().contains("B"))
        #expect(result.gates.values.allSatisfy { $0.status == .notTested })
    }
}

@Test func silentPlaybackCancellationAndDeadlinePrecedeInventory() throws {
    for command in ["silent-playback-ab", "silent-playback-ba"] {
        for expires in [false, true] {
            let store = try probeWorkerStore(command: command)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            var clock: TimeInterval = 0
            var released = false
            let code = try Worker.execute(
                store: store, now: Date.init, monotonic: { clock }, deadline: 10,
                sleep: { _ in }, acquire: { { released = true } }, collect: { Data() },
                collectPermission: { _, _, _ in
                    if expires { clock = 10 } else { try Controller.cancel(directory: store.directory) }
                    return PermissionSnapshot.map(.authorized)
                },
                captureInventory: {
                    Issue.record("Unexpected inventory"); return []
                })
            #expect(code == (expires ? RunOutcome.timedOut.exitCode : RunOutcome.cancelled.exitCode))
            #expect(released)
            #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
        }
    }
}

@Test func stagedCaptureRequiresPermissionAndDistinctBluetoothRoutes() throws {
    for authorized in [false, true] {
        let store = try probeWorkerStore(command: "capture-control-staged")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
            collect: { Data() }, collectPermission: { command, _, _ in
                try Worker.selectPermission(command: command, status: {
                    PermissionSnapshot.map(authorized ? .authorized : .notDetermined)
                }, request: { Issue.record("Unexpected prompt"); return nil })
            }, captureInventory: {
                #expect(authorized)
                return captureDevices()
            }, collectCapture: { _, _, _, _ in
                Issue.record("Fell back to solo capture")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (authorized ? 4 : 3))
        #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
    }
}

@Test func orderedStagedRejectsInvalidDurationsAndDoesNotPrompt() throws {
    for command in ["capture-control-staged-ab", "capture-control-staged-ba"] {
        let selection = Data(
            """
            {"schemaVersion":1,"a":{"inputUID":"A","outputUID":"A"},"b":{"inputUID":"B","outputUID":"B"}}
            """.utf8)
        for duration in [10.0, 59.0, 61.0] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            #expect(throws: RunContractError.self) {
                try RunStore.create(
                    directory: directory, command: command, selectionJSON: selection,
                    inventory: captureDevices(), build: Data(), durationSeconds: duration)
            }
        }
        for authorized in [false, true] {
            let store = try probeWorkerStore(command: command)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            let code = try Worker.execute(
                store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
                collect: { Data() },
                collectPermission: { command, _, _ in
                    try Worker.selectPermission(
                        command: command,
                        status: {
                            PermissionSnapshot.map(authorized ? .authorized : .notDetermined)
                        },
                        request: {
                            Issue.record("Unexpected prompt"); return nil
                        })
                },
                captureInventory: {
                    #expect(authorized)
                    return captureDevices()
                },
                collectCapture: { _, _, _, _ in
                    Issue.record("Unexpected solo capture")
                    throw IndependentCapture.Problem.cancelled
                })
            #expect(code == (authorized ? 4 : 3))
            #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
            #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("staged.json").path))
            let json = try ReportRenderer.json(directory: store.directory)
            let report = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
            #expect(report["command"] as? String == command)
            #expect(report["outcome"] as? String == (authorized ? "invalid" : "pending"))
            #expect(report["staged"] == nil)
        }
    }
}

@Test func orderedStagedCancellationAndDeadlinePrecedeInventory() throws {
    for command in ["capture-control-staged-ab", "capture-control-staged-ba"] {
        for expires in [false, true] {
            let store = try probeWorkerStore(command: command)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            var clock: TimeInterval = 0
            var released = false
            let code = try Worker.execute(
                store: store, now: Date.init, monotonic: { clock }, deadline: 10,
                sleep: { _ in }, acquire: { { released = true } }, collect: { Data() },
                collectPermission: { command, _, _ in
                    if expires { clock = 10 } else { try Controller.cancel(directory: store.directory) }
                    return try Worker.selectPermission(
                        command: command,
                        status: {
                            PermissionSnapshot.map(.authorized)
                        },
                        request: {
                            Issue.record("Unexpected prompt"); return nil
                        })
                },
                captureInventory: {
                    Issue.record("Unexpected inventory"); return []
                })
            #expect(code == (expires ? 124 : 130))
            #expect(released)
            #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
        }
    }
}

@Test func identityRequiresPermissionAndDistinctBluetoothRoutes() throws {
    for authorized in [false, true] {
        let store = try probeWorkerStore(command: "capture-control-identity")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
            collect: { Data() }, collectPermission: { command, _, _ in
                try Worker.selectPermission(command: command, status: {
                    PermissionSnapshot.map(authorized ? .authorized : .denied)
                }, request: { Issue.record("Unexpected prompt"); return nil })
            }, captureInventory: {
                #expect(authorized)
                return captureDevices()
            }, collectCapture: { _, _, _, _ in
                Issue.record("Unexpected solo capture")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (authorized ? 4 : 3))
        #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("staged.json").path))
    }
}

@Test func orderedStagedRejectsChangedSelectionBeforePanel() throws {
    for command in ["capture-control-staged-ab", "capture-control-staged-ba"] {
        for devices in [
            Array(captureDevices().prefix(1)),
            [captureDevices()[0], captureDevices()[0], captureDevices()[1]]
        ] {
            let store = try probeWorkerStore(command: command)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            let code = try Worker.execute(
                store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
                collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
                captureInventory: { devices },
                collectCapture: { _, _, _, _ in
                    Issue.record("Unexpected solo capture")
                    throw IndependentCapture.Problem.cancelled
                })
            #expect(code == (devices.count == 1 ? 3 : 4))
            #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("staged.json").path))
        }
    }
}

@Test func identityRejectsChangedSelectionBeforePanel() throws {
    for devices in [Array(captureDevices().prefix(1)),
                    [captureDevices()[0], captureDevices()[0], captureDevices()[1]]] {
        let store = try probeWorkerStore(command: "capture-control-identity")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
            collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: { devices }, collectCapture: { _, _, _, _ in
                Issue.record("Unexpected solo capture")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (devices.count == 1 ? 3 : 4))
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("staged.json").path))
    }
}

@Test func identityCancellationAndDeadlinePrecedeInventory() throws {
    for expires in [false, true] {
        let store = try probeWorkerStore(command: "capture-control-identity")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var clock: TimeInterval = 0
        var released = false
        let code = try Worker.execute(store: store, now: Date.init, monotonic: { clock }, deadline: 10,
            sleep: { _ in }, acquire: { { released = true } }, collect: { Data() },
            collectPermission: { _, _, _ in
                if expires { clock = 10 } else { try Controller.cancel(directory: store.directory) }
                return PermissionSnapshot.map(.authorized)
            }, captureInventory: { Issue.record("Unexpected inventory"); return [] })
        #expect(code == (expires ? 124 : 130))
        #expect(released)
    }
}

@Test func handoffRequiresPermissionAndBluetoothWithoutPrompting() throws {
    for authorized in [false, true] {
        let store = try probeWorkerStore(command: "capture-control-handoff")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
            collect: { Data() }, collectPermission: { command, _, _ in
                try Worker.selectPermission(command: command, status: {
                    PermissionSnapshot.map(authorized ? .authorized : .notDetermined)
                }, request: { Issue.record("Unexpected prompt"); return nil })
            }, captureInventory: {
                #expect(authorized)
                return captureDevices()
            })
        #expect(code == (authorized ? 4 : 3))
        #expect(try store.readResult().gates.values.allSatisfy { $0.status == .notTested })
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("handoff.json").path))
    }
}

@Test func captureControlDoesNotPromptForPermission() throws {
    let store = try probeWorkerStore(command: "capture-control-a")
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var called = false
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { command, _, _ in
            try Worker.selectPermission(command: command, status: { PermissionSnapshot.map(.notDetermined) },
                                        request: { Issue.record("Unexpected permission request"); return nil })
        }, captureInventory: { Issue.record("Unexpected inventory"); return [] },
        collectCapture: { _, _, _, _ in
            called = true
            throw IndependentCapture.Problem.cancelled
        })
    #expect(code == 3)
    #expect(!called)
}

@Test func captureControlSelectsFreshInputAndMapsMeasurements() throws {
    let measurements: [(UInt64, UInt64, Int32)] = [(0, 0, 2), (10, 0, 3), (10, 2, 0)]
    for (command, uid) in [("capture-control-a", "A"), ("capture-control-b", "B")] {
        for (frames, nonzero, expected) in measurements {
            let store = try probeWorkerStore(command: command)
            defer { try? FileManager.default.removeItem(at: store.directory) }
            var released = false
            let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: {
                {
                    #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("result.json").path))
                    released = true
                }
            }, collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: captureDevices, collectCapture: { selected, duration, progress, cancelled in
                #expect(selected == uid)
                #expect(duration == 10)
                #expect(!cancelled())
                try progress()
                return try captureReport(frames: frames, nonzero: nonzero)
            })
            #expect(code == expected)
            #expect(released)
            #expect(try store.readHeartbeat().sequence > 2)
            let saved = try JSONDecoder().decode(IndependentCaptureReport.self,
                from: Data(contentsOf: store.directory.appendingPathComponent("independent-capture.json")))
            #expect(saved.frames == frames)
        }
    }
}

@Test func captureControlMapsMissingAndInvalidSelection() throws {
    for (devices, expected) in [(Array(captureDevices().prefix(1)), Int32(3)),
                                 ([captureDevices()[0], captureDevices()[0], captureDevices()[1]], Int32(4))] {
        let store = try probeWorkerStore(command: "capture-control-b")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
            collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: { devices }, collectCapture: { _, _, _, _ in
                Issue.record("Unexpected capture")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == expected)
    }
}

@Test func captureControlHonorsCancellationAndDeadline() throws {
    for deadlineExpires in [false, true] {
        let store = try probeWorkerStore(command: "capture-control-a")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var clock: TimeInterval = 0
        let code = try Worker.execute(store: store, now: Date.init, monotonic: { clock }, deadline: 10,
            sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: captureDevices, collectCapture: { _, _, _, cancelled in
                if deadlineExpires { clock = 10 } else { try Controller.cancel(directory: store.directory) }
                #expect(cancelled())
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (deadlineExpires ? 124 : 130))
    }
}

private func aggregateWorkerReport(first: String = "A", synthetic: Bool = false,
                                   cleanup: Bool = true) -> AggregateReport {
    AggregateReport(outcome: cleanup ? .pending : .failed, synthetic: synthetic, limitations: [],
                    firstUID: first, secondUID: "B", finding: cleanup ? "silent-b" : "cleanup-failed",
                    microphoneIndependence: .notTested, windows: [], cleanupVerified: cleanup,
                    diagnostics: AggregateDiagnostics())
}

@Test func aggregatePermissionCancellationAndDeadline() throws {
    let denied = try probeWorkerStore(command: "capture-control-aggregate")
    defer { try? FileManager.default.removeItem(at: denied.directory) }
    let deniedCode = try Worker.execute(store: denied, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { command, _, _ in
            try Worker.selectPermission(command: command, status: { PermissionSnapshot.map(.denied) },
                                        request: { Issue.record("Unexpected prompt"); return nil })
        }, captureInventory: { Issue.record("Unexpected inventory"); return [] })
    #expect(deniedCode == 3)
    for expires in [false, true] {
        let store = try probeWorkerStore(command: "capture-control-aggregate")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var clock: TimeInterval = 0
        let code = try Worker.execute(store: store, now: Date.init, monotonic: { clock }, deadline: 10,
            sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: captureDevices, collectAggregate: { first, second, event, cancelled in
                #expect(first.uid == "A" && second.uid == "B")
                try event("window", "capturing")
                if expires { clock = 10 } else { try Controller.cancel(directory: store.directory) }
                #expect(cancelled())
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (expires ? 124 : 130))
        #expect(try store.readHeartbeat().sequence > 2)
    }
}

@Test func aggregateWorkerRejectsIdentityAndSavesPending() throws {
    for (first, synthetic, valid) in [("A", false, true), ("wrong", false, false), ("A", true, false)] {
        let store = try probeWorkerStore(command: "capture-control-aggregate")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let run = {
            try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
                collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
                captureInventory: captureDevices, collectAggregate: { _, _, _, _ in
                    aggregateWorkerReport(first: first, synthetic: synthetic)
                })
        }
        if valid {
            #expect(try run() == 3)
            let saved = try JSONDecoder().decode(AggregateReport.self,
                from: Data(contentsOf: store.directory.appendingPathComponent("aggregate.json")))
            #expect(saved.finding == "silent-b")
        } else {
            #expect(throws: RunContractError.invalidIdentity) { try run() }
        }
    }
}

@Test func aggregateRejectsChangedInventory() throws {
    for (devices, expected) in [(Array(captureDevices().prefix(1)), Int32(3)),
                                 ([captureDevices()[0], captureDevices()[0], captureDevices()[1]], Int32(4))] {
        let store = try probeWorkerStore(command: "capture-control-aggregate")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
            collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: { devices }, collectAggregate: { _, _, _, _ in
                Issue.record("Unexpected capture")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == expected)
    }
}

@Test func aggregateCleanupFailureSurvivesCancellation() throws {
    let store = try probeWorkerStore(command: "capture-control-aggregate")
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: captureDevices, collectAggregate: { _, _, _, _ in
            try Controller.cancel(directory: store.directory)
            return aggregateWorkerReport(cleanup: false)
        })
    #expect(code == 2)
    let saved = try JSONDecoder().decode(AggregateReport.self,
        from: Data(contentsOf: store.directory.appendingPathComponent("aggregate.json")))
    #expect(!saved.cleanupVerified)
}

@Test func transitionCapturePermissionAndCancellation() throws {
    let denied = try probeWorkerStore(command: "capture-control-transition")
    defer { try? FileManager.default.removeItem(at: denied.directory) }
    let deniedCode = try Worker.execute(store: denied, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { command, _, _ in
            try Worker.selectPermission(command: command, status: { PermissionSnapshot.map(.denied) },
                                        request: { Issue.record("Unexpected prompt"); return nil })
        }, captureInventory: { Issue.record("Unexpected inventory"); return [] })
    #expect(deniedCode == 3)
    for expires in [false, true] {
        let store = try probeWorkerStore(command: "capture-control-transition")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var clock: TimeInterval = 0
        let code = try Worker.execute(store: store, now: Date.init, monotonic: { clock }, deadline: 10,
            sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: captureDevices, collectTransition: { first, second, duration, event, cancelled in
                #expect(first == "A" && second == "B" && duration == 10)
                try event("window", "capturing")
                if expires { clock = 10 } else { try Controller.cancel(directory: store.directory) }
                #expect(cancelled())
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (expires ? 124 : 130))
        #expect(try store.readHeartbeat().sequence > 2)
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("transition.json").path))
    }
}

@Test func transitionCapturePersistsPendingEvidence() throws {
    let store = try probeWorkerStore(command: "capture-control-transition")
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let report = try JSONDecoder().decode(TransitionReport.self, from: Data("""
        {"outcome":"pending","synthetic":false,"limitations":["Silent baseline"],"stages":[],
         "finding":"silent-baseline","firstUID":"A","secondUID":"B","microphoneIndependence":"NOT_TESTED"}
        """.utf8))
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: captureDevices, collectTransition: { _, _, _, _, _ in report })
    #expect(code == 3)
    let saved = try JSONDecoder().decode(TransitionReport.self,
        from: Data(contentsOf: store.directory.appendingPathComponent("transition.json")))
    #expect(saved.finding == "silent-baseline")
    #expect(try store.readResult().outcome == .pending)
}

@Test func dualCaptureDenialDoesNotPromptOrInspectDevices() throws {
    let store = try probeWorkerStore(command: "capture-control-both")
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { command, _, _ in
            try Worker.selectPermission(command: command, status: { PermissionSnapshot.map(.denied) },
                                        request: { Issue.record("Unexpected prompt"); return nil })
        }, captureInventory: { Issue.record("Unexpected inventory"); return [] },
        collectDual: { _, _, _, _, _ in
            Issue.record("Unexpected capture")
            throw IndependentCapture.Problem.cancelled
        })
    #expect(code == 3)
    #expect(try store.readResult().outcome == .pending)
}

@Test func dualCaptureHonorsCancellationAndDeadline() throws {
    for expires in [false, true] {
        let store = try probeWorkerStore(command: "capture-control-both")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        var clock: TimeInterval = 0
        let code = try Worker.execute(store: store, now: Date.init, monotonic: { clock }, deadline: 10,
            sleep: { _ in }, acquire: { {} }, collect: { Data() },
            collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: captureDevices, collectDual: { first, second, duration, event, cancelled in
                #expect(first == "A")
                #expect(second == "B")
                #expect(duration == 10)
                try event("window", "capturing")
                if expires { clock = 10 } else { try Controller.cancel(directory: store.directory) }
                #expect(cancelled())
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == (expires ? 124 : 130))
        #expect(try store.readHeartbeat().sequence > 2)
    }
}

@Test func dualCaptureRejectsChangedInventory() throws {
    for (devices, expected) in [(Array(captureDevices().prefix(1)), Int32(3)),
                                 ([captureDevices()[0], captureDevices()[0], captureDevices()[1]], Int32(4))] {
        let store = try probeWorkerStore(command: "capture-control-both")
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
            collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
            captureInventory: { devices }, collectDual: { _, _, _, _, _ in
                Issue.record("Unexpected capture")
                throw IndependentCapture.Problem.cancelled
            })
        #expect(code == expected)
    }
}

@Test func dualCapturePersistsScopedReport() throws {
    let store = try probeWorkerStore(command: "capture-control-both")
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let report = try JSONDecoder().decode(DualCaptureReport.self, from: Data(
        #"{"outcome":"pending","limitations":["Identity not tested"],"orders":[],"synthetic":false,"microphoneIndependence":"NOT_TESTED"}"#.utf8))
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        captureInventory: captureDevices, collectDual: { _, _, _, _, _ in report })
    #expect(code == 3)
    let saved = try JSONDecoder().decode(DualCaptureReport.self,
        from: Data(contentsOf: store.directory.appendingPathComponent("dual-capture.json")))
    #expect(saved.limitations == ["Identity not tested"])
    #expect(!saved.synthetic)
    #expect(try store.readResult().limitations == ["Identity not tested"])
}

@Test func dualCaptureDurationAndBudgetAreBounded() throws {
    let selection = Data(#"{"schemaVersion":1,"a":{"inputUID":"A","outputUID":"A"},"b":{"inputUID":"B","outputUID":"B"}}"#.utf8)
    for duration in [0.0, 0.5, 60.1, Double.infinity] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(throws: RunContractError.invalidDuration) {
            try RunStore.create(directory: directory, command: "capture-control-both", selectionJSON: selection,
                                inventory: captureDevices(), build: Data(), durationSeconds: duration)
        }
    }
    for duration in [1.0, 60.0] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = Date()
        let store = try RunStore.create(directory: directory, command: "capture-control-both",
                                        selectionJSON: selection, inventory: captureDevices(),
                                        build: Data(), durationSeconds: duration)
        #expect(store.request.deadline.timeIntervalSince(start) >= 2 * duration + 60)
    }
}

@Test func probePermissionPendingPreventsCapture() throws {
    let store = try probeWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var called = false
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { command, _, _ in
            try Worker.selectPermission(command: command, status: { PermissionSnapshot.map(.notDetermined) },
                                        request: { Issue.record("Unexpected permission request"); return nil })
        }, collectProbe: { _, _, _, _ in
            called = true
            throw InputProbe.Problem.cancelled
        })
    #expect(code == 3)
    #expect(!called)
    #expect(try store.readResult().outcome == .pending)
}

@Test func probeCancellationStopsCaptureAndReportsCancelled() throws {
    let store = try probeWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        collectProbe: { _, _, _, cancelled in
            try Controller.cancel(directory: store.directory)
            #expect(cancelled())
            throw InputProbe.Problem.cancelled
        })
    #expect(code == 130)
    #expect(try store.readResult().outcome == .cancelled)
}

@Test func probeDeadlineCancelsCapture() throws {
    let store = try probeWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var clock: TimeInterval = 0
    let code = try Worker.execute(store: store, now: Date.init, monotonic: { clock }, deadline: 10,
        sleep: { _ in }, acquire: { {} }, collect: { Data() },
        collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        collectProbe: { _, _, _, cancelled in
            clock = 10
            #expect(cancelled())
            throw InputProbe.Problem.cancelled
        })
    #expect(code == 124)
    #expect(try store.readResult().outcome == .timedOut)
}

@Test func probePersistsScopedReport() throws {
    let store = try probeWorkerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: { {} },
        collect: { Data() }, collectPermission: { _, _, _ in PermissionSnapshot.map(.authorized) },
        collectProbe: { _, _, onEvent, _ in
            try onEvent("progress", "input")
            return InputProbeReport(stages: [],
                inputTransport: GateEvidence(status: .pass, reason: "input only", kind: .automaticMeasurement),
                microphoneIndependence: .notTested, outputs: .notTested,
                missingHardware: [], firstFailingTransition: nil)
        })
    #expect(code == 0)
    let report = try JSONDecoder().decode(InputProbeReport.self,
        from: Data(contentsOf: store.directory.appendingPathComponent("probe.json")))
    #expect(report.inputTransport.status == .pass)
    #expect(report.microphoneIndependence.status == .notTested)
    #expect(report.outputs.status == .notTested)
    let snapshots = try JSONDecoder().decode([InputProbeSnapshot].self,
        from: Data(contentsOf: store.directory.appendingPathComponent("snapshots.json")))
    #expect(snapshots.isEmpty)
    #expect(try store.readHeartbeat().sequence > 2)
}

@Test func probeOutcomeIsScopedToInputTransport() {
    for (status, outcome) in [(GateStatus.pass, RunOutcome.passed), (.fail, .failed),
                              (.inconclusive, .pending), (.notTested, .pending)] {
        let report = InputProbeReport(stages: [],
            inputTransport: GateEvidence(status: status, reason: "input", kind: .automaticMeasurement),
            microphoneIndependence: .notTested, outputs: .notTested,
            missingHardware: [], firstFailingTransition: nil)
        #expect(Worker.probeOutcome(report) == outcome)
    }
}

@Test func workerWaitsForLeaseHandoffBeyondOneSecond() throws {
    let store = try workerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var clock: TimeInterval = 0
    var released = false
    let code = try Worker.execute(store: store, now: Date.init, monotonic: { clock },
                                  sleep: { clock += $0 }, acquire: {
        if clock < 1.5 { throw HardwareLease.Problem.busy }
        return {
            #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("result.json").path))
            released = true
        }
    }, collect: { Data("{}".utf8) })
    #expect(code == 0)
    #expect(released)
    #expect(try store.readResult().outcome == .passed)
}

@Test func cancellationDuringStartupReleasesLeaseBeforeCollection() throws {
    let store = try workerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var released = false
    var collected = false
    let code = try Worker.execute(store: store, now: Date.init, sleep: { _ in }, acquire: {
        try Controller.cancel(directory: store.directory)
        return {
            #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("result.json").path))
            released = true
        }
    }, collect: { collected = true; return Data() })
    #expect(code == 130)
    #expect(released)
    #expect(!collected)
    #expect(try store.readResult().outcome == .cancelled)
}

@Test func workerDeadlineExpiresWithoutController() throws {
    let store = try workerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let wallClock = store.request.deadline.addingTimeInterval(-0.2)
    var clock: TimeInterval = 0
    var released = false
    let code = try Worker.execute(store: store, now: { wallClock }, monotonic: { clock }, sleep: { clock += $0 },
                                  acquire: { { released = true } }, collect: { Data("{}".utf8) })
    #expect(code == 124)
    #expect(released)
    #expect(try store.readResult().outcome == .timedOut)
}

@Test func workerLeaseWaitHonorsMonotonicDeadlineDespiteWallClockChange() throws {
    let store = try workerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var wallClock = store.request.deadline.addingTimeInterval(-0.2)
    var clock: TimeInterval = 0
    var collected = false
    let code = try Worker.execute(store: store, now: { wallClock }, monotonic: { clock }, sleep: {
        clock += $0
        wallClock.addTimeInterval(-3600)
    }, acquire: { throw HardwareLease.Problem.busy },
       collect: { collected = true; return Data() })
    #expect(code == 124)
    #expect(!collected)
    #expect(try store.readResult().outcome == .timedOut)
}

@Test func cancellationWithWrongTokenDoesNotStopWorker() throws {
    let store = try workerStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let cancellation = Cancellation(runID: store.request.runID, token: "wrong")
    try JSONEncoder().encode(cancellation).write(to: store.directory.appendingPathComponent("cancel.json"))
    var clock: TimeInterval = 0
    let code = try Worker.execute(store: store, now: Date.init, monotonic: { clock }, sleep: { clock += $0 },
                                  acquire: { {} }, collect: { Data("{}".utf8) })
    #expect(code == 0)
    #expect(try store.readResult().outcome == .passed)
}

@Test func cancellationRejectsModifiedRequest() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try RunStore.create(directory: directory, command: "doctor", selectionJSON: nil,
                            inventory: nil, build: Data("build".utf8), durationSeconds: 1)
    let path = directory.appendingPathComponent("request.json")
    var data = try Data(contentsOf: path)
    data.append(0x20)
    try data.write(to: path)
    #expect(throws: RunContractError.invalidIdentity) { try Controller.cancel(directory: directory) }
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("cancel.json").path))
}
