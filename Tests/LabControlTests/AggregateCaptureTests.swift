import CoreAudio
import RealtimeCore
import Testing
@testable import LabControl

private final class AggregateRig: AggregateHardware, AggregateIO, AggregateInput {
    enum Mode {
        case normal, silentA, silentB, silentBoth, dropout, stalled, startupFailure, cannotCreate
        case notReady, changedOrder, changedRate, changedDefault, removalFailed, lateRemoval
    }
    let mode: Mode
    var time = 0.0
    var actions: [String] = []
    var createdUID: String?
    var destroyedIDs: [UInt32] = []
    var running = false
    var removedAt: Double?
    let first = Endpoint(uid: "first", deviceID: 2, name: "A", transport: 0, inputChannels: 1, outputChannels: 0)
    let second = Endpoint(uid: "second", deviceID: 3, name: "B", transport: 0, inputChannels: 1, outputChannels: 0)

    init(_ mode: Mode) { self.mode = mode }
    func now() -> Double { time }
    func sleep(_ seconds: Double) { time += seconds }

    func environment() -> AggregateEnvironment {
        var uids = [first.uid, second.uid]
        if let createdUID, removedAt == nil || (mode == .lateRemoval && time - (removedAt ?? 0) < 0.1) {
            uids.append(createdUID)
        }
        return AggregateEnvironment(deviceUIDs: uids, defaultInput: mode == .changedDefault && removedAt != nil ? 3 : 2,
                                    defaultOutput: 4, systemOutput: 5)
    }

    func create(uid: String, first: Endpoint, second: Endpoint) throws -> UInt32 {
        if mode == .cannotCreate { throw AggregateIssue("creation error") }
        createdUID = uid
        actions.append("create")
        return 42
    }

    func layout(deviceID: UInt32) throws -> AggregateLayout {
        if mode == .notReady { throw AggregateIssue("not ready") }
        let order = mode == .changedOrder && running ? [first.uid, second.uid] : [second.uid, first.uid]
        return AggregateLayout(deviceID: deviceID, activeUIDs: order, mainUID: second.uid,
                               driftCompensation: [false, true], inputChannels: [1, 1], inputRates: [16_000, 24_000],
                               nominalRate: mode == .changedRate && time >= 1 ? 24_000 : 16_000)
    }

    func destroy(deviceID: UInt32) throws {
        actions.append("destroy")
        destroyedIDs.append(deviceID)
        if mode == .removalFailed { throw AggregateIssue("removal failed") }
        removedAt = time
    }

    func open(deviceID: UInt32) -> any AggregateInput { self }
    func start(rate: Double) throws {
        actions.append("start")
        if mode == .startupFailure { throw AggregateIssue("startup failed") }
        running = true
    }
    func close() { actions.append("close"); running = false }

    func snapshot() -> LabCapturePairSnapshot {
        let blocks = UInt64((time * 100).rounded())
        var pair = LabCapturePairSnapshot()
        pair.valid = 1
        pair.buffers = mode == .stalled ? min(50, blocks) : blocks
        pair.frames = pair.buffers * 160
        pair.first_nonzero = mode == .silentB || mode == .silentBoth ? 0 : pair.frames
        if mode == .dropout { pair.first_nonzero = min(pair.frames, 56_000) }
        pair.second_nonzero = mode == .silentA || mode == .silentBoth ? 0 : pair.frames
        pair.first_sum_squares = Double(pair.first_nonzero) * 0.0625
        pair.second_sum_squares = Double(pair.second_nonzero) * 0.25
        return pair
    }

    func run() throws -> AggregateReport {
        try AggregateCapture.run(first: first, second: second, hardware: self, io: self,
                                 onEvent: { _, _ in }, cancelled: { false })
    }
}

@Test func aggregateReadsDriftFromCompositionInChannelOrder() throws {
    let order = ["clock", "other"]
    let entries: [[String: Any]] = [
        [kAudioSubDeviceUIDKey: "other", kAudioSubDeviceDriftCompensationKey: 1],
        [kAudioSubDeviceUIDKey: "clock"]
    ]
    let settings = try LiveAggregateHardware.driftSettings(entries, order: order)
    #expect(settings == [nil, true])
    #expect(throws: AggregateIssue.self) {
        try LiveAggregateHardware.driftSettings([entries[0], entries[0]], order: order)
    }
}

@Test func aggregateMapsClockChannelToBWithoutClaimingIdentity() throws {
    let rig = AggregateRig(.normal)
    let report = try rig.run()
    #expect(report.outcome == .pending && report.synthetic && report.finding == "both-active")
    #expect(report.microphoneIndependence == .notTested)
    #expect(report.windows.last?.endSeconds == 10 && report.windows.count == 40)
    #expect(report.windows.allSatisfy { $0.first.uid == "first" && $0.first.rms == 0.5 })
    #expect(report.windows.allSatisfy { $0.second.uid == "second" && $0.second.rms == 0.25 })
    #expect(report.cleanupVerified && rig.actions == ["create", "start", "close", "destroy"])
    #expect(rig.destroyedIDs == [42])
}

@Test func aggregateDoesNotMistakeSilenceForTransportLoss() throws {
    for (mode, expected) in [(AggregateRig.Mode.silentA, "silent-a"), (.silentB, "silent-b"),
                             (.silentBoth, "silent-both"), (.dropout, "intermittent")] {
        let report = try AggregateRig(mode).run()
        #expect(report.finding == expected && report.outcome == .pending && report.cleanupVerified)
        #expect(report.windows.allSatisfy { $0.first.frames == 4000 && $0.second.frames == 4000 })
    }
}

@Test func aggregateFailsClosedOnStallAndCompositionChanges() throws {
    for mode in [AggregateRig.Mode.changedOrder, .changedRate, .stalled, .startupFailure, .notReady, .cannotCreate] {
        let rig = AggregateRig(mode)
        let report = try rig.run()
        #expect(report.finding == "capture-failed" && report.outcome == .failed && report.cleanupVerified)
        #expect(rig.destroyedIDs == (mode == .cannotCreate ? [] : [42]))
        if mode == .changedOrder { #expect(report.windows.isEmpty) }
        if mode == .changedRate { #expect(report.windows.count == 4) }
        if mode == .notReady { #expect(rig.time < 2.1 && !rig.actions.contains("start")) }
        if mode == .startupFailure { #expect(rig.actions.suffix(2) == ["close", "destroy"]) }
    }
}

@Test func aggregateVerifiesActualRemovalAndDefaults() throws {
    for mode in [AggregateRig.Mode.changedDefault, .removalFailed] {
        let report = try AggregateRig(mode).run()
        #expect(!report.cleanupVerified && report.outcome == .failed && report.finding == "cleanup-failed")
    }
    let late = AggregateRig(.lateRemoval)
    #expect(try late.run().cleanupVerified)
    #expect(late.destroyedIDs == [42])
}

@Test func aggregateStopsBeforeRemovalOnCancellationOrProgressError() {
    for cancel in [true, false] {
        let rig = AggregateRig(.normal)
        #expect(throws: (any Error).self) {
            try AggregateCapture.run(first: rig.first, second: rig.second, hardware: rig, io: rig, onEvent: { _, _ in
                if !cancel && rig.time >= 1 { throw AggregateIssue("progress failed") }
            }, cancelled: { cancel && rig.time >= 1 })
        }
        #expect(!rig.running && rig.actions == ["create", "start", "close", "destroy"])
        #expect(rig.time < 2)
    }
}
