import CoreAudio
import Foundation
import Testing
@testable import LabControl

@Suite struct RecordingGateTests {
    private let runID = "D51B8DF6-A8EA-460F-BCC2-0274216C7042"

    private func line(_ phase: String, _ fields: [String: Any] = [:], time: Double = 100) throws -> String {
        var object: [String: Any] = ["id": runID, "pid": 123, "t": time, "phase": phase]
        object.merge(fields) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return "R32 " + String(decoding: data, as: UTF8.self)
    }

    private var checkpoint: [String: Any] {
        ["inputMatch": true, "outputMatch": true, "strict": true, "rate": 48000,
         "supported": "absent", "enabled": "true", "hfpLabel": false]
    }

    private func start(_ wire: inout RecordingWire) throws {
        try wire.accept(line("permission", ["granted": true]), now: 100)
        try wire.accept(line("active", checkpoint), now: 100)
    }

    private func finish(_ wire: inout RecordingWire, nonzero: Int) throws {
        try wire.accept(line("first", checkpoint), now: 100)
        try wire.accept(line("window", ["index": 0, "frames": 10, "nonzero": nonzero,
                                        "channels": 2, "rate": 48000]), now: 100)
        try wire.accept(line("steady", checkpoint), now: 100)
        try wire.accept(line("end", ["deactivated": true, "complete": true,
                                     "reason": "complete", "seconds": 3]), now: 100)
    }

    @Test func captureCompletionIncludesSilentWindowsWithoutClaimingSignal() throws {
        var wire = RecordingWire(id: runID, authorize: false, launched: 100)
        try start(&wire)
        try finish(&wire, nonzero: 0)
        #expect(wire.ended)
        #expect(!wire.signal)
        #expect(throws: RunContractError.invalidIdentity) { try wire.accept(line("end"), now: 100) }
    }

    @Test func signalAndOrderedCheckpoints() throws {
        var wire = RecordingWire(id: runID, authorize: false, launched: 100)
        try start(&wire)
        try finish(&wire, nonzero: 1)
        #expect(wire.ended)
        #expect(wire.signal)
    }

