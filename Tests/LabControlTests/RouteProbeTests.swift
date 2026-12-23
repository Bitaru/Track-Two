import ConversationCore
import CoreAudio
import Testing

@testable import LabControl

private enum RouteTestFailure: Error { case read }

private func routeDevice(
    _ uid: String, _ id: UInt32, input: Int = 1, output: Int = 1,
    transport: UInt32 = kAudioDeviceTransportTypeBluetooth
) -> Endpoint {
    Endpoint(
        uid: uid, deviceID: id, name: "", transport: transport,
        inputChannels: input, outputChannels: output)
}

private let routeDuplexSelection = Selection(
    schemaVersion: 1, participantA: .init(inputUID: "A", outputUID: "A"),
    participantB: .init(inputUID: "B", outputUID: "B"))
private let routeSplitSelection = Selection(
    schemaVersion: 1, participantA: .init(inputUID: "AI", outputUID: "AO"),
    participantB: .init(inputUID: "BI", outputUID: "BO"))

private func routeProbe(
    devices: [Endpoint], translations: [String: UInt32], identities: [UInt32: String],
    hiddenIDs: Set<UInt32> = [], failedIdle: Set<UInt32> = [],
    profiles: [UInt32: UInt32] = [:], defaultID: UInt32? = nil
) -> RouteProbe {
    RouteProbe(
        list: { devices }, translate: { translations[$0] },
        uid: { id in
            guard let value = identities[id] else { throw RouteTestFailure.read }
            return value
        },
        hidden: { hiddenIDs.contains($0) },
        idle: { endpoint in
            if failedIdle.contains(endpoint.deviceID) { throw RouteTestFailure.read }
            return true
        },
        profile: { id in
            guard let value = profiles[id] else { throw RouteTestFailure.read }
            return value
        },
        defaultOutput: {
            guard let defaultID else { throw RouteTestFailure.read }
            return defaultID
        })
}

@Test func t50RouteHiddenAndVisibleDuplex() {
    var idleReads: [UInt32] = []
    let deviceB = routeDevice("B", 2, input: 2, output: 2)
    let probe = RouteProbe(
        list: { [deviceB] }, translate: { $0 == "A" ? 1 : 2 },
        uid: { $0 == 1 ? "A" : "B" }, hidden: { $0 == 1 },
        idle: {
            idleReads.append($0.deviceID)
            return true
        },
        profile: { _ in 0x7461_636c }, defaultOutput: { 2 })
    let snapshot = probe.sample(routeDuplexSelection)
    #expect(snapshot.aInput.state == .hidden)
    #expect(snapshot.aOutput.state == .hidden)
    #expect(snapshot.bInput.state == .visible)
    #expect(snapshot.bOutput.state == .visible)
    #expect(snapshot.bProfile == .media)
    #expect(snapshot.bIsDefaultOutput == true)
    #expect(idleReads == [2])
    #expect(!snapshot.ready)
}

@Test func t50RouteAbsentAndReadFailuresRemainDistinct() {
    let deviceB = routeDevice("B", 2)
    let absent = routeProbe(devices: [deviceB], translations: ["B": 2], identities: [2: "B"])
        .sample(routeDuplexSelection)
    #expect(absent.aInput.state == .absent)
    #expect(absent.bInput.state == .visible)
    let failed = RouteProbe(
        list: { [deviceB] },
        translate: { uid in
            if uid == "A" { throw RouteTestFailure.read }
            return 2
        }, uid: { _ in "B" }, hidden: { _ in false }, idle: { _ in true },
        profile: { _ in 0x7461_636c }, defaultOutput: { throw RouteTestFailure.read }
    )
    .sample(routeDuplexSelection)
    #expect(failed.aInput.state == .unknown)
    #expect(failed.bInput.state == .visible)
    #expect(failed.bIsDefaultOutput == nil)
    let listFailure = RouteProbe(
        list: { throw RouteTestFailure.read }, translate: { _ in nil }, uid: { _ in "" },
        hidden: { _ in false }, idle: { _ in true }, profile: { _ in 0 }, defaultOutput: { 0 }
    )
    .sample(routeDuplexSelection)
    #expect(listFailure.aInput.state == .unknown)
    #expect(listFailure.bOutput.state == .unknown)
}

