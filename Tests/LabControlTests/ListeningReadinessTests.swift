import CoreAudio
import Testing

@testable import LabControl

private final class ReadinessFixture {
    var time = 0.0
    var defaults = AudioDefaults(input: 90, output: 91, systemOutput: 92)
    var busy = false
    var rate = 48000.0
    var changedUID = false
    var fail = false
    var reads = 0
    var readDelay = 0.0
    var endpoints: [String: Endpoint] = Dictionary(uniqueKeysWithValues:
        ["aInput", "bInput", "aOutput", "bOutput"].enumerated().map { index, role in
            (role, Endpoint(uid: role, deviceID: UInt32(index + 10), name: role,
                            transport: kAudioDeviceTransportTypeBluetooth,
                            inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2))
        })

    func routes() throws -> SilentRoutes {
        try SilentRoutes(endpoints: endpoints, defaults: {
            if self.fail { throw Failure.read }
            return self.defaults
        }, observe: { endpoint, input in
            self.reads += 1
            self.time += self.readDelay
            return .init(uid: self.changedUID ? "changed" : endpoint.uid, alive: true,
                         transport: endpoint.transport, rate: self.rate, channels: input ? 1 : 2, busy: self.busy)
        })
    }

    enum Failure: Error { case read, event }

    func warm(_ tracker: inout ListeningReadiness, routes: SilentRoutes) {
        for index in 0...4 {
            time = Double(index) * 0.125
            tracker.sample(routes: routes, endpoints: endpoints, at: time)
        }
    }

    func wait(_ tracker: ListeningReadiness, routes: SilentRoutes) throws -> SilentRoutes.Snapshot {
        try tracker.wait(binding: (routes, endpoints), now: { self.time },
                         sleep: { self.time += $0 }, cancelled: { false }, event: { _, _ in })
    }
}

@Test func t60ReleaseReadinessCreditIsFreshInspectedAndSingleUse() throws {
    let fixture = ReadinessFixture()
    let routes = try fixture.routes()
    let baseline = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    let release = ListeningRelease(processes: { [] }, ownPID: 1)
    var context = ListeningRelease.Context(now: { fixture.time }, sleep: { fixture.time += $0 },
                                           canContinue: true)
    try release.wait(routes: routes, baseline: baseline, context: &context, event: { _, _ in })
    let (_, credit) = try release.takeSharedOutput(for: routes)
    #expect(credit != nil)
    #expect(try release.takeSharedOutput(for: routes).1 == nil)
    let reads = fixture.reads
    let start = fixture.time
    var credited = false
    _ = try ListeningReadiness().wait(binding: (routes, fixture.endpoints), now: { fixture.time },
                                      sleep: { fixture.time += $0 }, cancelled: { false }, event: { _, _ in },
                                      releaseCredit: credit, credited: { credited = true })
    #expect(credited && fixture.time == start && fixture.reads >= reads + 4)
}

@Test func t60ReleaseReadinessCreditRejectsStaleSlowAndChangedReadings() throws {
    for fault in 0..<4 {
        let fixture = ReadinessFixture()
        let routes = try fixture.routes()
        let baseline = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
        let credit = ListeningRelease.Credit(baseline: baseline, time: fault == 1 ? 0.1 : 0, shared: false)
        if fault == 0 { fixture.time = 0.3 }
        if fault == 2 { fixture.rate = 44100 }
        if fault == 3 { fixture.time = 0.14; fixture.readDelay = 0.03 }
        let start = fixture.time
        var credited = false
        _ = try ListeningReadiness().wait(binding: (routes, fixture.endpoints), now: { fixture.time },
                                          sleep: { fixture.time += $0 }, cancelled: { false }, event: { _, _ in },
                                          releaseCredit: credit, credited: { credited = true })
        #expect(!credited && fixture.time - start >= 0.5)
    }
}

@Test func t60SharedReleaseTransitionToIdleDoesNotCreditReadiness() throws {
    let fixture = ReadinessFixture()
    fixture.defaults = .init(input: 90, output: 12, systemOutput: 92)
    let routes = try fixture.routes()
    let baseline = try routes.inspect(aInput: false, bInput: false, aOutput: false, bOutput: false)
    routes.sharedOutput = .init(baseline: baseline, stillOwned: { _ in true })
    let credit = ListeningRelease.Credit(baseline: baseline, time: fixture.time, shared: true)
    let start = fixture.time
    var credited = false
    _ = try ListeningReadiness().wait(binding: (routes, fixture.endpoints), now: { fixture.time },
                                      sleep: { fixture.time += $0 }, cancelled: { false }, event: { _, _ in },
                                      releaseCredit: credit, credited: { credited = true })
    #expect(!credited && fixture.time - start >= 0.5)
}

@Test func t60ReadinessWarmAndColdInspectAfterStart() throws {
    let fixture = ReadinessFixture()
    let routes = try fixture.routes()
    var tracker = ListeningReadiness()
    fixture.warm(&tracker, routes: routes)
    let before = fixture.reads
    _ = try fixture.wait(tracker, routes: routes)
    #expect(fixture.time == 0.5)
    #expect(fixture.reads == before + 4)
    let cold = ListeningReadiness()
    _ = try fixture.wait(cold, routes: routes)
    #expect(fixture.time == 1.0)
}