    @Test func rejectsStaleWrongIdentityAndPrematureCompletion() throws {
        var stale = RecordingWire(id: runID, authorize: false, launched: 100)
        #expect(throws: RunContractError.invalidIdentity) {
            try stale.accept(line("permission", ["granted": true], time: 98), now: 100)
        }
        var wrong = RecordingWire(id: runID, authorize: false, launched: 100)
        #expect(throws: RunContractError.invalidIdentity) {
            try wrong.accept(line("permission", ["id": "other", "granted": true]), now: 100)
        }
        var premature = RecordingWire(id: runID, authorize: false, launched: 100)
        try start(&premature)
        #expect(throws: RunContractError.invalidIdentity) {
            try premature.accept(line("end", ["deactivated": true, "complete": true,
                                               "reason": "complete", "seconds": 3]), now: 100)
        }
    }

    @Test func rejectsRouteMismatchUnknownFlagsAndInvalidWindow() throws {
        for fields in [checkpoint.merging(["inputMatch": false]) { _, new in new },
                       checkpoint.merging(["outputMatch": false]) { _, new in new },
                       checkpoint.merging(["strict": false]) { _, new in new },
                       checkpoint.merging(["supported": "unknown"]) { _, new in new }] {
            var wire = RecordingWire(id: runID, authorize: false, launched: 100)
            try wire.accept(line("permission", ["granted": true]), now: 100)
            #expect(throws: RunContractError.invalidIdentity) { try wire.accept(line("active", fields), now: 100) }
        }
        var wire = RecordingWire(id: runID, authorize: false, launched: 100)
        try start(&wire)
        #expect(throws: RunContractError.invalidIdentity) {
            try wire.accept(line("window", ["index": 1, "frames": 1, "nonzero": 3,
                                            "channels": 2, "rate": 48000]), now: 100)
        }
    }

    @Test func deniedCaptureCompletesWithoutActivation() throws {
        var wire = RecordingWire(id: runID, authorize: false, launched: 100)
        try wire.accept(line("permission", ["granted": false]), now: 100)
        #expect(throws: RunContractError.invalidIdentity) { try wire.accept(line("active", checkpoint), now: 100) }
        try wire.accept(line("end", ["deactivated": true, "complete": false,
                                     "reason": "permission_denied", "seconds": 0]), now: 100)
        #expect(wire.ended)
        #expect(!wire.granted)
    }

    @Test func permissionOnlyRequiresVerifiedEvent() throws {
        var wire = RecordingWire(id: runID, authorize: false, launched: 100)
        wire.permissionOnly = true
        try wire.accept(line("permission", ["granted": true]), now: 100)
        #expect(!wire.ended)
        #expect(throws: RunContractError.invalidIdentity) { try wire.accept(line("active", checkpoint), now: 100) }
        try wire.accept(line("verified"), now: 100)
        #expect(wire.ended)
        #expect(throws: RunContractError.invalidIdentity) { try wire.accept(line("verified"), now: 100) }
        var denied = RecordingWire(id: runID, authorize: false, launched: 100)
        denied.permissionOnly = true
        try denied.accept(line("permission", ["granted": false]), now: 100)
        #expect(denied.ended && !denied.granted)
    }

    @Test func handshakeRequiresEveryGuard() {
        #expect(RecordingGate.handshakeReady(granted: true, identityMatched: true, idle: true,
                                              cancelled: false, alreadySent: false))
        #expect(!RecordingGate.handshakeReady(granted: false, identityMatched: true, idle: true,
                                               cancelled: false, alreadySent: false))
        #expect(!RecordingGate.handshakeReady(granted: true, identityMatched: false, idle: true,
                                               cancelled: false, alreadySent: false))
        #expect(!RecordingGate.handshakeReady(granted: true, identityMatched: true, idle: false,
                                               cancelled: false, alreadySent: false))
        #expect(!RecordingGate.handshakeReady(granted: true, identityMatched: true, idle: true,
                                               cancelled: true, alreadySent: false))
        #expect(!RecordingGate.handshakeReady(granted: true, identityMatched: true, idle: true,
                                               cancelled: false, alreadySent: true))
    }

    @Test func relocatedImageRequiresExactBuildBytes() {
        let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        #expect(RecordingGate.matchesBuild(Data("abc".utf8), expectedHash: expected))
        #expect(!RecordingGate.matchesBuild(Data("abd".utf8), expectedHash: expected))
    }

    @Test func authorizationIsOnePermissionEventOnly() throws {
        var wire = RecordingWire(id: runID, authorize: true, launched: 100)
        try wire.accept(line("permission", ["granted": false]), now: 100)
        #expect(wire.ended)
        #expect(!wire.granted)
        #expect(throws: RunContractError.invalidIdentity) { try wire.accept(line("active", checkpoint), now: 100) }
    }

    @Test func routeAndDefaultGuards() {
        func endpoint(_ uid: String, _ id: UInt32, _ transport: UInt32 = kAudioDeviceTransportTypeBluetooth) -> Endpoint {
            Endpoint(uid: uid, deviceID: id, name: "headset", transport: transport, inputChannels: 1, outputChannels: 1)
        }
        let input = endpoint("input", 1)
        let output = endpoint("output", 2)
        let routes = ["aInput": input, "aOutput": output,
                      "bInput": endpoint("bInput", 3), "bOutput": endpoint("bOutput", 4)]
        #expect(RecordingGate.sameRoutes(routes, routes))
        var changed = routes
        changed["bOutput"] = endpoint("bOutput", 5)
        #expect(!RecordingGate.sameRoutes(routes, changed))
        changed["bOutput"] = endpoint("bOutput", 4, kAudioDeviceTransportTypeBuiltIn)
        #expect(!RecordingGate.sameRoutes(routes, changed))
        changed.removeValue(forKey: "bOutput")
        #expect(!RecordingGate.sameRoutes(routes, changed))
        #expect(RecordingGate.defaultsMatch(AudioDefaults(input: 1, output: 2, systemOutput: 4),
                                            input: input, output: output))
        #expect(!RecordingGate.defaultsMatch(AudioDefaults(input: 2, output: 2, systemOutput: 4),
                                             input: input, output: output))
    }
}
