import AppKit
import ConversationCore
import Foundation
import SwiftUI
import Testing

@testable import LabControl

@Test @MainActor func t60IndependentVolumesRestoreWithoutConsent() throws {
    let suite = "t60-listening-volumes-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                               defaults: defaults, macAudioAvailable: true)
    first.setMovieA(0.2)
    first.setPartnerA(0.3)
    first.setMovieB(0.8)
    first.setPartnerB(0.9)
    first.conversation = true
    first.start()
    first.setMuted(true)

    let fresh = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                               defaults: defaults, macAudioAvailable: true)
    #expect(fresh.mix.movieA == 0.2 && fresh.mix.movieB == 0.8)
    #expect(fresh.mix.partnerA == 0.3 && fresh.mix.partnerB == 0.9)
    #expect(!fresh.conversation && !fresh.mix.muted && fresh.approved == nil)
    #expect(fresh.duration == .trial && fresh.phase == .ready)
    fresh.start()
    #expect(fresh.approved?.conversation == false)
}
@Test @MainActor func t60PairLevelsRemainIndependent() throws {
    let suite = "t60-listening-pairs-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, defaults: defaults,
                               pairKey: "a-b")
    first.setMovieA(0.2)
    first.setPartnerB(0.3)
    let same = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, defaults: defaults,
                              pairKey: "a-b")
    let reversed = ListeningModel(nameA: "B", nameB: "A", microphoneStatus: .authorized, defaults: defaults,
                                  pairKey: "b-a")
    #expect(same.mix.movieA == 0.2 && same.mix.partnerB == 0.3)
    #expect(reversed.mix.movieA == 0.6 && reversed.mix.partnerB == 1)
}
@Test @MainActor func t60ReconfigurationWaitsForPreparationAndRespectsStop() {
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, macAudioAvailable: true)
    let choice = ListeningChoice(source: .macAudio, conversation: true)
    model.reconfigure(choice)
    #expect(model.approved == nil)
    model.requestingMicrophone = true
    model.start()
    #expect(model.approved == nil)
    model.requestingMicrophone = false
    model.start()
    model.setMuted(true)
    model.reconfigure(choice)
    #expect(model.approved?.conversation == true && model.conversation && !model.mix.muted)
    var stops = 0
    model.playbackChanged = { _, stopped in if stopped { stops += 1 } }
    model.stop()
    model.stop()
    model.reconfigure(choice)
    #expect(stops == 1 && model.approved == nil && model.stopped)
}
@Test @MainActor func t60ListeningStatusDescribesActionAndMicrophones() {
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, macAudioAvailable: true)
    let ready = ListeningPanel.State.status(for: model, popoverShown: true)
    #expect(ready.description == "Track Two: Ready. Click to close controls.")
    model.start()
    #expect(ListeningPanel.State.status(for: model, popoverShown: false).description
        == "Track Two: Preparing audio. Click to open controls.")
    model.phase = .listening
    let playback = ListeningPanel.State.status(for: model, popoverShown: false)
    #expect(playback.symbol == "speaker.wave.2")
    #expect(playback.description == "Track Two: Playback only. Microphones are off. Click to open controls.")
    model.setMuted(true)
    #expect(ListeningPanel.State.status(for: model, popoverShown: false).description == playback.description)

    let conversation = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                                      macAudioAvailable: true)
    conversation.conversation = true
    conversation.start()
    conversation.phase = .listening
    let live = ListeningPanel.State.status(for: conversation, popoverShown: true)
    #expect(live.symbol == "waveform.circle.fill")
    #expect(live.description == "Track Two: Live conversation. Microphones are on. Click to close controls.")
    conversation.setMuted(true)
    let muted = ListeningPanel.State.status(for: conversation, popoverShown: false)
    #expect(muted.symbol == "mic.slash")
    #expect(muted.description == "Track Two: Conversation muted. Microphones remain on. Click to open controls.")
    conversation.failed = true
    conversation.phase = .finished
    #expect(ListeningPanel.State.status(for: conversation, popoverShown: false).description
        == "Track Two: Listening failed. Click to open controls.")
    conversation.failed = false
    #expect(ListeningPanel.State.status(for: conversation, popoverShown: true).description
        == "Track Two: Listening finished. Click to close controls.")
}

@Test @MainActor func t60ListeningApprovalAndStop() {
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .denied, diagnostics: true)
    #expect(model.approved == nil && model.canStart)
    model.selecting = true
    model.start()
    #expect(model.approved == nil && !model.canStart)
    model.finishChoosingFile(nil)
    #expect(model.canStart && model.source == (model.macAudioAvailable ? .macAudio : .sample))
    let url = URL(fileURLWithPath: "/clip.wav")
    model.selecting = true
    model.finishChoosingFile(url)
    model.selecting = true
    model.finishChoosingFile(nil)
    #expect(model.source == .file(url))
    model.source = .sample
    model.selecting = true
    model.finishChoosingFile(nil)
    #expect(model.source == .sample)
    model.source = .file(url)
    model.conversation = true
    model.start()
    #expect(model.approved?.source == .file(url))
    #expect(model.approved?.conversation == false)
    #expect(model.phase == .preparing)
    model.stop()
    model.start()
    #expect(model.stopped && model.approved == nil)
}

@Test @MainActor func t60MacAudioRequiresExplicitStartAndKeepsMicrophonesOff() async throws {
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .denied, macAudioAvailable: true)
    #expect(model.source == .macAudio && model.approved == nil && model.canStart)
    #expect(!model.conversation)
    model.conversation = true
    model.start()
    #expect(model.approved?.source == .macAudio && model.approved?.conversation == false)
    #expect(model.phase == .preparing)
    do {
        _ = try await ListeningSource.macAudio.load()
        Issue.record("Mac Audio must not load a clip")
    } catch {
        #expect(error is MacAudioCaptureError)
    }
    model.stop()
    #expect(model.approved == nil && model.stopped && !model.canStart)
    model.start()
    #expect(model.approved == nil)
}

