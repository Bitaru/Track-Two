import ConversationCore
import CoreAudio

private final class RouteRehearsalFixture {
    let selection = Selection(
        schemaVersion: 1,
        participantA: .init(inputUID: "AA-BB-CC-DD-EE-01:input", outputUID: "AA-BB-CC-DD-EE-01:output"),
        participantB: .init(inputUID: "AA-BB-CC-DD-EE-02:input", outputUID: "AA-BB-CC-DD-EE-02:output"))
    let hidden: Bool
    var time = 0.0
    var cueCount = 0
    var cueTime: Double?
    var sawPartialA = false
    var fullATime: Double?

    init(hidden: Bool) { self.hidden = hidden }

    lazy var endpoints: [Endpoint] = {
        let uids = [
            self.selection.participantA.inputUID, self.selection.participantA.outputUID,
            self.selection.participantB.inputUID, self.selection.participantB.outputUID
        ]
        return uids.enumerated().map { index, uid in
            Endpoint(
                uid: uid, deviceID: UInt32(index + 1), name: "", transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: index.isMultiple(of: 2) ? 1 : 0,
                outputChannels: index.isMultiple(of: 2) ? 0 : 1)
        }
    }()

    private func published(_ id: UInt32) -> Bool {
        guard id <= 2 else { return true }
        guard !hidden, let cueTime else { return false }
        return time - cueTime >= (id == 1 ? 0.2 : 0.6)
    }

    var probe: RouteProbe {
        RouteProbe(
            list: {
                let input = self.published(1)
                let output = self.published(2)
                if input && !output { self.sawPartialA = true }
                if input && output && self.fullATime == nil { self.fullATime = self.time }
                return self.endpoints.filter { self.published($0.deviceID) }
            },
            translate: { uid in
                guard let endpoint = self.endpoints.first(where: { $0.uid == uid }) else { return nil }
                return self.hidden || self.published(endpoint.deviceID) ? endpoint.deviceID : nil
            },
            uid: { id in self.endpoints[Int(id) - 1].uid },
            hidden: { self.hidden && $0 <= 2 },
            idle: { _ in true },
            profile: { id in !self.hidden && id == 4 && self.time < 3 ? 0x686e_6574 : 0x7461_636c },
            defaultOutput: { self.published(1) ? 2 : 4 })
    }
}

public struct RouteRehearsal: Encodable {
    public let synthetic: Bool
    public let scenario: String
    public let matchedExpectation: Bool
    public let report: RoutePreparation.Report
    public let initialSnapshot: RouteSnapshot
    public let cueCount: Int

    public static func run(hidden: Bool) throws -> Self {
        let fixture = RouteRehearsalFixture(hidden: hidden)
        let probe = fixture.probe
        let initial = probe.sample(fixture.selection)
        let report = try RoutePreparation.observe(
            selection: fixture.selection, guide: true, probe: probe,
            clock: .init(now: { fixture.time }, sleep: { fixture.time += $0 }),
            prompt: {
                if $0 == .connectA {
                    fixture.cueCount += 1
                    fixture.cueTime = fixture.time
                }
            })
        let bVisible = initial.bInput.state == .visible && initial.bOutput.state == .visible
        let matched: Bool
        if hidden {
            matched =
                bVisible && initial.aInput.state == .hidden && initial.aOutput.state == .hidden
                && initial.bProfile == .media && initial.bIsDefaultOutput == true
                && !report.ready && report.reason == "hiddenA" && report.cueSeconds == nil
                && fixture.cueCount == 0 && report.snapshot.aInput.state == .hidden
                && report.snapshot.aOutput.state == .hidden
        } else {
            matched =
                bVisible && initial.aInput.state == .absent && initial.aOutput.state == .absent
                && initial.bProfile == .virtual && report.ready && report.reason == "ready"
                && fixture.cueCount == 1 && (report.cueSeconds ?? -1) >= 3.5
                && fixture.sawPartialA
                && report.elapsedSeconds - (fixture.fullATime ?? .infinity) >= 0.5
                && report.snapshot.ready && report.snapshot.bIsDefaultOutput == false
        }
        return Self(
            synthetic: true, scenario: hidden ? "route-hidden" : "route-staged",
            matchedExpectation: matched, report: report, initialSnapshot: initial,
            cueCount: fixture.cueCount)
    }
}