@Test func t50RouteRejectsConflictingIdentityAndInventory() {
    let deviceA = routeDevice("A", 1)
    let deviceB = routeDevice("B", 2)
    let stale = routeProbe(
        devices: [deviceA, deviceB], translations: ["A": 1, "B": 2],
        identities: [1: "other", 2: "B"]
    ).sample(routeDuplexSelection)
    #expect(stale.aInput.state == .unknown)
    #expect(stale.bInput.state == .visible)
    let conflict = routeProbe(
        devices: [deviceB], translations: ["A": 2, "B": 2],
        identities: [2: "A"], hiddenIDs: [2]
    ).sample(routeDuplexSelection)
    #expect(conflict.aInput.state == .unknown)
    let duplicate = routeProbe(
        devices: [deviceA, routeDevice("A", 3), deviceB],
        translations: ["A": 1, "B": 2], identities: [1: "A", 2: "B"]
    )
    .sample(routeDuplexSelection)
    #expect(duplicate.aInput.state == .unknown)
    #expect(duplicate.bInput.state == .visible)
    let contradictory = routeProbe(devices: [deviceA, deviceB], translations: ["B": 2], identities: [2: "B"])
        .sample(routeDuplexSelection)
    #expect(contradictory.aInput.state == .unknown)
}

@Test func t50RouteSplitDirectionsAndTransport() {
    let devices = [
        routeDevice("AI", 1, input: 2, output: 0),
        routeDevice("AO", 2, input: 0, output: 2),
        routeDevice("BI", 3, input: 1, output: 0),
        routeDevice("BO", 4, input: 0, output: 1)
    ]
    let translations: [String: UInt32] = ["AI": 1, "AO": 2, "BI": 3, "BO": 4]
    let identities: [UInt32: String] = [1: "AI", 2: "AO", 3: "BI", 4: "BO"]
    let snapshot = routeProbe(
        devices: devices, translations: translations, identities: identities,
        profiles: [2: 0x7461_636c, 4: 0x7473_636f], defaultID: 1
    )
    .sample(routeSplitSelection)
    #expect(snapshot.ready)
    #expect(snapshot.aProfile == .media)
    #expect(snapshot.bProfile == .voice)
    #expect(snapshot.bIsDefaultOutput == false)
    let swapped = Selection(
        schemaVersion: 1, participantA: .init(inputUID: "AO", outputUID: "AI"),
        participantB: routeSplitSelection.participantB)
    let wrong = routeProbe(devices: devices, translations: translations, identities: identities)
        .sample(swapped)
    #expect(wrong.aInput.state == .unknown)
    #expect(wrong.aOutput.state == .unknown)
    #expect(wrong.bInput.state == .visible)
    let nonBluetooth = routeDevice("AI", 1, transport: 0)
    let badTransport = routeProbe(
        devices: [nonBluetooth] + devices.dropFirst(),
        translations: translations, identities: identities
    )
    .sample(routeSplitSelection)
    #expect(badTransport.aInput.state == .unknown)
}

@Test func t50RouteIdentityAndHiddenReadFailuresFailClosed() {
    let deviceA = routeDevice("A", 1)
    let deviceB = routeDevice("B", 2)
    let probe = RouteProbe(
        list: { [deviceA, deviceB] }, translate: { $0 == "A" ? 1 : 2 },
        uid: { id in
            if id == 1 { throw RouteTestFailure.read }
            return "B"
        },
        hidden: { id in
            if id == 2 { throw RouteTestFailure.read }
            return false
        }, idle: { _ in true }, profile: { _ in 0x7461_636c }, defaultOutput: { 2 })
    let snapshot = probe.sample(routeDuplexSelection)
    #expect(snapshot.aInput.state == .unknown)
    #expect(snapshot.bOutput.state == .unknown)
    #expect(!snapshot.ready)
}

@Test func t50RouteIdentityChangesDuringObservationFailClosed() {
    var aReads = 0
    let probe = RouteProbe(
        list: { [routeDevice("A", 1), routeDevice("B", 2)] },
        translate: { $0 == "A" ? 1 : 2 },
        uid: { id in
            if id == 2 { return "B" }
            aReads += 1
            return aReads == 1 ? "A" : "other"
        }, hidden: { _ in false }, idle: { _ in true },
        profile: { _ in 0x7461_636c }, defaultOutput: { 2 })
    let snapshot = probe.sample(routeDuplexSelection)
    #expect(snapshot.aInput.state == .unknown)
    #expect(snapshot.aOutput.state == .unknown)
    #expect(snapshot.bInput.state == .visible)
}

