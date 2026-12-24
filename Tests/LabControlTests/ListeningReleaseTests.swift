import CoreAudio
import Testing

@testable import LabControl

final class ReleaseFixture {
    var time = 0.0
    var defaults = AudioDefaults(input: 90, output: 12, systemOutput: 12)
    var busy: Set<UInt32> = []
    var changedUID = false
    var alive = true
    var transport = kAudioDeviceTransportTypeBluetooth
    var rate = 48000.0
    var rates: [UInt32: Double] = [:]
    var processes: [ListeningRelease.ProcessObservation] = []
    var events: [String] = []
    var advance: ((ReleaseFixture) -> Void)?
    var readDelay = 0.0
    var failDefaults = false
    enum Failure: Error { case defaults }
    let endpoints = Dictionary(uniqueKeysWithValues:
        ["aInput", "bInput", "aOutput", "bOutput"].enumerated().map { index, role in
            (role, Endpoint(uid: role, deviceID: UInt32(index + 10), name: role,
                transport: kAudioDeviceTransportTypeBluetooth,
                inputChannels: index < 2 ? 1 : 0, outputChannels: index < 2 ? 0 : 2))
        })
    let baseline = SilentRoutes.Snapshot(
        aInput: .init(rate: 48000, channels: 1), bInput: .init(rate: 48000, channels: 1),
        aOutput: .init(rate: 48000, channels: 2), bOutput: .init(rate: 48000, channels: 2))

    func routes() throws -> SilentRoutes {
        try SilentRoutes(endpoints: endpoints, defaults: {
            if self.failDefaults { throw Failure.defaults }
            return self.defaults
        }, observe: { endpoint, input in
            self.time += self.readDelay
            return .init(uid: self.changedUID ? "changed" : endpoint.uid, alive: self.alive,
                  transport: self.transport, rate: self.rates[endpoint.deviceID] ?? self.rate, channels: input ? 1 : 2,
                  busy: self.busy.contains(endpoint.deviceID))
        })
    }

    func wait(_ release: ListeningRelease, routes: SilentRoutes) throws {
        var context = ListeningRelease.Context(now: { self.time }, sleep: {
            self.time += $0
            self.advance?(self)
        })
        try release.wait(routes: routes, baseline: baseline, context: &context,
                         event: { _, message in self.events.append(message) })
    }

    func playback(_ routes: SilentRoutes) {
        routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in false }, profile: { _ in .media })
        routes.playbackHidden = { _ in false }
        routes.playback = PlaybackDefaults(routes: routes, now: { self.time }, event: { kind, detail in
            self.events.append("\(kind):\(detail)")
        })
        routes.playback?.endWarmup()
    }

    func playbackWait(_ routes: SilentRoutes, failed: inout Bool, failures: inout Int) throws {
        var count = failures
        var context = ListeningRelease.Context(now: { self.time }, sleep: {
            self.time += $0
            self.advance?(self)
        }, defaultsFailed: failed, onDefaultsFailure: { _ in count += 1 })
        defer {
            failed = context.defaultsFailed
            failures = count
        }
        try injected.wait(routes: routes, baseline: baseline, context: &context, event: { kind, detail in
            self.events.append("\(kind):\(detail)")
        })
    }

    func matchedMove(_ routes: SilentRoutes) throws {
        playback(routes)
        try routes.playback?.stage("active")
        defaults = .init(input: 11, output: 13, systemOutput: 12)
        for step in 0...4 {
            time = Double(step) * 0.125
            try routes.checkReleaseDefaults()
        }
        routes.playback?.endWarmup()
    }

    func continuingWait(_ release: ListeningRelease, routes: SilentRoutes, canContinue: Bool = true) throws {
        var context = ListeningRelease.Context(now: { self.time }, sleep: {
            self.time += $0
            self.advance?(self)
        }, canContinue: canContinue)
        try release.wait(routes: routes, baseline: baseline, context: &context, event: { kind, detail in
            self.events.append("\(kind):\(detail)")
        })
    }

    var injected: ListeningRelease { ListeningRelease(processes: { self.processes }, ownPID: 1) }
    func process(_ pid: Int32, _ running: Bool, _ devices: [UInt32]) -> ListeningRelease.ProcessObservation {
        .init(pid: pid, runningOutput: running, devices: devices)
    }
}

