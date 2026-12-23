import ConversationCore
import CoreAudio
import Foundation
import Testing

@testable import LabControl

private func t50RouteEndpoint(
    _ state: RouteEndpoint.State, _ id: UInt32? = nil,
    idle: Bool? = nil
) -> RouteEndpoint {
    RouteEndpoint(state: state, id: id, idle: idle)
}

private func t50RouteSnapshot(
    aInput: RouteEndpoint = t50RouteEndpoint(.absent),
    aOutput: RouteEndpoint = t50RouteEndpoint(.absent),
    bInput: RouteEndpoint = t50RouteEndpoint(.visible, 3, idle: true),
    bOutput: RouteEndpoint = t50RouteEndpoint(.visible, 4, idle: true),
    aProfile: RouteSnapshot.Profile = .unknown,
    bProfile: RouteSnapshot.Profile = .media,
    defaultB: Bool? = true
) -> RouteSnapshot {
    RouteSnapshot(
        aInput: aInput, aOutput: aOutput, bInput: bInput, bOutput: bOutput,
        aProfile: aProfile, bProfile: bProfile, bIsDefaultOutput: defaultB)
}

private func t50RouteQualify(
    _ guide: inout RouteGuide, _ snapshot: RouteSnapshot,
    from start: Double = 0
) -> RouteGuide.Action {
    var result: RouteGuide.Action = .wait
    for step in 0...4 { result = guide.observe(snapshot, at: start + Double(step) * 0.125) }
    return result
}

@Test func t50RouteWaitsForPhysicalIdleDefaultB() {
    let candidates = [
        t50RouteSnapshot(bInput: t50RouteEndpoint(.absent)),
        t50RouteSnapshot(bProfile: .virtual),
        t50RouteSnapshot(bProfile: .unknown),
        t50RouteSnapshot(defaultB: false),
        t50RouteSnapshot(defaultB: nil),
        t50RouteSnapshot(bInput: t50RouteEndpoint(.visible, 3, idle: false)),
        t50RouteSnapshot(aInput: t50RouteEndpoint(.unknown))
    ]
    for candidate in candidates {
        var guide = RouteGuide()
        #expect(t50RouteQualify(&guide, candidate) == .wait)
    }
    var guide = RouteGuide()
    for step in 0...20 {
        #expect(guide.observe(t50RouteSnapshot(bProfile: .virtual), at: Double(step) * 0.125) == .wait)
    }
    #expect(t50RouteQualify(&guide, t50RouteSnapshot(), from: 2.625) == .connectA)
}

@Test func t50RouteRejectsEarlyAndHiddenA() {
    var early = RouteGuide()
    #expect(
        early.observe(t50RouteSnapshot(aInput: t50RouteEndpoint(.visible, 1, idle: true)), at: 0)
            == .finish("earlyA"))
    var hidden = RouteGuide()
    #expect(
        hidden.observe(t50RouteSnapshot(aOutput: t50RouteEndpoint(.hidden)), at: 0)
            == .finish("hiddenA"))
}

@Test func t50RouteStabilityResetsOnIdentityAndObservationGap() {
    var guide = RouteGuide()
    let first = t50RouteSnapshot()
    #expect(guide.observe(first, at: 0) == .wait)
    #expect(guide.observe(first, at: 0.125) == .wait)
    let replaced = t50RouteSnapshot(bInput: t50RouteEndpoint(.visible, 8, idle: true))
    #expect(guide.observe(replaced, at: 0.25) == .wait)
    #expect(guide.observe(replaced, at: 0.5) == .wait)
    #expect(guide.observe(replaced, at: 0.875) == .wait)
    #expect(guide.observe(replaced, at: 1) == .wait)
    #expect(guide.observe(replaced, at: 1.125) == .wait)
    #expect(guide.observe(replaced, at: 1.25) == .wait)
    #expect(guide.observe(replaced, at: 1.375) == .connectA)
    #expect(guide.observe(replaced, at: 1.5) == .wait)
}

@Test func t50RoutePartialPublicationAndDefaultSwitch() {
    var guide = RouteGuide()
    #expect(t50RouteQualify(&guide, t50RouteSnapshot()) == .connectA)
    let input = t50RouteEndpoint(.visible, 1, idle: true)
    let output = t50RouteEndpoint(.visible, 2, idle: true)
    #expect(guide.observe(t50RouteSnapshot(aInput: input, aOutput: t50RouteEndpoint(.hidden)), at: 0.625) == .wait)
    #expect(guide.observe(t50RouteSnapshot(aInput: input, aOutput: t50RouteEndpoint(.unknown)), at: 0.75) == .wait)
    for step in 0...4 {
        let snapshot = t50RouteSnapshot(
            aInput: input, aOutput: output, aProfile: .voice,
            defaultB: step == 0 ? true : false)
        let action = guide.observe(snapshot, at: 0.875 + Double(step) * 0.125)
        #expect(action == (step == 4 ? .finish("ready") : .wait))
    }
}

