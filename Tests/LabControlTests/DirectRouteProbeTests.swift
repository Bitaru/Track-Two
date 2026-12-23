import CoreAudio
import Testing
@testable import LabControl

private enum DirectTestError: Error { case read }

private let directSelection = Selection(
    schemaVersion: 1, participantA: .init(inputUID: "AI", outputUID: "AO"),
    participantB: .init(inputUID: "BI", outputUID: "BO"))

private final class DirectFixture {
    let names = ["AI", "AO", "BI", "BO"]
    var hidden: Set<UInt32> = [2, 4]
    var listed: Set<UInt32> = [1, 3]
    var translations: [String: UInt32] = ["AI": 1, "AO": 2, "BI": 3, "BO": 4]
    var replacement = false
    var wrongIdentity = false
    var changedHidden = false
    var hiddenReads = 0
    var translationReads = 0
    var fail = ""
    var invalidDevice: UInt32 = 0
    var deadDevice: UInt32 = 0
    var nonBluetooth: UInt32 = 0
    var invalidFormat: UInt32 = 0
    var busy: UInt32 = 0
    var profileReads: [UInt32] = []

    func probe() -> DirectRouteProbe {
        DirectRouteProbe(
            list: {
                if self.fail == "list" { throw DirectTestError.read }
                return self.names.enumerated().compactMap { index, name in
                    let id = UInt32(index + 1)
                    guard self.listed.contains(id) else { return nil }
                    return Endpoint(uid: name, deviceID: id, name: "", transport: 0, inputChannels: 1,
                                    outputChannels: 1)
                }
            },
            translate: { name in
                if self.fail == "translate" { throw DirectTestError.read }
                self.translationReads += 1
                if self.replacement && self.translationReads > 4 && name == "AO" { return 9 }
                return self.translations[name]
            },
            uid: { id in
                if self.fail == "uid" { throw DirectTestError.read }
                return self.wrongIdentity && id == 2 ? "other" : self.names[Int(id) - 1]
            },
            hidden: { id in
                if self.fail == "hidden" { throw DirectTestError.read }
                self.hiddenReads += 1
                if self.changedHidden && self.hiddenReads > 4 && id == 2 { return false }
                return self.hidden.contains(id)
            },
            device: { id in
                if self.fail == "device" { throw DirectTestError.read }
                return .init(alive: id != self.deadDevice, bluetooth: id != self.nonBluetooth,
                             inputChannels: id == self.invalidDevice ? 0 : 1,
                             outputChannels: id == self.invalidDevice ? 0 : 2, idle: id != self.busy)
            },
            format: { id in
                if self.fail == "format" { throw DirectTestError.read }
                return id == self.invalidFormat ? nil : DirectOutputFormat(rate: 48_000, channels: 2)
            },
            profile: { id in
                if self.fail == "profile" { throw DirectTestError.read }
                self.profileReads.append(id)
                return id == 2 ? 0x7461_636c : nil
            }, defaultOutput: { 4 })
    }
}

@Test func t40DirectHiddenOutputsReadProfilesAndBusyState() throws {
    let fixture = DirectFixture()
    fixture.busy = 4
    let snapshot = try fixture.probe().sample(directSelection)
    #expect(snapshot.routes.aOutput.state == .hidden)
    #expect(snapshot.routes.aOutput.id == 2)
    #expect(snapshot.routes.bOutput.id == 4)
    #expect(snapshot.routes.bOutput.idle == false)
    #expect(snapshot.routes.aProfile == .media)
    #expect(snapshot.routes.bProfile == .unknown)
    #expect(snapshot.aFormat == DirectOutputFormat(rate: 48_000, channels: 2))
    #expect(fixture.profileReads == [2, 4])
}

@Test func t40DirectRejectsMissingAliasAndWrongDirection() {
    let missing = DirectFixture()
    missing.translations["AI"] = nil
    #expect(throws: DirectRouteProbe.Problem(stage: .translate, role: .aInput)) {
        try missing.probe().sample(directSelection)
    }
    let alias = DirectFixture()
    alias.translations["AO"] = 1
    #expect(throws: DirectRouteProbe.Problem(stage: .translate, role: .aOutput)) {
        try alias.probe().sample(directSelection)
    }
    let identity = DirectFixture()
    identity.wrongIdentity = true
    #expect(throws: DirectRouteProbe.Problem(stage: .identity, role: .aOutput)) {
        try identity.probe().sample(directSelection)
    }
    let dead = DirectFixture()
    dead.deadDevice = 2
    #expect(throws: DirectRouteProbe.Problem(stage: .device, role: .aOutput)) {
        try dead.probe().sample(directSelection)
    }
    let transport = DirectFixture()
    transport.nonBluetooth = 4
    #expect(throws: DirectRouteProbe.Problem(stage: .device, role: .bOutput)) {
        try transport.probe().sample(directSelection)
    }
    let direction = DirectFixture()
    direction.invalidDevice = 3
    #expect(throws: DirectRouteProbe.Problem(stage: .device, role: .bInput)) {
        try direction.probe().sample(directSelection)
    }
}

@Test func t40DirectRejectsVisibilityAndReplacement() {
    let hiddenListed = DirectFixture()
    hiddenListed.listed.insert(2)
    #expect(throws: DirectRouteProbe.Problem(stage: .visibility, role: .aOutput)) {
        try hiddenListed.probe().sample(directSelection)
    }
    let visibleMissing = DirectFixture()
    visibleMissing.listed.remove(1)
    #expect(throws: DirectRouteProbe.Problem(stage: .visibility, role: .aInput)) {
        try visibleMissing.probe().sample(directSelection)
    }
    let changed = DirectFixture()
    changed.changedHidden = true
    #expect(throws: DirectRouteProbe.Problem(stage: .revalidate, role: .aOutput)) {
        try changed.probe().sample(directSelection)
    }
    let replaced = DirectFixture()
    replaced.replacement = true
    #expect(throws: DirectRouteProbe.Problem(stage: .revalidate, role: .aOutput)) {
        try replaced.probe().sample(directSelection)
    }
}

@Test func t40DirectRejectsFailedReadsAndUnavailableFormat() {
    let stages: [(String, DirectRouteProbe.Problem)] = [
        ("list", .init(stage: .inventory, role: .selection)),
        ("translate", .init(stage: .translate, role: .aInput)),
        ("uid", .init(stage: .identity, role: .aInput)),
        ("hidden", .init(stage: .visibility, role: .aInput)),
        ("device", .init(stage: .device, role: .aInput)),
        ("format", .init(stage: .format, role: .aOutput)),
        ("profile", .init(stage: .profile, role: .aOutput))
    ]
    for (failure, expected) in stages {
        let fixture = DirectFixture()
        fixture.fail = failure
        #expect(throws: expected) {
            try fixture.probe().sample(directSelection)
        }
    }
    let empty = DirectFixture()
    empty.invalidFormat = 4
    #expect(throws: DirectRouteProbe.Problem(stage: .format, role: .bOutput)) {
        try empty.probe().sample(directSelection)
    }
}

@Test func t40DirectStreamFormatRejectsMalformedAndNonPCM() {
    var format = AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: 0,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
        mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
    #expect(directRouteUsableStream(format))
    format.mFormatID = 0
    #expect(!directRouteUsableStream(format))
    format.mFormatID = kAudioFormatLinearPCM
    format.mBytesPerFrame = 0
    #expect(!directRouteUsableStream(format))
    format.mBytesPerFrame = 4
    format.mSampleRate = .nan
    #expect(!directRouteUsableStream(format))
}