@Test func t50RouteLateBIdentityOrVisibilityChangeInvalidatesSnapshot() {
    for hide in [false, true] {
        var changed = false
        let probe = RouteProbe(
            list: { [routeDevice("A", 1), routeDevice("B", 2)] },
            translate: { $0 == "A" ? 1 : 2 },
            uid: { id in id == 1 ? "A" : (changed && !hide ? "replacement" : "B") },
            hidden: { id in id == 2 && changed && hide },
            idle: { _ in true }, profile: { _ in 0x7461_636c },
            defaultOutput: {
                changed = true
                return 2
            })
        let snapshot = probe.sample(routeDuplexSelection)
        #expect(snapshot.aInput.state == .visible)
        #expect(snapshot.aProfile == .media)
        #expect(snapshot.bInput.state == .unknown)
        #expect(snapshot.bOutput.state == .unknown)
        #expect(snapshot.bProfile == .unknown)
        #expect(snapshot.bIsDefaultOutput == nil)
        #expect(!snapshot.ready)
    }
}

@Test func t50RouteLateAAppearanceDuringBRecheckInvalidatesAbsence() {
    var aAppeared = false
    var bReads = 0
    let probe = RouteProbe(
        list: { [routeDevice("B", 2)] },
        translate: { selected in selected == "A" ? (aAppeared ? 1 : nil) : 2 },
        uid: { id in
            if id == 2 {
                bReads += 1
                if bReads == 2 { aAppeared = true }
            }
            return id == 1 ? "A" : "B"
        }, hidden: { _ in false }, idle: { _ in true },
        profile: { _ in 0x7461_636c }, defaultOutput: { 2 })
    let snapshot = probe.sample(routeDuplexSelection)
    #expect(snapshot.aInput.state == .unknown)
    #expect(snapshot.aOutput.state == .unknown)
    #expect(snapshot.bInput.state == .visible)
    #expect(snapshot.bProfile == .media)
    #expect(!snapshot.ready)
}

@Test func t50RouteAliasesAndConflictingObjectIDsFailClosed() {
    let alias = Selection(
        schemaVersion: 1,
        participantA: .init(inputUID: "A", outputUID: "A"),
        participantB: .init(inputUID: "A", outputUID: "A"))
    let shared = routeProbe(
        devices: [routeDevice("A", 1)], translations: ["A": 1],
        identities: [1: "A"], profiles: [1: 0x7461_636c], defaultID: 1
    )
    .sample(alias)
    #expect(shared.aInput.state == .unknown)
    #expect(shared.bOutput.state == .unknown)
    #expect(!shared.ready)

    let conflict = routeProbe(
        devices: [routeDevice("A", 1)],
        translations: ["A": 1, "B": 1], identities: [1: "A"],
        profiles: [1: 0x7461_636c], defaultID: 1
    )
    .sample(routeDuplexSelection)
    #expect(conflict.aInput.state == .unknown)
    #expect(conflict.bInput.state == .unknown)
    #expect(conflict.aProfile == .unknown)
}

@Test func t50RouteProfilesAndIdleFailuresFailClosed() {
    let devices = [routeDevice("A", 1), routeDevice("B", 2)]
    let translations: [String: UInt32] = ["A": 1, "B": 2]
    let identities: [UInt32: String] = [1: "A", 2: "B"]
    let virtual = routeProbe(
        devices: devices, translations: translations, identities: identities,
        profiles: [1: 0x686e_6574, 2: 0x1234_5678], defaultID: 2
    )
    .sample(routeDuplexSelection)
    #expect(virtual.aProfile == .virtual)
    #expect(virtual.bProfile == .unknown)
    #expect(!virtual.ready)
    let idleFailure = routeProbe(
        devices: devices, translations: translations, identities: identities,
        failedIdle: [1], profiles: [1: 0x7461_636c, 2: 0x7473_636f]
    )
    .sample(routeDuplexSelection)
    #expect(idleFailure.aInput.state == .unknown)
    #expect(idleFailure.aOutput.state == .unknown)
    #expect(idleFailure.bInput.state == .visible)
    #expect(idleFailure.bProfile == .voice)
    #expect(!idleFailure.ready)
    let busy = RouteProbe(
        list: { devices }, translate: { translations[$0] },
        uid: { identities[$0]! }, hidden: { _ in false },
        idle: { $0.deviceID != 1 }, profile: { _ in 0x7461_636c },
        defaultOutput: { 2 }
    ).sample(routeDuplexSelection)
    #expect(busy.aInput.state == .visible)
    #expect(busy.aInput.idle == false)
    #expect(!busy.ready)
}
