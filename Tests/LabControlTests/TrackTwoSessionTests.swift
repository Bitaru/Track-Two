import ConversationCore
import CoreAudio
import Foundation
import Testing

@testable import LabControl

private func t61PairDevices(_ address: String, _ id: UInt32) -> [Endpoint] {
    [
        Endpoint(uid: address + ":input", deviceID: id, name: "Headphones",
                 transport: kAudioDeviceTransportTypeBluetooth, inputChannels: 1, outputChannels: 0),
        Endpoint(uid: address + ":output", deviceID: id + 1, name: "Headphones",
                 transport: kAudioDeviceTransportTypeBluetooth, inputChannels: 0, outputChannels: 2)
    ]
}

@Test @MainActor func t61ReadyPairGuardRevalidatesAndRejectsLateApproval() throws {
    let first = t61PairDevices("AA-BB-CC-00-00-01", 10)
    let second = t61PairDevices("AA-BB-CC-00-00-02", 20)
    var devices = first + second
    let setup = ListeningSetup(loadInventory: { devices })
    let original = try #require(setup.selection())
    let guardPair = TrackTwoPairGuard(setup: setup, original: original)
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, macAudioAvailable: true)
    model.validateStart = { guardPair.approvalAllowed() }
    model.conversation = true

    devices = first
    setup.refresh()
    #expect(ListeningPanel.State.status(for: model, popoverShown: true, validPair: setup.canContinue)
        .description.contains("Choose headphones"))
    model.start()
    #expect(model.approved == nil && model.phase == .ready)
    #expect(!guardPair.approvalAllowed() && guardPair.replacement() == nil)

    devices = first + second
    setup.refresh()
    #expect(guardPair.approvalAllowed())
    #expect(ListeningPanel.State.status(for: model, popoverShown: true, validPair: setup.canContinue)
        .description.contains("Ready"))
    setup.swap()
    let replacement = try #require(guardPair.replacement())
    #expect(TrackTwoPair(replacement) != TrackTwoPair(original))
    let replacementGuard = TrackTwoPairGuard(setup: setup, original: replacement)
    #expect(replacementGuard.approvalAllowed())
    model.start()
    #expect(model.approved == nil && model.phase == .ready)

    setup.swap()
    model.stop()
    model.start()
    #expect(model.approved == nil && model.stopped)
}

@Test @MainActor func t60ListeningIndependentMix() {
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized)
    model.setMovieA(0.2)
    model.setPartnerA(0.3)
    #expect(model.mix.movieA == 0.2 && model.mix.movieB == 0.6)
    #expect(model.mix.partnerA == 0.3 && model.mix.partnerB == 1)
    model.setMovieB(0.8)
    model.setPartnerB(0.9)
    #expect(model.mix.movieA == 0.2 && model.mix.movieB == 0.8)
    #expect(model.mix.partnerA == 0.3 && model.mix.partnerB == 0.9)
}

@Test @MainActor func t60DismissalHintSurvivesOnlyForAcknowledgedPair() throws {
    let suite = "t60-hint-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func mixer(_ key: String) -> ListeningModel {
        ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, defaults: defaults, pairKey: key)
    }
    let initial = mixer("ab")
    initial.start()
    initial.stop()
    #expect(!mixer("ab").hintDismissed)
    let next = mixer("ab")
    next.start()
    next.phase = .listening
    next.dismissHint()
    #expect(mixer("ab").hintDismissed && !mixer("ba").hintDismissed)
}

@Test @MainActor func t60TrackTwoOnlySharesMacAudioWithinTrialLimit() {
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, macAudioAvailable: true)
    model.finishChoosingFile(URL(fileURLWithPath: "/clip.wav"))
    model.duration = .thirtyMinutes
    model.start()
    #expect(model.approved?.source == .macAudio && model.approved?.duration == .trial)
    let sample = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, macAudioAvailable: true)
    sample.source = .sample
    sample.start()
    #expect(!sample.canStart && sample.approved == nil)
}