@Test func t60ReadinessStaleChangedAndFailedHistoryRebuilds() throws {
    let fixture = ReadinessFixture()
    let routes = try fixture.routes()
    var tracker = ListeningReadiness()
    fixture.warm(&tracker, routes: routes)
    fixture.time += 0.3
    let start = fixture.time
    _ = try fixture.wait(tracker, routes: routes)
    #expect(fixture.time - start >= 0.5)
    fixture.warm(&tracker, routes: routes)
    fixture.rate = 44100
    let changed = fixture.time
    _ = try fixture.wait(tracker, routes: routes)
    #expect(fixture.time - changed >= 0.5)
    fixture.fail = true
    fixture.time += 0.125
    tracker.sample(routes: routes, endpoints: fixture.endpoints, at: fixture.time)
    fixture.fail = false
    let failed = fixture.time
    _ = try fixture.wait(tracker, routes: routes)
    #expect(fixture.time - failed >= 0.5)
}

@Test func t60ReadinessRejectsBusyIdentityDefaultsAndCancellation() throws {
    let fixture = ReadinessFixture()
    let routes = try fixture.routes()
    let tracker = ListeningReadiness()
    fixture.busy = true
    #expect(throws: SilentRoutes.Blocked.busy) { try fixture.wait(tracker, routes: routes) }
    fixture.busy = false
    fixture.changedUID = true
    #expect(throws: SilentRoutes.Blocked.deviceChanged) { try fixture.wait(tracker, routes: routes) }
    fixture.changedUID = false
    fixture.defaults = .init(input: 93, output: 91, systemOutput: 92)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.wait(tracker, routes: routes) }
    #expect(throws: IndependentCapture.Problem.self) {
        try tracker.wait(binding: (routes, fixture.endpoints), now: { 0 }, sleep: { _ in },
                         cancelled: { true }, event: { _, _ in })
    }
}

@Test func t60ReadinessInvalidatesBusyAndChangedSelection() throws {
    let fixture = ReadinessFixture()
    let routes = try fixture.routes()
    var tracker = ListeningReadiness()
    fixture.warm(&tracker, routes: routes)
    fixture.busy = true
    fixture.time += 0.125
    tracker.sample(routes: routes, endpoints: fixture.endpoints, at: fixture.time)
    fixture.busy = false
    let start = fixture.time
    _ = try fixture.wait(tracker, routes: routes)
    #expect(fixture.time - start >= 0.5)

    fixture.warm(&tracker, routes: routes)
    let old = fixture.endpoints["aInput"]!
    fixture.endpoints["aInput"] = Endpoint(uid: old.uid, deviceID: old.deviceID + 100,
                                           name: old.name, transport: old.transport, inputChannels: old.inputChannels,
                                           outputChannels: old.outputChannels)
    let changed = fixture.time
    #expect(throws: SilentRoutes.Blocked.deviceChanged) {
        try fixture.wait(tracker, routes: routes)
    }
    let newRoutes = try fixture.routes()
    _ = try fixture.wait(tracker, routes: newRoutes)
    #expect(fixture.time - changed >= 0.5)
}

@Test func t60ReadinessTimesOutWithoutStableReadings() throws {
    let fixture = ReadinessFixture()
    let routes = try fixture.routes()
    let tracker = ListeningReadiness()
    #expect(throws: IndependentCapture.Problem.self) {
        try tracker.wait(binding: (routes, fixture.endpoints), now: { fixture.time },
                         sleep: { _ in fixture.time += 0.3 }, cancelled: { false }, event: { _, _ in })
    }
    #expect(fixture.time <= 8.4)
}

@Test func t60ReadinessDelayedReadsCannotUseStaleCreditOrPassDeadline() throws {
    let fixture = ReadinessFixture()
    let routes = try fixture.routes()
    var tracker = ListeningReadiness()
    fixture.warm(&tracker, routes: routes)
    fixture.readDelay = 0.1
    let start = fixture.time
    #expect(throws: IndependentCapture.Problem.self) { try fixture.wait(tracker, routes: routes) }
    #expect(fixture.time - start >= 8)

    fixture.readDelay = 3
    fixture.time = 0
    #expect(throws: IndependentCapture.Problem.self) {
        try fixture.wait(ListeningReadiness(), routes: routes)
    }
}

@Test func t60ReadinessFailedSamplesRemainRateLimited() throws {
    let fixture = ReadinessFixture()
    let routes = try fixture.routes()
    var tracker = ListeningReadiness()
    fixture.busy = true
    tracker.sample(routes: routes, endpoints: fixture.endpoints, at: 0)
    let reads = fixture.reads
    tracker.sample(routes: routes, endpoints: fixture.endpoints, at: 0.01)
    #expect(fixture.reads == reads)
    tracker.sample(routes: routes, endpoints: fixture.endpoints, at: 0.125)
    #expect(fixture.reads > reads)
}

@Test func t60ReadinessBoundsClockAndPropagatesEvents() throws {
    let fixture = ReadinessFixture()
    let routes = try fixture.routes()
    let tracker = ListeningReadiness()
    #expect(throws: ReadinessFixture.Failure.self) {
        try tracker.wait(binding: (routes, fixture.endpoints), now: { 0 }, sleep: { _ in },
                         cancelled: { false }, event: { _, _ in throw ReadinessFixture.Failure.event })
    }
    #expect(throws: IndependentCapture.Problem.self) {
        try tracker.wait(binding: (routes, fixture.endpoints), now: { 0 }, sleep: { _ in },
                         cancelled: { false }, event: { _, _ in })
    }
    #expect(throws: IndependentCapture.Problem.self) {
        try tracker.wait(binding: (routes, fixture.endpoints), now: { .nan }, sleep: { _ in },
                         cancelled: { false }, event: { _, _ in })
    }
}