@Test func t50RouteStopsIfBIsLostOrReplaced() {
    let faults = [
        t50RouteSnapshot(bInput: t50RouteEndpoint(.absent)),
        t50RouteSnapshot(bInput: t50RouteEndpoint(.visible, 9, idle: true)),
        t50RouteSnapshot(bProfile: .virtual),
        t50RouteSnapshot(bOutput: t50RouteEndpoint(.visible, 4, idle: false))
    ]
    for fault in faults {
        var guide = RouteGuide()
        #expect(t50RouteQualify(&guide, t50RouteSnapshot()) == .connectA)
        #expect(guide.observe(fault, at: 0.625) == .finish("lostB"))
    }
}

@Test func t50RouteDoesNotAcceptChangedAIdentity() {
    var guide = RouteGuide()
    #expect(t50RouteQualify(&guide, t50RouteSnapshot()) == .connectA)
    let first = t50RouteSnapshot(aInput: t50RouteEndpoint(.visible, 1, idle: true))
    let replaced = t50RouteSnapshot(aInput: t50RouteEndpoint(.visible, 9, idle: true))
    #expect(guide.observe(first, at: 0.625) == .wait)
    #expect(guide.observe(replaced, at: 0.75) == .finish("changedA"))
}

@Test func t50RouteReportsAreRedactedAndRequireValidIDs() throws {
    let endpoint = t50RouteEndpoint(.visible, 987654, idle: true)
    let data = try JSONEncoder().encode(endpoint)
    let text = try #require(String(data: data, encoding: .utf8))
    #expect(!text.contains("987654"))
    let invalid = t50RouteSnapshot(
        aInput: endpoint, aOutput: endpoint,
        bInput: t50RouteEndpoint(.visible, 0, idle: true),
        aProfile: .media)
    #expect(!invalid.ready)
}

func t50RouteSelection() -> Selection {
    Selection(
        schemaVersion: 1,
        participantA: .init(inputUID: "AA-BB-CC-DD-EE-01:input", outputUID: "AA-BB-CC-DD-EE-01:output"),
        participantB: .init(inputUID: "AA-BB-CC-DD-EE-02:input", outputUID: "AA-BB-CC-DD-EE-02:output"))
}

func t50RouteProbe(
    selection: Selection, includeA: @escaping () -> Bool = { true },
    onRead: @escaping () throws -> Void = {}, busy: Bool = false,
    profile: UInt32 = 0x7461_636c
) -> RouteProbe {
    let uids = [
        selection.participantA.inputUID, selection.participantA.outputUID,
        selection.participantB.inputUID, selection.participantB.outputUID
    ]
    let devices = uids.enumerated().map { index, uid in
        Endpoint(
            uid: uid, deviceID: UInt32(index + 1), name: "",
            transport: kAudioDeviceTransportTypeBluetooth, inputChannels: 1, outputChannels: 1)
    }
    return RouteProbe(
        list: {
            try onRead()
            return includeA() ? devices : Array(devices.dropFirst(2))
        },
        translate: { uid in
            guard let index = uids.firstIndex(of: uid), index >= 2 || includeA() else { return nil }
            return UInt32(index + 1)
        },
        uid: { id in uids[Int(id) - 1] }, hidden: { _ in false },
        idle: { _ in !busy }, profile: { _ in profile }, defaultOutput: { 4 })
}

@Test func t50RouteOneShotReasonsDescribeObservation() throws {
    let selection = t50RouteSelection()
    let absent = t50RouteProbe(selection: selection, includeA: { false })
    let unknown = t50RouteProbe(selection: selection, onRead: { throw Selection.Problem.unavailable("") })
    let busy = t50RouteProbe(selection: selection, busy: true)
    let virtual = t50RouteProbe(selection: selection, profile: 0x686e_6574)
    let unknownProfile = t50RouteProbe(selection: selection, profile: 0)
    for (probe, reason) in [
        (absent, "absentA"), (unknown, "unknownA"), (busy, "busyA"),
        (virtual, "virtualProfileA"), (unknownProfile, "unknownProfileA")
    ] {
        let report = try RoutePreparation.observe(
            selection: selection, guide: false, probe: probe,
            clock: .init(now: { 0 }, sleep: { _ in }), prompt: { _ in })
        #expect(!report.ready)
        #expect(report.reason == reason)
    }
}