@Test @MainActor func t60MacAudioUnavailableDoesNotStart() {
    let app = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, macAudioAvailable: false)
    app.start()
    #expect(app.requiresNewerMacOS && !app.canStart && app.approved == nil)
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                               macAudioAvailable: false, diagnostics: true)
    #expect(model.source == .sample && model.canStart)
    model.source = .macAudio
    #expect(!model.canStart)
    model.start()
    #expect(model.approved == nil && model.phase == .ready)
    model.source = .sample
    #expect(model.canStart)
}

@Test @MainActor func t60ListeningDurationCapsAndSourceChanges() {
    for cap in ListeningDuration.allCases {
        let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                                   macAudioAvailable: true, maximumDuration: cap, diagnostics: true)
        #expect(model.duration == .trial)
        let ceiling = min(cap.rawValue, ListeningSelection.maximumDuration)
        #expect(model.allowedDurations == ListeningDuration.allCases.filter { $0.rawValue <= ceiling })
        for duration in ListeningDuration.allCases {
            model.duration = duration
            #expect(model.duration == (duration.rawValue <= ceiling ? duration : .trial))
        }
        model.source = .sample
        #expect(model.duration == .trial)
        model.duration = .thirtyMinutes
        #expect(model.duration == .trial)
        model.source = .macAudio
        #expect(model.duration == .trial)
        model.duration = cap
        model.finishChoosingFile(nil)
        #expect(model.duration == (cap.rawValue <= ceiling ? cap : .trial))
        model.finishChoosingFile(URL(fileURLWithPath: "/clip.wav"))
        #expect(model.duration == .trial)
        model.start()
        #expect(model.approved?.duration == .trial)
    }
}

@Test @MainActor func t60ListeningDurationIsNotStored() throws {
    let suite = "t60-listening-duration-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(1800, forKey: "listening.duration")
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                               defaults: defaults, macAudioAvailable: true, diagnostics: true)
    #expect(model.duration == .trial)
    model.duration = .fiveMinutes
    model.setMovieA(0.5)
    #expect(defaults.integer(forKey: "listening.duration") == 1800)
    defaults.removeObject(forKey: "listening.duration")
    model.setDucking(true)
    #expect(defaults.object(forKey: "listening.duration") == nil)
    let fresh = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                               defaults: defaults, macAudioAvailable: true)
    #expect(fresh.duration == .trial)
}

@Test @MainActor func t60ListeningDurationApprovalAndCancellation() {
    let cancelled = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, macAudioAvailable: true)
    cancelled.duration = .fiveMinutes
    cancelled.stop()
    cancelled.start()
    #expect(cancelled.approved == nil && cancelled.stopped)

    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                               macAudioAvailable: true, diagnostics: true)
    model.duration = .thirtyMinutes
    model.conversation = true
    model.start()
    #expect(model.approved?.duration == .thirtyMinutes)
    #expect(model.approved?.conversation == true)
    model.duration = .trial
    model.conversation = false
    model.source = .sample
    #expect(model.approved?.duration == .thirtyMinutes)
    #expect(model.approved?.source == .macAudio && model.approved?.conversation == true)
    model.stop()
    #expect(model.approved == nil && model.stopped)
    model.start()
    #expect(model.approved == nil)
}

@Test @MainActor func t60RestoredDuckingSurvivesConversationAndStart() throws {
    let suite = "t60-listening-ducking-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: "listening.ducking")

    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                               defaults: defaults, macAudioAvailable: true)
    #expect(!model.mix.ducking && !model.conversation && !model.mix.muted)
    model.conversation = true
    #expect(!model.mix.ducking)
    model.start()
    #expect(model.approved?.conversation == true && !model.mix.ducking)
    model.phase = .listening
    model.setMuted(true)
    model.setDucking(true)
    #expect(defaults.bool(forKey: "listening.ducking"))
    let enabled = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                                 defaults: defaults, macAudioAvailable: true)
    #expect(enabled.mix.ducking && !enabled.conversation && !enabled.mix.muted)
    model.setDucking(false)
    #expect(!defaults.bool(forKey: "listening.ducking"))

    let fresh = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized,
                               defaults: defaults, macAudioAvailable: true)
    #expect(!fresh.mix.ducking && !fresh.conversation && !fresh.mix.muted)
    #expect(defaults.object(forKey: "listening.conversation") == nil)
    #expect(defaults.object(forKey: "listening.muted") == nil)
}

@Test @MainActor func t60MicrophoneAvailabilityKeepsPlaybackAvailable() {
    let instructions: [(PermissionSnapshot.Status, String)] = [
        (.notDetermined, "Allow microphone access"),
        (.denied, "System Settings > Privacy & Security > Microphone"),
        (.restricted, "administrator"),
        (.unknown, "System Settings > Privacy & Security > Microphone")
    ]
    for (status, text) in instructions {
        let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: status, macAudioAvailable: true)
        #expect(!model.microphoneAllowed)
        #expect(model.microphoneInstruction?.contains(text) == true)
        #expect(!model.conversation && model.canStart)
        model.conversation = true
        model.start()
        #expect(model.approved?.conversation == false)
        #expect(model.approved?.source == .macAudio)
    }
    let allowed = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized)
    #expect(allowed.microphoneAllowed && allowed.microphoneInstruction == nil)
    #expect(!allowed.conversation)
}