@Test func t62MovedReleaseTransfersOnlyStableCommittedOwner() throws {
    let fixture = ReleaseFixture()
    fixture.defaults = .init(input: 10, output: 12, systemOutput: 12)
    let routes = try fixture.routes()
    try fixture.matchedMove(routes)
    fixture.busy = [13]
    fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [13])]
    let release = fixture.injected
    try fixture.continuingWait(release, routes: routes)
    let next = try fixture.routes()
    let (shared, credit) = try release.takeSharedOutput(for: next)
    #expect(shared?.requiresPairValidation == true)
    #expect(try shared?.stillOwned(nil) == true)
    #expect(credit == nil)
    #expect(fixture.events.contains { $0.contains("another process") })
}

@Test func t62MovedReleaseRejectsUnprovenRoutesAndOwners() throws {
    for variant in 0..<9 {
        let fixture = ReleaseFixture()
        fixture.defaults = .init(input: 10, output: 12, systemOutput: 12)
        let routes = try fixture.routes()
        try fixture.matchedMove(routes)
        fixture.busy = [13]
        fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [13])]
        switch variant {
        case 0: fixture.busy = [12, 13]
        case 1: fixture.busy = [12]
        case 2: fixture.busy = [10, 13]
        case 3: fixture.busy = [11, 13]
        case 4: fixture.processes = [fixture.process(2, true, [13])]
        case 5: fixture.processes = [fixture.process(1, true, [13]), fixture.process(2, true, [13])]
        case 6: fixture.rates[10] = 44100
        case 7: fixture.advance = { value in
            value.processes = [
                value.process(1, false, []), value.process(Int32(2 + Int(value.time * 8) % 2), true, [13])
            ]
        }
        default: break
        }
        #expect(throws: SilentRoutes.Blocked.busy) {
            try fixture.continuingWait(fixture.injected, routes: routes, canContinue: variant != 8)
        }
    }
}

@Test func t62MovedReleaseRejectsPairFailureAndSlowObservations() throws {
    for slow in [false, true] {
        let fixture = ReleaseFixture()
        fixture.defaults = .init(input: 10, output: 12, systemOutput: 12)
        let routes = try fixture.routes()
        try fixture.matchedMove(routes)
        fixture.busy = [13]
        fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [13])]
        if slow {
            fixture.readDelay = 0.05
        } else {
            routes.playbackHidden = { _ in fixture.time >= 1 && fixture.time < 1.25 }
        }
        let release = fixture.injected
        #expect(throws: SilentRoutes.Blocked.busy) { try fixture.continuingWait(release, routes: routes) }
        let (shared, _) = try release.takeSharedOutput(for: fixture.routes())
        #expect(shared?.requiresPairValidation == nil)
        let diagnostic = try #require(fixture.events.last { $0.hasPrefix("releaseDiagnostic:") })
        #expect(diagnostic.contains(slow ? "maxRead=" : "pairFailed=true"))
    }
}

@Test func t60PlaybackReleaseLatchesCleanupDriftAndReversal() throws {
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.playback(routes)
    fixture.defaults = .init(input: 90, output: 13, systemOutput: 12)
    fixture.advance = { value in
        if value.time >= 0.125 { value.defaults = routes.initialDefaults }
    }
    var failed = false
    var failures = 0
    try fixture.playbackWait(routes, failed: &failed, failures: &failures)
    #expect(failed)
    #expect(failures == 1)
    #expect(fixture.events.contains { $0.contains("stage=cleanup") })
    #expect(fixture.events.contains { $0.contains("Selected routes are idle.") })
}

