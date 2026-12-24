import SwiftUI

extension ListeningSetup {
    var waitingStatus: String {
        if isMissing(1) || isMissing(2) { return "Headphones disconnected" }
        if headsets.isEmpty { return "Waiting for headphones" }
        if headsets.count == 1 { return "Waiting for another pair" }
        return "Choose headphones"
    }
}

struct HeadphoneGuidance: View {
    @ObservedObject var setup: ListeningSetup

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(setup.reason).font(.body).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if setup.headsets.count < 2 {
                TrackTwoAction(title: "Open Bluetooth Settings…", action: openBluetooth)
            } else {
                Button("Open Bluetooth Settings…", action: openBluetooth).buttonStyle(.link)
            }
        }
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

    private typealias Feedback = ListeningSelection.Feedback

    var status: String {
        switch mode {
        case .idle: return setup.canContinue ? "Ready to listen" : setup.waitingStatus
        case .stopped: return "Sharing stopped"
        case .blocked:
            return message == Feedback.bluetoothPermission ? "Bluetooth access needed" : "Sharing could not start"
        case .interrupted: return "Sharing interrupted"
        case .resume: return "Ready to resume"
        case .retry: return "Sharing didn’t start"
        case .uncertain: return "Session status unknown"
        }
    }

    var showsOutputWarning: Bool { mode == .interrupted || mode == .uncertain }

    var showsMessage: Bool {
        !message.isEmpty && mode != .retry
            && (setup.canContinue || (message != Feedback.reconnect && message != Feedback.ownership))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            TrackTwoHeader(status: status, state: mode.needsAttention ? .attention : .idle, settings: settings)
            Divider()
            HeadphoneIdentityRow(setup: setup, listener: 1, editable: mode != .uncertain)
            Divider()
            HeadphoneIdentityRow(setup: setup, listener: 2, editable: mode != .uncertain)
            Divider()
            if showsOutputWarning { outputWarning }
            if showsMessage {
                Text(message).font(.body).fixedSize(horizontal: false, vertical: true)
            }
            actions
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
                    ? "Check your Mac’s sound output. Quit Track Two before trying again."
                    : "It can keep playing through your Mac speakers.")
                    .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .background(.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var actions: some View {
        if mode == .uncertain {
            TrackTwoAction(title: "Quit Track Two", action: quit)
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
            HeadphoneGuidance(setup: setup)
        } else if mode != .idle {
            TrackTwoAction(title: mode == .stopped || mode == .resume ? "Open controls" : "Try again", action: open)
            if message == Feedback.reconnect {
                Button("Open Bluetooth Settings…") {
                    TrackTwoPreferences.openSettings("com.apple.BluetoothSettings")
                }.buttonStyle(.link)
            }
        }
    }

    @ViewBuilder private var retryAfterPermission: some View {
        if setup.canContinue {
            Button("Open listening controls", action: open).buttonStyle(.link)
                .frame(maxWidth: .infinity)
        }
    }
}
