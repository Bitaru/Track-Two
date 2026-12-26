import ConversationCore
import SwiftUI

struct ListeningView: View {
    @ObservedObject var model: ListeningModel
    var setup: ListeningSetup?

    var body: some View {
        if let setup {
            ObservedListeningContent(model: model, setup: setup)
        } else {
            ListeningContent(model: model, setup: nil)
        }
    }
}

private struct ObservedListeningContent: View {
    @ObservedObject var model: ListeningModel
    @ObservedObject var setup: ListeningSetup

    var body: some View {
        ListeningContent(model: model, setup: setup)
            .task(id: model.phase == .ready) {
                if model.phase == .ready { await setup.monitor() }
            }
    }
}

private struct ListeningContent: View {
    @ObservedObject var model: ListeningModel
    let setup: ListeningSetup?
    private var invalidPair: Bool { model.phase == .ready && setup?.canContinue == false }
    private var transitioning: Bool { model.stopped && model.phase != .finished }

    private var status: String {
        if transitioning { return model.phase == .preparing ? "Cancelling…" : "Stopping sharing…" }
        if model.changingConversation != nil { return "Updating Conversation…" }
        switch model.phase {
        case .ready:
            if model.requiresNewerMacOS { return "Mac audio isn’t available" }
            if invalidPair, let setup { return setup.waitingStatus }
            return model.selecting ? "Choosing file…" : "Ready"
        case .preparing: return "Preparing audio…"
        case .listening: return "Listening together"
        case .finished: return model.failed ? "Sharing stopped" : "Sharing finished"
        }
    }

    private var sourceTitle: String {
        switch model.source {
        case .macAudio: return "Mac audio"
        case .sample: return "Stereo sample"
        case .file(let url): return url.lastPathComponent
        }
    }

    private var conversationOn: Bool {
        if transitioning { return model.closingWithVoice }
        if let change = model.changingConversation { return change }
        return model.phase == .ready ? model.conversation : model.approved?.conversation == true
    }

    private var showsVoice: Bool {
        conversationOn || model.approved?.conversation == true || (transitioning && model.closingWithVoice)
    }

    private var subtitle: String? {
        guard !model.diagnostics, !invalidPair, !model.requiresNewerMacOS, model.phase != .finished else { return nil }
        if transitioning { return "Waiting for audio to close." }
        return "All Mac audio"
    }

