import AppKit
import Combine
import ConversationCore
import Foundation
import UniformTypeIdentifiers

struct ListeningChoice: Sendable {
    let source: ListeningSource
    let conversation: Bool
    let duration: ListeningDuration

    init(source: ListeningSource, conversation: Bool, duration: ListeningDuration = .trial) {
        self.source = source
        self.conversation = conversation
        self.duration = duration
    }
}

@MainActor final class ListeningModel: ObservableObject {
    enum Phase { case ready, preparing, listening, finished }
    private(set) var nameA: String
    private(set) var nameB: String
    let supportsConversation: Bool
    @Published var microphoneStatus: PermissionSnapshot.Status
    var microphoneAllowed: Bool { supportsConversation && microphoneStatus == .authorized }
    var microphoneInstruction: String? {
        guard supportsConversation else { return nil }
        switch microphoneStatus {
        case .notDetermined: return "Allow microphone access to use Conversation."
        case .denied:
            return "Allow Track Two in System Settings > Privacy & Security > Microphone."
        case .restricted: return "Ask your administrator to allow microphone access."
        case .unknown: return "Check microphone access in System Settings > Privacy & Security > Microphone."
        case .authorized: return nil
        }
    }
    let macAudioAvailable: Bool
    let diagnostics: Bool
    var requiresNewerMacOS: Bool { !diagnostics && !macAudioAvailable }
    let maximumDuration: ListeningDuration
    let allowedDurations: [ListeningDuration]
    private let defaults: UserDefaults?
    private let gainPrefix: String
    @Published var phase: Phase = .ready {
        didSet { if phase != oldValue { statusChanged?() } }
    }
    @Published var source: ListeningSource {
        didSet {
            if source != .macAudio { duration = .trial }
        }
    }
    @Published private var storedDuration: ListeningDuration = .trial
    var duration: ListeningDuration {
        get { storedDuration }
        set {
            storedDuration = source == .macAudio && newValue.rawValue <= maximumDuration.rawValue ? newValue : .trial
        }
    }
    @Published var conversation = false
    @Published var changingConversation: Bool? {
        didSet { if changingConversation != oldValue { statusChanged?() } }
    }
    @Published private(set) var hintDismissed: Bool
    @Published var requestingMicrophone = false
    @Published var conversationChangeRejected = false
    @Published var selecting = false
    @Published var message = ""
    @Published var failed = false
    @Published private(set) var mix: ListeningMix {
        didSet {
            if mix.muted != oldValue.muted { statusChanged?() }
            playbackChanged?(mix, stopped)
        }
    }
    private(set) var approved: ListeningChoice?
    @Published private(set) var stopped = false
    private(set) var closingWithVoice = false
    var openSettings: (() -> Void)?
    var dismissPanel: (() -> Void)?
    var requestMicrophone: (() -> Void)?
    var cancelMicrophoneRequest: (() -> Void)?
    var startSharing: (() -> Void)?
    var changeConversation: ((Bool) -> Void)?
    var quitApp: (() -> Void)?
    var fileSelectionFinished: (@MainActor () -> Void)?
    var statusChanged: (@MainActor () -> Void)?
    var playbackChanged: (@MainActor (ListeningMix, Bool) -> Void)?

    init(
        nameA: String, nameB: String, microphoneStatus: PermissionSnapshot.Status, defaults: UserDefaults? = nil,
        macAudioAvailable: Bool = {
            if #available(macOS 14.2, *) { return true }
            return false
        }(),
        maximumDuration: ListeningDuration = .thirtyMinutes,
        pairKey: String? = nil, diagnostics: Bool = false, supportsConversation: Bool = true
    ) {
        self.nameA = nameA
        self.nameB = nameB
        self.microphoneStatus = microphoneStatus
        self.macAudioAvailable = macAudioAvailable
        self.diagnostics = diagnostics
        self.supportsConversation = supportsConversation
        let limit = diagnostics
            ? (maximumDuration.rawValue <= ListeningDuration.thirtyMinutes.rawValue ? maximumDuration : .thirtyMinutes)
            : (maximumDuration == .standalone ? .standalone : .trial)
        self.maximumDuration = limit
        self.allowedDurations = ListeningDuration.allCases.filter { $0.rawValue <= limit.rawValue }
        self.source = diagnostics && !macAudioAvailable ? .sample : .macAudio
        self.storedDuration = diagnostics ? .trial : limit
        self.defaults = defaults
        let prefix = pairKey.map { "listening.pair.\($0)." } ?? "listening."
        self.gainPrefix = prefix
        hintDismissed = defaults?.bool(forKey: prefix + "dismissHintSeen") ?? false
        var value = ListeningMix()
        if let defaults {
            func gain(_ key: String, _ fallback: Float) -> Float {
                guard let number = defaults.object(forKey: key) as? NSNumber else { return fallback }
                let value = number.floatValue
                return value.isFinite ? min(1, max(0, value)) : fallback
            }
            value.movieA = gain(prefix + "movieA", value.movieA)
            value.movieB = gain(prefix + "movieB", value.movieB)
            value.partnerA = gain(prefix + "partnerA", value.partnerA)
            value.partnerB = gain(prefix + "partnerB", value.partnerB)
            if defaults.object(forKey: "listening.ducking") != nil {
                value.ducking = defaults.bool(forKey: "listening.ducking")
            }
        }
        value.muted = false
        mix = value
    }