@Test func t60PlaybackReleasePreservesEarlierFailureAndRejectsShared() throws {
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.playback(routes)
    fixture.busy = [12]
    fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [12])]
    var failed = true
    var failures = 0
    #expect(throws: SilentRoutes.Blocked.busy) {
        try fixture.playbackWait(routes, failed: &failed, failures: &failures)
    }
    #expect(failed)
    #expect(failures == 0)
    fixture.busy = []
    fixture.time = 0
    try fixture.playbackWait(routes, failed: &failed, failures: &failures)
    #expect(failed)
}

@Test func t60PlaybackReleaseRejectsSharedAfterAcceptedDefaultChange() throws {
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.playback(routes)
    try routes.playback?.begin(destinationA: false)
    fixture.defaults = .init(input: 90, output: 13, systemOutput: 12)
    for step in 0...4 {
        fixture.time = Double(step) * 0.125
        try routes.checkReleaseDefaults()
    }
    try routes.playback?.finish()
    routes.playback?.endWarmup()
    fixture.busy = [12]
    fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [12])]
    var failed = false
    var failures = 0
    #expect(throws: SilentRoutes.Blocked.busy) {
        try fixture.playbackWait(routes, failed: &failed, failures: &failures)
    }
    #expect(!failed)
}

@Test func t60PlaybackReleaseRejectsSharedAfterAcceptedDefaultsReturn() throws {
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.playback(routes)
    for (index, output) in [UInt32(13), 12].enumerated() {
        try routes.playback?.begin(destinationA: index == 1)
        fixture.defaults = .init(input: 90, output: output, systemOutput: 12)
        for step in 0...4 {
            fixture.time = Double(index) + Double(step) * 0.125
            try routes.checkReleaseDefaults()
        }
        try routes.playback?.finish()
    }
    routes.playback?.endWarmup()
    fixture.busy = [12]
    fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [12])]
    var failed = false
    var failures = 0
    #expect(throws: SilentRoutes.Blocked.busy) {
        try fixture.playbackWait(routes, failed: &failed, failures: &failures)
    }
    #expect(!failed)
    #expect(failures == 0)
}

@Test func t60PlaybackReleaseReadFailureDoesNotHideIdle() throws {
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.playback(routes)
    fixture.failDefaults = true
    fixture.advance = { value in value.failDefaults = false }
    var failed = false
    var failures = 0
    try fixture.playbackWait(routes, failed: &failed, failures: &failures)
    #expect(failed)
    #expect(failures == 1)
    #expect(fixture.events.contains { $0.contains("Selected routes are idle.") })
}

@Test func t60PlaybackReleaseDoesNotHideInvalidOrBusyRoutes() throws {
    for invalid in [true, false] {
        let fixture = ReleaseFixture()
        let routes = try fixture.routes()
        fixture.playback(routes)
        fixture.defaults = .init(input: 90, output: 13, systemOutput: 12)
        fixture.changedUID = invalid
        fixture.busy = invalid ? [] : [13]
        var failed = false
        var failures = 0
        if invalid {
            #expect(throws: SilentRoutes.Blocked.deviceChanged) {
                try fixture.playbackWait(routes, failed: &failed, failures: &failures)
            }
        } else {
            #expect(throws: SilentRoutes.Blocked.busy) {
                try fixture.playbackWait(routes, failed: &failed, failures: &failures)
            }
        }
        #expect(failed)
        #expect(failures == 1)
    }
}

@Test func t60ReleaseDistinguishesSharedDefaultFromIdle() throws {
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.busy = [12]
    fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [12])]
    try fixture.wait(fixture.injected, routes: routes)
    #expect(fixture.time >= 0.5)
    #expect(fixture.events.last?.contains("another process") == true)
    fixture.time = 0
    #expect(throws: SilentRoutes.Blocked.busy) { try fixture.wait(.strict, routes: routes) }
}

