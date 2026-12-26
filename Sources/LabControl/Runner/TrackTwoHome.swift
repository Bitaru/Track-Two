import SwiftUI

extension ListeningSetup {
    var waitingStatus: String {
        if inventoryUnavailable { return "Couldn’t read headphones" }
        if isMissing(1) || isMissing(2) { return "Headphones unavailable" }
        if headsets.isEmpty { return "Connect your AirPods" }
        if headsets.count == 1 { return "Connect a second pair" }
        return "Choose headphones"
    }
}

struct HeadphoneGuidance: View {
    @ObservedObject var setup: ListeningSetup

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(guidance).font(.body).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if setup.headsets.count < 2 {
                TrackTwoAction(title: "Open Bluetooth Settings…", action: openBluetooth)
            } else {
                Button("Open Bluetooth Settings…", action: openBluetooth).buttonStyle(.link)
            }
        }
    }

    var guidance: String {
        if setup.inventoryUnavailable { return "Track Two couldn’t read the headphone list. Check Bluetooth and try again." }
        if setup.isMissing(1) || setup.isMissing(2) {
            return "Reconnect the saved headphones or choose another available pair."
        }
        if setup.headsets.isEmpty { return "Connect two pairs of AirPods to this Mac." }
        if setup.headsets.count == 1 { return "Connect another pair of AirPods to listen together." }
        return setup.reason
    }

    private func openBluetooth() {
        TrackTwoPreferences.openSettings("com.apple.BluetoothSettings")
    }
}

struct TrackTwoHome: View {
    enum Mode {
        case idle, stopped, blocked, interrupted, resume, retry, uncertain
        var needsAttention: Bool { self == .blocked || self == .interrupted || self == .uncertain }
    }

    let mode: Mode
    @ObservedObject var setup: ListeningSetup
    let message: String
    let open: () -> Void
    let settings: () -> Void
    let dismiss: () -> Void
    let quit: () -> Void
    var bluetooth: (() -> Void)?
    var permissionPending: Bool = false
    var review: (() -> Void)? = nil
    var canShare = true

    private typealias Feedback = ListeningSelection.Feedback

    var status: String {
        switch mode {
        case .idle: return setup.canContinue ? "Ready" : setup.waitingStatus
        case .stopped: return "Sharing stopped"
        case .blocked:
            if message == Feedback.bluetoothPermission { return "Bluetooth access needed" }
            if message == Feedback.microphonePermission { return "Conversation couldn’t start" }
            return "Sharing couldn’t start"
        case .interrupted: return "Sharing interrupted"
        case .resume: return "Sharing stopped"
        case .retry: return "Sharing didn’t start"
        case .uncertain: return "Session status unknown"
        }
    }

    var showsOutputWarning: Bool { mode == .interrupted || mode == .uncertain }

    var showsMessage: Bool {
        !message.isEmpty && (setup.canContinue || message != Feedback.reconnect)
    }

    private var details: String? {
        if mode == .uncertain {
            return "Track Two couldn’t confirm that it released both pairs."
        }
        if message == Feedback.microphonePermission {
            return mode == .blocked
                ? "Sharing hasn’t started. You can still share without Conversation."
                : "Microphone access changed. Sharing is stopped."
        }
        if mode == .interrupted && message == Feedback.reconnect && setup.canContinue {
            return "Both pairs are back. Sharing is still stopped."
        }
        if showsMessage { return message }
        if !setup.canContinue && mode != .uncertain && !permissionPending {
            return HeadphoneGuidance(setup: setup).guidance
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TrackTwoHeader(status: status, state: mode.needsAttention ? .attention : .idle,
                           settings: settings, subtitle: mode == .idle ? details : nil)
            Divider()
            if showsOutputWarning { outputWarning }
            if mode != .idle, let details {
                Text(details).font(.body).fixedSize(horizontal: false, vertical: true)
            }
            let editable = mode != .uncertain && !permissionPending && !setup.canContinue
            VStack(spacing: 8) {
                HeadphoneIdentityRow(setup: setup, listener: 1, editable: editable, compact: true)
                HeadphoneIdentityRow(setup: setup, listener: 2, editable: editable, compact: true)
            }
            if mode == .interrupted && setup.canContinue {
                Label("Microphones off", systemImage: "mic").font(.body).foregroundStyle(.secondary)
            }
            if mode != .idle && !permissionPending { Divider() }
            actions
            if mode != .uncertain && !permissionPending, let review {
                Button("Back to Ready", action: review).buttonStyle(.link)
                    .frame(maxWidth: .infinity)
            }
        }
        .modifier(TrackTwoSurface())
        .onExitCommand(perform: dismiss)
        .task { await setup.monitor() }
    }

    private var outputWarning: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "speaker.wave.2.fill").frame(width: 20, height: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Pause your player").font(.body.weight(.semibold))
                Text(mode == .uncertain
                    ? "Sound may continue through your Mac speakers. Check your Mac’s sound output."
                    : "Sound may continue through your Mac speakers.")
                    .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .background(.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var actions: some View {
        if mode == .uncertain {
            TrackTwoAction(title: "Quit Track Two", action: quit)
        } else if permissionPending {
            Text("Respond to the Bluetooth request from macOS.")
                .font(.callout).foregroundStyle(.secondary)
        } else if let bluetooth {
            TrackTwoAction(title: "Allow Bluetooth…", action: bluetooth)
        } else if message == Feedback.bluetoothPermission {
            TrackTwoAction(title: "Open Bluetooth Privacy Settings…") {
                TrackTwoPreferences.openSettings("com.apple.preference.security?Privacy_Bluetooth")
            }
            retryAfterPermission
        } else if message == Feedback.microphonePermission {
            TrackTwoAction(title: "Open Microphone Settings…", action: TrackTwoPreferences.openMicrophoneSettings)
            retryAfterPermission
        } else if message == Feedback.audioPermission {
            TrackTwoAction(title: "Open Privacy & Security…") {
                TrackTwoPreferences.openSettings("com.apple.preference.security")
            }
            retryAfterPermission
        } else if !setup.canContinue {
            TrackTwoAction(title: "Open Bluetooth Settings…") {
                TrackTwoPreferences.openSettings("com.apple.BluetoothSettings")
            }
        } else if mode != .idle && canShare {
            TrackTwoStartHelp(duration: .standalone, alreadyWarned: showsOutputWarning)
            TrackTwoAction(title: mode == .resume ? "Start sharing" : "Start sharing again", action: open)
        }
    }

    @ViewBuilder private var retryAfterPermission: some View {
        if setup.canContinue && canShare {
            Button("Start sharing again", action: open).buttonStyle(.link)
                .frame(maxWidth: .infinity)
        }
    }
}