    private var conversationStatus: String {
        if transitioning { return "Closing audio…" }
        if !model.supportsConversation { return "Requires two pairs of AirPods." }
        if model.requestingMicrophone { return "Respond to the microphone request from macOS." }
        if let change = model.changingConversation { return change ? "Starting microphones…" : "Stopping microphones…" }
        switch model.phase {
        case .ready: return model.conversation ? "Microphones will start with sharing" : "Microphones off"
        case .preparing: return conversationOn ? "Starting microphones…" : "Microphones off"
        case .listening:
            if !conversationOn { return "Microphones off" }
            return model.mix.muted ? "Voices muted. Microphones stay on." : "Both microphones on"
        case .finished: return "Sharing finished"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TrackTwoHeader(status: status, state: indicator, settings: model.openSettings, subtitle: subtitle)
            if model.diagnostics {
                sourceControls
                if model.phase == .ready {
                    sourceDescription
                    if model.source == .macAudio { durationControls }
                }
            }
            Divider()
            if !invalidPair && !model.requiresNewerMacOS && model.phase != .finished {
                conversationControls
                Divider()
            }
            recipients
            Divider()
            if invalidPair, let setup {
                HeadphoneGuidance(setup: setup)
            } else {
                if model.phase == .finished {
                    Text(model.message).font(.callout).foregroundColor(model.failed ? .red : .secondary)
                }
                if model.requiresNewerMacOS {
                    Text("Sharing Mac audio requires macOS 14.2 or later.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if !model.diagnostics && model.phase == .ready {
                    TrackTwoStartHelp(duration: model.duration)
                }
                if model.phase == .listening && !model.hintDismissed && !model.stopped {
                    HStack {
                        Text("Closing this panel keeps sharing on. Use Stop sharing to end the session.")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Got it") { model.dismissHint() }.buttonStyle(.link)
                    }
                }
                actionControls
            }
        }
        .modifier(TrackTwoSurface())
        .onExitCommand { model.dismissPanel?() }
    }

    private var indicator: TrackTwoHeader.State {
        if model.failed || model.requiresNewerMacOS { return .attention }
        if transitioning || model.phase == .preparing || model.changingConversation != nil { return .working }
        return model.phase == .listening ? .live : .idle
    }

    private var sourceControls: some View {
        HStack {
            Label("Source", systemImage: "speaker.wave.2").foregroundColor(.secondary).fixedSize()
            Spacer()
            if model.phase == .ready {
                Menu {
                    Button("Mac audio") { model.source = .macAudio }.disabled(!model.macAudioAvailable)
                    Button("Stereo sample") { model.source = .sample }
                    Button("Choose file…") { model.chooseFile() }
                } label: {
                    Text(sourceTitle).lineLimit(1).truncationMode(.middle)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Source: \(sourceTitle)")
                .disabled(!model.canStart)
            } else {
                Text(sourceTitle).lineLimit(1).truncationMode(.middle).help(sourceTitle)
                Text("· \(durationTitle(model.duration)) max").foregroundColor(.secondary).fixedSize()
            }
        }
        .padding(.horizontal, 12).frame(height: 40)
        .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
    }

    private var sourceDescription: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch model.source {
            case .macAudio:
                Text("Shares all Mac sound, including calls and alerts. macOS may ask for access.")
                Text("Sound can return to speakers if sharing stops.")
            case .sample:
                Text("Plays a 30-second sample on both headphones.")
            case .file:
                Text("Plays up to the first 30 seconds of this file.")
            }
            if !model.macAudioAvailable { Text("Mac audio requires macOS 14.2 or later.") }
        }
        .font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func durationTitle(_ duration: ListeningDuration) -> String {
        switch duration {
        case .trial: return "30 sec"
        case .fiveMinutes: return "5 min"
        case .thirtyMinutes: return "30 min"
        #if TRACK_TWO_BETA
        case .movie: return "3 hr"
        #endif
        }
    }

    private var durationControls: some View {
        HStack {
            Text("Maximum duration")
            Spacer()
            if model.allowedDurations.count == 1 {
                Text("30 sec").accessibilityLabel("30 seconds")
            } else {
                Picker("Maximum duration", selection: $model.duration) {
                    ForEach(model.allowedDurations, id: \.self) { duration in
                        Text(durationTitle(duration)).tag(duration)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .disabled(!model.canStart)
            }
        }
        .font(.callout)
    }

    private var recipients: some View {
        VStack(spacing: 12) {
            ListeningRecipient(number: 1, name: model.nameA, otherName: model.nameB,
                               source: model.source == .macAudio ? "Mac audio" : "Media", showVoice: showsVoice,
                               setup: model.phase == .ready ? setup : nil, showLevels: !invalidPair,
                               media: Binding(get: { model.mix.movieA }, set: { model.setMovieA($0) }),
                               voice: Binding(get: { model.mix.partnerA }, set: { model.setPartnerA($0) }))
            Divider()
            ListeningRecipient(number: 2, name: model.nameB, otherName: model.nameA,
                               source: model.source == .macAudio ? "Mac audio" : "Media", showVoice: showsVoice,
                               setup: model.phase == .ready ? setup : nil, showLevels: !invalidPair,
                               media: Binding(get: { model.mix.movieB }, set: { model.setMovieB($0) }),
                               voice: Binding(get: { model.mix.partnerB }, set: { model.setPartnerB($0) }))
        }
        .disabled(model.phase == .finished || model.stopped || model.selecting || model.requestingMicrophone)
    }

}

private extension ListeningContent {
    var needsMicrophoneSettings: Bool {
        model.microphoneStatus == .denied || model.microphoneStatus == .unknown
    }

    var conversationControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Image(systemName: "mic")
                    .font(.system(size: 18)).frame(width: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Conversation").font(.system(size: 14, weight: .semibold))
                    Text(conversationStatus).font(.system(size: 12)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Toggle("Conversation", isOn: Binding(get: { conversationOn }, set: setConversation))
                    .labelsHidden().toggleStyle(.switch)
                    .tint(.accentColor)
                    .disabled(!model.supportsConversation || invalidPair || model.stopped
                        || model.requestingMicrophone || model.changingConversation != nil || needsMicrophoneSettings
                        || model.requiresNewerMacOS
                        || model.microphoneStatus == .restricted
                        || model.phase == .preparing || model.phase == .finished
                        || (model.phase == .listening && model.changeConversation == nil))
            }
            if model.requestingMicrophone, let cancel = model.cancelMicrophoneRequest {
                Button("Cancel microphone request", action: cancel)
                    .buttonStyle(.link)
                    .padding(.leading, 32)
            }
            if model.supportsConversation && !model.stopped && !model.requestingMicrophone
                && (model.phase == .ready || model.phase == .listening) {
                conversationHelp
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 32)
            }
        }
        .padding(.horizontal, 3)
    }

    @ViewBuilder var conversationHelp: some View {
        if model.conversationChangeRejected {
            Text("Conversation couldn’t change. Mac audio is still sharing.")
        }
        if let instruction = model.microphoneInstruction {
            Text(instruction)
            if !model.diagnostics && model.microphoneStatus != .notDetermined {
                Text(model.phase == .ready ? "You can still share Mac audio." : "Mac audio is still sharing.")
            }
            if needsMicrophoneSettings {
                Button("Open Microphone Settings…") { TrackTwoPreferences.openMicrophoneSettings() }
                    .buttonStyle(.link).foregroundColor(.accentColor)
            }
        } else if model.phase == .ready || !conversationOn {
            Text("Turn on only when both listeners agree.")
        } else if model.changingConversation == nil && !model.requestingMicrophone {
            HStack {
                Button(model.mix.muted ? "Unmute voices" : "Mute voices") { model.setMuted(!model.mix.muted) }
                if !model.mix.muted { Text("Microphones stay on.") }
            }
        }
        if model.phase == .listening && model.changeConversation != nil {
            Text(model.source == .macAudio
                ? "Changing Conversation briefly interrupts sound."
                : "Changing Conversation restarts the clip.")
        }
    }

    func setConversation(_ enabled: Bool) {
        guard model.supportsConversation else { return }
        if model.phase == .listening {
            model.changeConversation?(enabled)
            return
        }
        guard model.phase == .ready, !invalidPair else { return }
        if !enabled { model.conversation = false; return }
        if model.microphoneAllowed {
            model.conversation = true
        } else if model.microphoneStatus == .notDetermined {
            model.requestMicrophone?()
        }
    }
}

private extension ListeningContent {
    @ViewBuilder var actionControls: some View {
        if model.source == .macAudio && (model.phase == .listening || (transitioning && model.phase != .preparing)) {
            let instruction = Text("Pause your player before stopping.\nSound may return to speakers.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            let button = Button(actionTitle) { model.stop() }
                .controlSize(.large).disabled(model.stopped)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    instruction
                    Spacer(minLength: 0)
                    button.fixedSize()
                }
                VStack(alignment: .leading) {
                    instruction
                    button
                }
            }
        } else if !model.requiresNewerMacOS {
            TrackTwoAction(title: actionTitle, prominent: model.phase == .ready) {
                switch model.phase {
                case .ready:
                    if let startSharing = model.startSharing { startSharing() } else { model.start() }
                case .preparing, .listening: model.stop()
                case .finished: model.dismissPanel?()
                }
            }
            .disabled(model.phase == .ready ? !model.canStart || invalidPair : transitioning)
        }
    }

    var actionTitle: String {
        if transitioning { return model.phase == .preparing ? "Cancelling…" : "Stopping sharing…" }
        switch model.phase {
        case .ready:
            return "Start sharing"
        case .preparing: return model.changingConversation == nil ? "Cancel" : "Stop sharing"
        case .listening: return "Stop sharing"
        case .finished: return "Done"
        }
    }
}