    var canStart: Bool {
        phase == .ready && !selecting && !requestingMicrophone && !stopped && approved == nil
            && (source == .macAudio ? macAudioAvailable : diagnostics)
    }

    func dismissHint() {
        hintDismissed = true
        defaults?.set(true, forKey: gainPrefix + "dismissHintSeen")
    }

    func setMovieA(_ value: Float) { setGain(value, at: \.movieA) }
    func setMovieB(_ value: Float) { setGain(value, at: \.movieB) }
    func setPartnerA(_ value: Float) { setGain(value, at: \.partnerA) }
    func setPartnerB(_ value: Float) { setGain(value, at: \.partnerB) }

    private func setGain(_ value: Float, at keyPath: WritableKeyPath<ListeningMix, Float>) {
        guard value.isFinite else { return }
        mix[keyPath: keyPath] = min(1, max(0, value))
        save()
    }

    func setDucking(_ value: Bool) { mix.ducking = value; save() }
    func setMuted(_ value: Bool) {
        if mix.muted != value { mix.muted = value }
    }

    /// The standalone launcher owns settings; applying its live command must not write them again.
    func applySessionMix(_ value: ListeningMix) {
        if mix != value { mix = value }
    }

    func freezeNames(_ first: String, _ second: String) {
        nameA = first
        nameB = second
    }

    func refreshDucking() {
        if let defaults {
            let enabled = defaults.object(forKey: "listening.ducking") as? Bool ?? ListeningMix().ducking
            if mix.ducking != enabled { mix.ducking = enabled }
        }
    }

    func resetForReady() {
        requestingMicrophone = false
        conversationChangeRejected = false
        conversation = false
        approved = nil
        changingConversation = nil
        setMuted(false)
        closingWithVoice = false
        stopped = false
        phase = .ready
    }

    private func save() {
        guard let defaults else { return }
        defaults.set(mix.movieA, forKey: gainPrefix + "movieA")
        defaults.set(mix.movieB, forKey: gainPrefix + "movieB")
        defaults.set(mix.partnerA, forKey: gainPrefix + "partnerA")
        defaults.set(mix.partnerB, forKey: gainPrefix + "partnerB")
        defaults.set(mix.ducking, forKey: "listening.ducking")
    }

    func start() {
        guard canStart else { return }
        approved = ListeningChoice(
            source: source, conversation: microphoneAllowed && conversation,
            duration: source == .macAudio ? duration : .trial
        )
        phase = .preparing
    }

    func reconfigure(_ choice: ListeningChoice) {
        guard !stopped, approved != nil, phase == .preparing || phase == .listening,
              !choice.conversation || supportsConversation else { return }
        approved = choice
        conversation = choice.conversation
        setMuted(false)
    }

    func stop() {
        guard !stopped else { return }
        closingWithVoice = approved?.conversation == true || changingConversation == true
        stopped = true
        approved = nil
        changingConversation = nil
        statusChanged?()
        playbackChanged?(mix, true)
    }

    func chooseFile() {
        guard diagnostics && canStart else { return }
        selecting = true
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.wav, .quickTimeMovie, .mpeg4Movie]
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                self?.finishChoosingFile(response == .OK ? panel.url : nil)
            }
        }
    }

    func finishChoosingFile(_ url: URL?) {
        selecting = false
        guard diagnostics && canStart else { return }
        if let url { source = .file(url) }
        fileSelectionFinished?()
    }
}
