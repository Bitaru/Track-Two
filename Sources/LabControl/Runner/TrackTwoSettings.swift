import AppKit
import SwiftUI

@MainActor final class TrackTwoSettings {
    private var window: NSWindow?

    init() {}

    func show(model: ListeningModel?, quit: @escaping () -> Void) {
        window?.close()
        let preferences = TrackTwoPreferences(model: model)
        let content = TrackTwoSettingsView(preferences: preferences, quit: quit)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Track Two Settings"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content)
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        window?.close()
        window = nil
    }
}

@MainActor struct TrackTwoSettingsView: View {
    @ObservedObject var preferences: TrackTwoPreferences
    let quit: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    TrackTwoIcon()
                    Text("Track Two").font(.system(size: 19, weight: .semibold))
                    Spacer()
                    Button("Quit Track Two", action: quit)
                }
                section("General") {
                    preference("Launch at login", symbol: "power", detail: loginDescription,
                               value: Binding(get: { preferences.loginStatus == .enabled },
                                              set: { preferences.setLogin($0) }))
                        .disabled(preferences.loginStatus == .unsupported)
                    if preferences.loginStatus == .approval || preferences.loginError != nil {
                        Button("Open Login Items…") {
                            TrackTwoPreferences.openSettings("com.apple.LoginItems-Settings.extension")
                        }
                    }
                    if let error = preferences.loginError { Text(error).font(.callout) }
                    Divider()
                    preference("Interruption alerts", symbol: "bell",
                               detail: "Show a quiet notification if sharing stops while the panel is closed.",
                               value: Binding(get: { preferences.notifications },
                                              set: { preferences.setNotifications($0) }))
                    if !preferences.notificationMessage.isEmpty {
                        Text(preferences.notificationMessage).font(.callout)
                        Button("Open Notification Settings…") {
                            TrackTwoPreferences.openSettings("com.apple.Notifications-Settings.extension")
                        }
                    }
                }
                section("Audio") {
                    preference("Lower media during speech", symbol: "waveform",
                               detail: "Restore the volume when you finish talking.",
                               value: Binding(get: { preferences.ducking }, set: { preferences.setDucking($0) }))
                }
                section("Permissions") {
                    Text("Allow system audio recording to share Mac audio. Only Conversation needs microphone access.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Bluetooth…") { TrackTwoPreferences.openSettings("com.apple.BluetoothSettings") }
                        Button("Microphone…") { TrackTwoPreferences.openMicrophoneSettings() }
                        Button("Privacy & Security…") {
                            TrackTwoPreferences.openSettings("com.apple.preference.security")
                        }
                    }
                }
                HStack(spacing: 16) {
                    Text("Export versions, session status and audio settings. No device names, identifiers or audio.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Export Diagnostics…") { preferences.exportDiagnostics() }
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 500, minHeight: 540)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline)
            GroupBox {
                VStack(alignment: .leading, spacing: 10, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(7)
            }
        }
    }

    private func preference(_ title: String, symbol: String, detail: String, value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 16)).frame(width: 22).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium))
                    Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
        }
        .toggleStyle(.switch)
    }

    private var loginDescription: String {
        switch preferences.loginStatus {
        case .enabled: return "Track Two opens at login. Sharing does not start automatically."
        case .disabled: return "Track Two is not set to open at login."
        case .approval: return "Allow Track Two in Login Items to finish enabling launch at login."
        case .unsupported: return "Launch at login is unavailable for this app."
        }
    }

}
