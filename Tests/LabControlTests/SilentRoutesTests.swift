import CoreAudio
import Foundation
import Testing

@testable import LabControl

private func silentEndpoints() -> [String: Endpoint] {
    Dictionary(
        uniqueKeysWithValues: ["aInput", "bInput", "aOutput", "bOutput"].enumerated().map { index, role in
            (
                role,
                Endpoint(
                    uid: role, deviceID: UInt32(index + 10), name: role,
                    transport: kAudioDeviceTransportTypeBluetooth,
                    inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2)
            )
        })
}

private final class SilentRouteFixture {
    var defaultValue = AudioDefaults(input: 90, output: 91, systemOutput: 92)
    var values: [String: SilentRoutes.Observation]
    var defaultCalls = 0
    var observations: [String] = []

    init() {
        values = Dictionary(
            uniqueKeysWithValues: silentEndpoints().map { role, endpoint in
                (
                    role,
                    SilentRoutes.Observation(
                        uid: endpoint.uid, alive: true, transport: endpoint.transport,
                        rate: 48000, channels: role.hasSuffix("Input") ? 1 : 2, busy: false)
                )
            })
    }

    func set(
        _ role: String, uid: String? = nil, alive: Bool? = nil, transport: UInt32? = nil,
        rate: Double? = nil, channels: Int? = nil, busy: Bool? = nil
    ) {
        let old = values[role]!
        values[role] = .init(
            uid: uid ?? old.uid, alive: alive ?? old.alive,
            transport: transport ?? old.transport, rate: rate ?? old.rate,
            channels: channels ?? old.channels, busy: busy ?? old.busy)
    }

    func make(_ endpoints: [String: Endpoint] = silentEndpoints()) throws -> SilentRoutes {
        try SilentRoutes(
            endpoints: endpoints,
            defaults: {
                self.defaultCalls += 1
                return self.defaultValue
            },
            observe: { endpoint, input in
                self.observations.append(endpoint.uid)
                #expect(input == endpoint.uid.hasSuffix("Input"))
                return self.values[endpoint.uid]!
            })
    }
}

@Test func silentRoutesRejectInvalidSelectionsBeforePropertyReads() throws {
    let good = silentEndpoints()
    var variants: [[String: Endpoint]] = []
    var missing = good
    missing.removeValue(forKey: "aInput")
    variants.append(missing)
    var extra = good
    extra["other"] = good["aInput"]
    variants.append(extra)
    var duplicate = good
    duplicate["bOutput"] = good["aOutput"]
    variants.append(duplicate)
    for replacement in [
        Endpoint(
            uid: "", deviceID: 10, name: "", transport: kAudioDeviceTransportTypeBluetooth,
            inputChannels: 1, outputChannels: 0),
        Endpoint(
            uid: "aInput", deviceID: 0, name: "", transport: kAudioDeviceTransportTypeBluetooth,
            inputChannels: 1, outputChannels: 0),
        Endpoint(
            uid: "aInput", deviceID: 10, name: "", transport: 0,
            inputChannels: 1, outputChannels: 0),
        Endpoint(
            uid: "aInput", deviceID: 10, name: "", transport: kAudioDeviceTransportTypeBluetooth,
            inputChannels: 2, outputChannels: 0),
        Endpoint(
            uid: "aInput", deviceID: 11, name: "", transport: kAudioDeviceTransportTypeBluetooth,
            inputChannels: 1, outputChannels: 0)
    ] {
        var invalid = good
        invalid["aInput"] = replacement
        variants.append(invalid)
    }
    var wrongRole = good
    wrongRole["aOutput"] = good["aInput"]
    wrongRole["aInput"] = good["aOutput"]
    variants.append(wrongRole)
    for endpoints in variants {
        let fixture = SilentRouteFixture()
        #expect(throws: SilentRoutes.Blocked.selection) { try fixture.make(endpoints) }
        #expect(fixture.defaultCalls == 0 && fixture.observations.isEmpty)
    }
}