@Test func t50RouteSlowReadCannotCueOrFinishAfterDeadline() throws {
    let selection = t50RouteSelection()
    for afterCue in [false, true] {
        var clock = 0.0
        var prompts: [RoutePreparation.Prompt] = []
        var reads = 0
        let probe = t50RouteProbe(
            selection: selection,
            includeA: {
                afterCue && prompts.contains(.connectA)
            },
            onRead: {
                reads += 1
                if reads == (afterCue ? 10 : 5) { clock = 45 }
            })
        let report = try RoutePreparation.observe(
            selection: selection, guide: true, probe: probe,
            clock: .init(now: { clock }, sleep: { _ in clock += 0.125 }),
            prompt: { prompts.append($0) })
        #expect(!report.ready)
        #expect(report.reason == "timeout")
        #expect(prompts.filter { $0 == .connectA }.count == (afterCue ? 1 : 0))
    }
}

@Test func t50RouteBackwardClockDuringReadCannotCue() throws {
    let selection = t50RouteSelection()
    var clock = 0.0
    var reads = 0
    var prompts: [RoutePreparation.Prompt] = []
    let probe = t50RouteProbe(
        selection: selection, includeA: { false },
        onRead: {
            reads += 1
            if reads == 5 { clock -= 0.25 }
        })
    let report = try RoutePreparation.observe(
        selection: selection, guide: true, probe: probe,
        clock: .init(now: { clock }, sleep: { _ in clock += 0.125 }),
        prompt: { prompts.append($0) })
    #expect(!report.ready)
    #expect(report.reason == "timeout")
    #expect(!prompts.contains(.connectA))
}

@Test func t50RouteRunnerBoundsFrozenClockAndValidatesBeforeReads() throws {
    let selection = t50RouteSelection()
    var reads = 0
    let probe = RouteProbe(
        list: {
            reads += 1
            return []
        }, translate: { _ in nil },
        uid: { _ in "" }, hidden: { _ in false }, idle: { _ in true },
        profile: { _ in 0 }, defaultOutput: { 0 })
    let invalid = Selection(
        schemaVersion: 2, participantA: selection.participantA,
        participantB: selection.participantB)
    #expect(throws: Selection.Problem.unsupportedVersion) {
        try RoutePreparation.observe(
            selection: invalid, guide: true, probe: probe,
            clock: .init(now: { 0 }, sleep: { _ in }), prompt: { _ in })
    }
    #expect(reads == 0)
    let report = try RoutePreparation.observe(
        selection: selection, guide: true, probe: probe,
        clock: .init(now: { 0 }, sleep: { _ in }), prompt: { _ in })
    #expect(!report.ready && report.reason == "timeout" && report.cueSeconds == nil)
}

final class T50RouteSurface: RouteGuideSurface {
    var screens: [(RouteGuideScreen, Int)] = []
    var closed = false
    var respond: (RouteGuideScreen, Int) -> RouteGuideInput = { _, _ in .started }
    func update(_ screen: RouteGuideScreen, secondsLeft: Int) -> RouteGuideInput {
        screens.append((screen, secondsLeft))
        return respond(screen, secondsLeft)
    }

    func close() { closed = true }
}

@Test func t50RouteSurfaceGatesReadsAndKeepsCountdown() throws {
    let selection = t50RouteSelection()
    let surface = T50RouteSurface()
    var time = 0.0
    var setupCalls = 0
    var reads = 0
    var prompts: [RoutePreparation.Prompt] = []
    surface.respond = { screen, _ in
        if screen == .setup {
            setupCalls += 1
            #expect(reads == 0)
            return setupCalls < 4 ? .waiting : .started
        }
        return .started
    }
    let probe = t50RouteProbe(
        selection: selection, includeA: { prompts.contains(.connectA) },
        onRead: { reads += 1 })
    let report = try RoutePreparation.observe(
        selection: selection, guide: true, probe: probe,
        clock: .init(now: { time }, sleep: { _ in time += 0.125 }),
        surface: surface, prompt: { prompts.append($0) })
    #expect(report.ready)
    #expect(prompts == [.connectB, .connectA])
    #expect(surface.closed)
    let waiting = surface.screens.filter { $0.0 == .waitingForB }
    let connecting = surface.screens.filter { $0.0 == .connectA }
    #expect(waiting.first?.1 == 45)
    #expect(!connecting.isEmpty)
    #expect((connecting.last?.1 ?? 45) <= (waiting.first?.1 ?? 0))
    #expect(surface.screens.last?.0 == .finished("ready"))
    #expect(report.elapsedSeconds < time)
}