@Test func t60ReleaseRequiresPositiveAttributionAndIdleOtherRoutes() throws {
    for variant in 0..<8 {
        let fixture = ReleaseFixture()
        let routes = try fixture.routes()
        fixture.busy = [12]
        fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [12])]
        switch variant {
        case 0: fixture.processes = []
        case 1: fixture.processes = [fixture.process(2, true, [12])]
        case 2: fixture.processes = [fixture.process(1, true, [12]), fixture.process(2, true, [12])]
        case 3: fixture.processes = [fixture.process(1, false, []), fixture.process(2, false, [12])]
        case 4: fixture.processes = [fixture.process(1, false, []), fixture.process(2, true, [13])]
        case 5: fixture.busy = [13]
        case 6: fixture.busy = [10, 12]
        default: fixture.processes = [fixture.process(1, false, []), fixture.process(0, true, [12])]
        }
        #expect(throws: SilentRoutes.Blocked.busy) { try fixture.wait(fixture.injected, routes: routes) }
    }
}

@Test func t60ReleaseRestartsStabilityAfterResumedActivity() throws {
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.advance = { fixture in
        fixture.busy = fixture.time >= 0.375 && fixture.time < 1 ? [13] : []
    }
    try fixture.wait(.strict, routes: routes)
    #expect(fixture.time >= 1.5)
    #expect(fixture.events.last == "Selected routes are idle.")
}

@Test func t60ReleaseRejectsChangedRoutesDefaultsAndProfiles() throws {
    for variant in 0..<5 {
        let fixture = ReleaseFixture()
        let routes = try fixture.routes()
        switch variant {
        case 0: fixture.defaults = .init(input: 90, output: 13, systemOutput: 12)
        case 1: fixture.changedUID = true
        case 2: fixture.alive = false
        case 3: fixture.transport = 0
        default: fixture.rate = 44100
        }
        if variant == 0 {
            #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.wait(.strict, routes: routes) }
        } else if variant == 4 {
            #expect(throws: SilentRoutes.Blocked.busy) { try fixture.wait(.strict, routes: routes) }
        } else {
            #expect(throws: SilentRoutes.Blocked.deviceChanged) { try fixture.wait(.strict, routes: routes) }
        }
    }
}

@Test func t60ReleaseWaitsForOutputProfileToReturn() throws {
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.rate = 44100
    fixture.advance = { fixture in
        if fixture.time >= 1 { fixture.rate = 48000 }
    }
    try fixture.wait(.strict, routes: routes)
    #expect(fixture.time >= 1.5)
}

@Test func t60ReleaseDelayedReadsResetStabilityAndRespectDeadline() throws {
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.readDelay = 0.1
    #expect(throws: SilentRoutes.Blocked.busy) { try fixture.wait(.strict, routes: routes) }
    #expect(fixture.time >= 8)

    fixture.time = 0
    fixture.readDelay = 3
    #expect(throws: SilentRoutes.Blocked.busy) { try fixture.wait(.strict, routes: routes) }
}

@Test func t60ReleaseRejectsStaleClockAndPropagatesFailures() throws {
    enum Failure: Error { case process, event }
    let fixture = ReleaseFixture()
    let routes = try fixture.routes()
    fixture.busy = [12]
    let failing = ListeningRelease(processes: { throw Failure.process }, ownPID: 1)
    #expect(throws: Failure.process) { try fixture.wait(failing, routes: routes) }
    var context = ListeningRelease.Context(now: { 0 }, sleep: { _ in })
    #expect(throws: Failure.event) {
        try ListeningRelease.strict.wait(routes: routes, baseline: fixture.baseline, context: &context,
                                         event: { _, _ in throw Failure.event })
    }
    #expect(throws: ListeningRelease.Problem.invalidClock) {
        try ListeningRelease.strict.wait(routes: routes, baseline: fixture.baseline, context: &context,
                                         event: { _, _ in })
    }
}