@Test func silentRoutesSnapshotsAndDefaultsArePrivateAndStable() throws {
    let fixture = SilentRouteFixture()
    let routes = try fixture.make()
    #expect(fixture.defaultCalls == 1)
    let snapshot = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    #expect(snapshot.aInput == .init(rate: 48000, channels: 1))
    #expect(snapshot.bOutput == .init(rate: 48000, channels: 2))
    let data = try JSONEncoder().encode(snapshot)
    #expect(try JSONDecoder().decode(SilentRoutes.Snapshot.self, from: data) == snapshot)
    let json = try #require(String(data: data, encoding: .utf8))
    #expect(!json.contains("uid") && !json.contains("deviceID"))
    for changed in [
        AudioDefaults(input: 93, output: 91, systemOutput: 92),
        AudioDefaults(input: 90, output: 93, systemOutput: 92),
        AudioDefaults(input: 90, output: 91, systemOutput: 93)
    ] {
        fixture.defaultValue = changed
        let before = fixture.observations.count
        #expect(throws: SilentRoutes.Blocked.defaultsChanged) {
            try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
        }
        #expect(fixture.observations.count == before)
    }
}

@Test func silentRoutesRejectChangedIdentityAndInvalidFormats() throws {
    for role in ["aInput", "bInput", "aOutput", "bOutput"] {
        for mutation in 0..<7 {
            let fixture = SilentRouteFixture()
            let routes = try fixture.make()
            switch mutation {
            case 0: fixture.set(role, uid: "different")
            case 1: fixture.set(role, alive: false)
            case 2: fixture.set(role, transport: 0)
            case 3: fixture.set(role, rate: 0)
            case 4: fixture.set(role, rate: .nan)
            case 5: fixture.set(role, rate: .infinity)
            default: fixture.set(role, channels: role.hasSuffix("Input") ? 2 : 0)
            }
            #expect(throws: SilentRoutes.Blocked.deviceChanged) {
                try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
            }
        }
    }
}

@Test func silentRoutesRequireIdleBeforeOpeningAndAllowExplicitQuiescence() throws {
    let fixture = SilentRouteFixture()
    let routes = try fixture.make()
    fixture.set("aOutput", busy: true)
    #expect(throws: SilentRoutes.Blocked.busy) {
        try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    }
    fixture.set("aOutput", busy: false)
    _ = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    fixture.set("aOutput", busy: true)
    _ = try routes.inspect(aInput: false, bInput: false, aOutput: true, bOutput: false)
    #expect(throws: SilentRoutes.Blocked.busy) {
        try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    }
    try routes.allowOutputQuiescence(aOutput: true, bOutput: false)
    let before = fixture.defaultCalls
    #expect(throws: SilentRoutes.Blocked.quiescing) {
        try routes.inspect(aInput: false, bInput: false, aOutput: true, bOutput: false)
    }
    #expect(fixture.defaultCalls == before)
    _ = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    fixture.set("aOutput", busy: false)
    _ = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    fixture.set("aOutput", busy: true)
    #expect(throws: SilentRoutes.Blocked.busy) {
        try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    }
    #expect(throws: SilentRoutes.Blocked.quiescing) {
        try routes.allowOutputQuiescence(aOutput: true, bOutput: false)
    }
}

@Test func silentRoutesRejectBusyIdleRolesAndStopReadingAfterFailure() throws {
    let roles = ["aInput", "bInput", "aOutput", "bOutput"]
    for (index, role) in roles.enumerated() {
        let fixture = SilentRouteFixture()
        let routes = try fixture.make()
        fixture.set(role, busy: true)
        #expect(throws: SilentRoutes.Blocked.busy) {
            try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
        }
        #expect(fixture.observations == Array(roles.prefix(index + 1)))
    }
    let fixture = SilentRouteFixture()
    let routes = try fixture.make()
    // A worker-started route may report idle; this is not callback progress.
    _ = try routes.inspect(aInput: true, bInput: true, aOutput: true, bOutput: true)
}

@Test func silentRoutesAllowInactiveOutputRenegotiationButRejectActiveChanges() throws {
    let fixture = SilentRouteFixture()
    let routes = try fixture.make()
    _ = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    fixture.set("aOutput", rate: 24000, channels: 1)
    let changed = try routes.inspect(aInput: true, bInput: false, aOutput: false, bOutput: false)
    #expect(changed.aOutput == .init(rate: 24000, channels: 1))
    _ = try routes.inspect(aInput: true, bInput: false, aOutput: true, bOutput: false)
    fixture.set("aOutput", rate: 48000)
    #expect(throws: SilentRoutes.Blocked.formatChanged) {
        try routes.inspect(aInput: true, bInput: false, aOutput: true, bOutput: false)
    }
}