@Test func t50RouteSurfaceSetupStopsAndExpiresWithoutReads() throws {
    for input in [RouteGuideInput.cancelled, .unavailable, .waiting] {
        let selection = t50RouteSelection()
        let surface = T50RouteSurface()
        surface.respond = { _, _ in input }
        var time = 0.0
        var reads = 0
        var prompts: [RoutePreparation.Prompt] = []
        let report = try RoutePreparation.observe(
            selection: selection, guide: true,
            probe: t50RouteProbe(selection: selection, onRead: { reads += 1 }),
            clock: .init(now: { time }, sleep: { _ in time += 1 }),
            surface: surface, prompt: { prompts.append($0) })
        let expected = input == .cancelled ? "cancelled" : input == .unavailable ? "popupUnavailable" : "setupTimeout"
        #expect(report.reason == expected)
        #expect(!report.ready && report.elapsedSeconds == 0 && reads == 0 && prompts.isEmpty)
        #expect(report.snapshot.aInput.state == .unknown)
        #expect(surface.closed)
    }
}

@Test func t50RouteSurfaceInterruptsDuringReadBeforeCueOrReady() throws {
    for input in [RouteGuideInput.cancelled, .unavailable] {
        for afterCue in [false, true] {
            let selection = t50RouteSelection()
            let surface = T50RouteSurface()
            var time = 0.0
            var interrupted = false
            var afterCueReads = 0
            var prompts: [RoutePreparation.Prompt] = []
            surface.respond = { screen, _ in
                screen == .setup || !interrupted ? .started : input
            }
            let probe = t50RouteProbe(
                selection: selection, includeA: { prompts.contains(.connectA) },
                onRead: {
                    if !afterCue { interrupted = true }
                    if prompts.contains(.connectA) {
                        afterCueReads += 1
                        if afterCueReads == 5 { interrupted = true }
                    }
                })
            let report = try RoutePreparation.observe(
                selection: selection, guide: true, probe: probe,
                clock: .init(now: { time }, sleep: { _ in time += 0.125 }),
                surface: surface, prompt: { prompts.append($0) })
            #expect(report.reason == (input == .cancelled ? "cancelled" : "popupUnavailable"))
            #expect(!report.ready && surface.closed)
            #expect(prompts.filter { $0 == .connectA }.count == (afterCue ? 1 : 0))
            #expect(
                !surface.screens.contains {
                    if case .finished = $0.0 { return true }
                    return false
                })
        }
    }
}

@Test func t50RouteSurfaceLateReadCannotCue() throws {
    let selection = t50RouteSelection()
    let surface = T50RouteSurface()
    var time = 0.0
    var prompts: [RoutePreparation.Prompt] = []
    let report = try RoutePreparation.observe(
        selection: selection, guide: true,
        probe: t50RouteProbe(selection: selection, includeA: { false }, onRead: { time += 45 }),
        clock: .init(now: { time }, sleep: { _ in time += 0.125 }),
        surface: surface, prompt: { prompts.append($0) })
    #expect(!report.ready && report.reason == "timeout")
    #expect(prompts == [.connectB])
    #expect(!surface.screens.contains { $0.0 == .connectA })
    #expect(surface.closed)
}

@Test func t50RouteInvalidInitialClockDoesNotProbe() throws {
    let selection = t50RouteSelection()
    for times in [[Double.nan], [0, Double.nan], [0, -1], [0, 45]] {
        var clockReads = 0
        var probeReads = 0
        let probe = t50RouteProbe(selection: selection, onRead: { probeReads += 1 })
        let report = try RoutePreparation.observe(
            selection: selection, guide: true, probe: probe,
            clock: .init(
                now: {
                    defer { clockReads += 1 }
                    return times[min(clockReads, times.count - 1)]
                }, sleep: { _ in }), prompt: { _ in })
        #expect(probeReads == 0)
        #expect(clockReads == times.count)
        #expect(!report.ready && report.reason == "timeout")
        #expect(report.snapshot.aInput.state == .unknown)
        #expect(report.snapshot.aOutput.state == .unknown)
        #expect(report.snapshot.bInput.state == .unknown)
        #expect(report.snapshot.bOutput.state == .unknown)
        #expect(report.snapshot.aProfile == .unknown && report.snapshot.bProfile == .unknown)
        #expect(report.snapshot.bIsDefaultOutput == nil)
    }
}
