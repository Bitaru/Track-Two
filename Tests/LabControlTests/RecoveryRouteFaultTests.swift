import CoreAudio
import Testing

@testable import LabControl

@Test func t40WakeAlertFaultDetailsAreCanonical() {
    let expected = AudioDefaults(input: 10, output: 11, systemOutput: 12)
    let cases: [(AudioDefaults, String)] = [
        (.init(input: 0, output: 11, systemOutput: 12), "microphone=missing"),
        (.init(input: 10, output: 0, systemOutput: 0), "playback=missing alerts=missing"),
        (.init(input: 20, output: 21, systemOutput: 22),
         "microphone=changed playback=changed alerts=changed"),
        (.init(input: 0, output: 21, systemOutput: 0),
         "microphone=missing playback=changed alerts=missing")
    ]
    for (value, detail) in cases {
        #expect(RecoveryRouteFault.mismatch(value, expected: expected).detail == detail)
        #expect(RecoveryRouteFault.accepts(detail))
    }
    let faults: [RecoveryRouteFault] = [
        .alertIneligible, .alertIdentity, .alertUnverified, .alertRead(selector: 42, status: -7)
    ]
    for fault in faults {
        #expect(RecoveryRouteFault.accepts(fault.detail))
    }
    for invalid in ["", "alerts=changed microphone=missing", "microphone=changed microphone=missing",
                    "alerts=read selector=042 status=-7", "alerts=read selector=42 status=-0",
                    "alerts=read selector=42 status=-7 secret", "microphone=read selector=42 status=1",
                    "alerts=changed uid=secret", "alerts=read selector=4294967296 status=0"] {
        #expect(!RecoveryRouteFault.accepts(invalid))
    }
}

@Test func t40WakeAlertDefaultPropertyReadRoles() {
    let selectors: [(UInt32, String)] = [
        (kAudioHardwarePropertyDefaultInputDevice, "microphone"),
        (kAudioHardwarePropertyDefaultOutputDevice, "playback"),
        (kAudioHardwarePropertyDefaultSystemOutputDevice, "alerts")
    ]
    for (selector, role) in selectors {
        var failure = RecoveryReadFailure(status: -42, selector: selector)
        failure.deviceID = UInt32(kAudioObjectSystemObject)
        let detail = RecoveryRouteFault.readDetail(failure)
        #expect(detail == "\(role)=read selector=\(selector) status=-42")
        #expect(detail.map(RecoveryRouteFault.accepts) == true)
        failure.deviceID = 99
        #expect(RecoveryRouteFault.readDetail(failure) == nil)
    }
    #expect(RecoveryRouteFault.readDetail(.init(status: -1, selector: 123)) == nil)
}

private final class WakeAlertFaultFixture {
    let trial = SilentTrialFixture()
    var value = AudioDefaults(input: 11, output: 13, systemOutput: 90)
    var failure: (any Error)?
    var time = 0.0
    var events: [String] = []

    func routes() throws -> SilentRoutes {
        let routes = try trial.trial(defaults: {
            if let failure = self.failure { throw failure }
            return self.value
        }).routes
        routes.startupProbe = StartupRouteProbe(isBuiltIn: { _ in true }, profile: { _ in .unknown })
        routes.beginBridgeDefaults(now: { self.time }, event: { self.events.append($0) }, recovery: true)
        return routes
    }

    func inspect(_ routes: SilentRoutes, at time: Double) throws {
        self.time = time
        _ = try routes.inspect(aInput: false, bInput: true, aOutput: false, bOutput: false)
    }

    func align(_ routes: SilentRoutes) throws {
        value = AudioDefaults(input: 11, output: 13, systemOutput: 13)
        for time in [0.0, 0.25, 0.5] { try inspect(routes, at: time) }
    }
}

@Test func t40WakeAlertReadAndCommitFailuresRemainDistinct() throws {
    let fixture = WakeAlertFaultFixture()
    let routes = try fixture.routes()
    fixture.failure = RecoveryRouteFault.alertIdentity
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, at: 0) }
    #expect(routes.defaultFailure == "alerts=identity")
    fixture.failure = RecoveryReadFailure(status: -7, selector: kAudioHardwarePropertyDefaultOutputDevice)
    #expect(throws: RecoveryReadFailure.self) { try fixture.inspect(routes, at: 0.1) }
    let readDetail = "playback=read selector=\(kAudioHardwarePropertyDefaultOutputDevice) status=-7"
    #expect(routes.defaultFailure == readDetail)

    let commitFixture = WakeAlertFaultFixture()
    let committing = try commitFixture.routes()
    committing.commitAlignment = { _ in throw RecoveryRouteFault.alertUnverified }
    try commitFixture.align(committing)
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try committing.finishBridgeDefaults() }
    #expect(committing.defaultFailure == "alerts=unverified")
    #expect(commitFixture.events == ["changing"])
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try commitFixture.inspect(committing, at: 0.6) }
    #expect(committing.defaultFailure == "alerts=changed")
}

@Test func t40WakeAlertCommitReadFailureHasNoFalseSuccess() throws {
    let fixture = WakeAlertFaultFixture()
    let routes = try fixture.routes()
    routes.commitAlignment = { _ in
        throw RecoveryReadFailure(status: -99, selector: kAudioHardwarePropertyDefaultInputDevice)
    }
    try fixture.align(routes)
    #expect(throws: RecoveryReadFailure.self) { try routes.finishBridgeDefaults() }
    let expected = "microphone=read selector=\(kAudioHardwarePropertyDefaultInputDevice) status=-99"
    #expect(routes.defaultFailure == expected)
    #expect(fixture.events == ["changing"])
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, at: 0.6) }
    #expect(routes.defaultFailure == "alerts=changed")
}

@Test func t40WakeAlertPinnedDefaultsChangedIsNotUnavailable() throws {
    let fixture = WakeAlertFaultFixture()
    let routes = try fixture.routes()
    fixture.failure = SilentRoutes.Blocked.defaultsChanged
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try fixture.inspect(routes, at: 0) }
    #expect(routes.defaultFailure != "unavailable")
}

@Test func t40WakeAlertLateCommitCannotSucceed() throws {
    let fixture = WakeAlertFaultFixture()
    let routes = try fixture.routes()
    var committed = false
    routes.commitAlignment = { _ in committed = true }
    try fixture.align(routes)
    fixture.time = 0.76
    #expect(throws: SilentRoutes.Blocked.defaultsChanged) { try routes.finishBridgeDefaults() }
    #expect(!committed)
    #expect(fixture.events == ["changing", "unsettled"])
}