@Test func t60TrackTwoStopPreventsLateModeChange() {
    let handoff = ListeningPlayback.Handoff<Int>(mix: ListeningMix())
    handoff.markStarted(conversation: false, duration: .trial)
    #expect(handoff.requestMode(true, current: false))
    #expect(handoff.switching())
    handoff.publish(mix: ListeningMix(), stopped: true)
    #expect(handoff.consumeChange(allowed: true) == nil)
    #expect(!handoff.requestMode(true, current: false))
    #expect(handoff.stopped())
}

@Test func t60TrackTwoRebuildPreservesOriginalDeadlineInBothDirections() {
    var session = TrackTwoSession()
    session.started(at: 100, duration: .fiveMinutes)
    #expect(session.end == 400)
    let enable = session.request(true, current: false, allowed: true)
    #expect(enable)
    #expect(session.next(afterCleanRelease: true, at: 150, allowed: true) == true)
    session.started(at: 150, duration: .thirtyMinutes)
    #expect(session.end == 400)
    let disable = session.request(false, current: true, allowed: false)
    #expect(disable)
    #expect(session.next(afterCleanRelease: true, at: 399, allowed: false) == false)
    session.started(at: 399, duration: .thirtyMinutes)
    #expect(session.end == 400)
    let late = session.request(true, current: false, allowed: true)
    #expect(late)
    #expect(session.next(afterCleanRelease: true, at: 400, allowed: true) == nil)
    #expect(session.next(afterCleanRelease: true, at: 399, allowed: true) == nil)
}

#if TRACK_TWO_BETA
@Test func t62MovieRepeatedModeChangesKeepFirstDeadline() {
    var session = TrackTwoSession()
    session.started(at: 100, duration: .movie)
    let deadline = 100 + ListeningDuration.movie.rawValue
    var current = false
    for time in [101.0, 500.0, deadline - 1, deadline - 0.001] {
        let next = !current
        let accepted = session.request(next, current: current, allowed: true)
        let change = session.next(afterCleanRelease: true, at: time, allowed: true)
        #expect(accepted)
        #expect(change == next)
        session.started(at: time, duration: .movie)
        #expect(session.end == deadline)
        current = next
    }
    let acceptedAtEnd = session.request(!current, current: current, allowed: true)
    let changeAtEnd = session.next(afterCleanRelease: true, at: deadline, allowed: true)
    #expect(acceptedAtEnd)
    #expect(changeAtEnd == nil)
    #expect(session.end == deadline)
}

@Test func t62MovieSleepAndStopCancelPendingChangesNearDeadline() {
    for reason in [TrackTwoSession.Exit.sleep, .stop] {
        for time in [10_799.999, 10_800.0, 10_800.001] {
            var session = TrackTwoSession()
            session.started(at: 0, duration: .movie)
            let accepted = session.request(true, current: false, allowed: true)
            #expect(accepted)
            session.stop(reason)
            let change = session.next(afterCleanRelease: true, at: time, allowed: true)
            #expect(change == nil)
            session.started(at: time, duration: .movie)
            #expect(session.end == 10_800 && session.exit == reason)
            let lateRequest = session.request(true, current: false, allowed: true)
            #expect(!lateRequest)
        }
    }
}
#endif

@Test func t60TrackTwoRejectsUnsafeReleaseAndRevokedPermission() {
    var session = TrackTwoSession()
    let beforeStart = session.request(true, current: false, allowed: true)
    session.started(at: 0, duration: .trial)
    let denied = session.request(true, current: false, allowed: false)
    let unchanged = session.request(false, current: false, allowed: true)
    let accepted = session.request(true, current: false, allowed: true)
    let duplicate = session.request(true, current: false, allowed: true)
    #expect(!beforeStart && !denied && !unchanged && accepted && !duplicate)
    #expect(session.next(afterCleanRelease: false, at: 1, allowed: true) == nil)
    #expect(session.next(afterCleanRelease: true, at: 1, allowed: true) == nil)
    let retry = session.request(true, current: false, allowed: true)
    #expect(retry)
    #expect(session.next(afterCleanRelease: true, at: 2, allowed: false) == nil)
    #expect(session.next(afterCleanRelease: true, at: 2, allowed: true) == nil)
}

@Test func t60TrackTwoExitCancelsPendingAndRejectsLateCallbacks() {
    for reason in [TrackTwoSession.Exit.stop, .changePair, .sleep, .quit, .permissionLost, .updates] {
        var session = TrackTwoSession()
        session.started(at: 0, duration: .trial)
        let accepted = session.request(true, current: false, allowed: true)
        #expect(accepted)
        session.stop(reason)
        #expect(session.exit == reason)
        #expect(session.requested == nil)
        #expect(session.next(afterCleanRelease: true, at: 1, allowed: true) == nil)
        let stale = session.request(true, current: false, allowed: true)
        #expect(!stale)
        session.stop(.stop)
        #expect(session.exit == reason)
        session.stop(.quit)
        #expect(session.exit == .quit)
    }
}

@Test @MainActor func t60SessionControlsAndHandoffKeepMuteSeparateFromConversation() throws {
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, macAudioAvailable: true)
    let handoff = ListeningPlayback.Handoff<Int>(mix: model.mix)
    model.playbackChanged = { mix, stopped in handoff.publish(mix: mix, stopped: stopped) }
    model.conversation = true
    model.start()
    #expect(model.approved?.conversation == true)
    model.setMuted(true)
    #expect(handoff.mix().muted && model.approved?.conversation == true)
    #expect(!handoff.stopped())
    model.setMuted(false)
    #expect(!handoff.mix().muted && model.approved?.conversation == true)

    let before = handoff.mix()
    model.setPartnerA(0.25)
    #expect(handoff.mix().partnerA == 0.25)
    #expect(handoff.mix().partnerB == before.partnerB)
    #expect(handoff.mix().movieA == before.movieA && handoff.mix().movieB == before.movieB)
    model.setMovieB(0.75)
    #expect(handoff.mix().movieB == 0.75)
    #expect(handoff.mix().movieA == before.movieA && handoff.mix().partnerA == 0.25)
    #expect(handoff.mix().partnerB == before.partnerB)

    model.reconfigure(ListeningChoice(source: .macAudio, conversation: false))
    #expect(model.approved?.conversation == false && !model.conversation)
    #expect(!handoff.mix().muted && !handoff.stopped())
    model.setMuted(true)
    #expect(model.approved?.conversation == false && handoff.mix().muted)

    handoff.markStarted(conversation: false, duration: .trial)
    #expect(handoff.requestMode(true, current: false))
    var events: [(String, String)] = []
    let record: (String, String) -> Void = { events.append(($0, $1)) }
    try handoff.forwardEvent("teardownContext", "trigger=cancelled localStop=false", event: record)
    try handoff.forwardEvent("other", "unchanged", event: record)
    #expect(events[0].0 == "teardownContext")
    #expect(events[0].1 == "trigger=cancelled localStop=false modeChangeQueued=true")
    #expect(events[1].0 == "other" && events[1].1 == "unchanged")
    #expect(handoff.switching())

    model.stop()
    #expect(handoff.stopped() && model.approved == nil)
    try handoff.forwardEvent("teardownContext", "trigger=cancelled localStop=true", event: record)
    #expect(events[2].1 == "trigger=cancelled localStop=true modeChangeQueued=false")
    #expect(!handoff.switching())
    model.reconfigure(ListeningChoice(source: .macAudio, conversation: true))
    #expect(model.approved == nil && !model.conversation && handoff.mix().muted)
    model.setMuted(false)
    #expect(handoff.stopped())
}
