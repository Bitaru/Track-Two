import AppKit
import SwiftUI

@MainActor final class TrackTwoSettings {
    private var window: NSWindow?
    private var preferences: TrackTwoPreferences?
    private var quit: (() -> Void)?
    #if TRACK_TWO_UPDATES
    var updates: TrackTwoUpdates?
    var manageUpdates: (() -> Void)?
    #endif

    init() {}

    func show(model: ListeningModel?, quit: @escaping () -> Void) {
        window?.close()
        let preferences = TrackTwoPreferences(model: model)
        self.preferences = preferences
        self.quit = quit
        let content = contentView(preferences: preferences, model: model, quit: quit)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: content.preferredHeight),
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

    func setListeningModel(_ model: ListeningModel?) {
        guard let window, window.isVisible, let preferences else { return }
        preferences.setListeningModel(model)
        #if TRACK_TWO_UPDATES
        if let quit {
            window.contentView = NSHostingView(rootView: contentView(preferences: preferences, model: model, quit: quit))
        }
        #endif
    }

    private func contentView(preferences: TrackTwoPreferences, model: ListeningModel?,
                             quit: @escaping () -> Void) -> TrackTwoSettingsView {
        #if TRACK_TWO_UPDATES
        TrackTwoSettingsView(preferences: preferences, quit: quit, updates: updates,
                             listening: model, manageUpdates: manageUpdates)
        #else
        TrackTwoSettingsView(preferences: preferences, quit: quit)
        #endif
    }

    func close() {
        window?.close()
        window = nil
        preferences = nil
        quit = nil
    }
}

@MainActor struct TrackTwoSettingsView: View {
    @ObservedObject var preferences: TrackTwoPreferences
    let quit: () -> Void
    #if TRACK_TWO_UPDATES
    var updates: TrackTwoUpdates?
    var listening: ListeningModel?
    var manageUpdates: (() -> Void)?
    #endif

    var preferredHeight: CGFloat {
        #if TRACK_TWO_UPDATES
        return updates == nil ? 565 : 640
        #else
        return 565
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TrackTwoIcon()
                Text("Track Two")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Quit Track Two", action: quit)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)

            preferenceGroups
        }
        .frame(minWidth: 500)
    }

    private var preferenceGroups: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                section("General") {
                    Self.preference("Launch at login", symbol: "power", detail: loginDescription,
                                    showDetail: preferences.loginStatus == .approval || preferences.loginStatus == .unsupported,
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
                    Self.preference("Interruption alerts", symbol: "bell",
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
                    Self.preference("Lower media during speech", symbol: "waveform",
                                    detail: "When Conversation is on, lower Mac audio during speech "
                                        + "and restore it afterward.",
                                    value: Binding(get: { preferences.ducking }, set: { preferences.setDucking($0) }))
                }
                section("Permissions") {
                    Text("System audio is for sharing. Microphone access is only for Conversation.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    permission("Bluetooth connections", symbol: "antenna.radiowaves.left.and.right",
                               action: "Open Bluetooth Settings…") {
                        TrackTwoPreferences.openSettings("com.apple.BluetoothSettings")
                    }
                    Divider()
                    permission("Bluetooth privacy", symbol: "lock", action: "Open Bluetooth Privacy Settings…") {
                        TrackTwoPreferences.openSettings("com.apple.preference.security?Privacy_Bluetooth")
                    }
                    Divider()
                    permission("System audio", symbol: "desktopcomputer", action: "Open Privacy & Security…") {
                        TrackTwoPreferences.openSettings("com.apple.preference.security")
                    }
                    Divider()
                    permission("Microphone", symbol: "mic", action: "Open Microphone Settings…") {
                        TrackTwoPreferences.openMicrophoneSettings()
                    }
                }
                section("Updates & Support") {
                    #if TRACK_TWO_UPDATES
                    if let updates {
                        if let listening {
                            SessionUpdateControls(updates: updates, model: listening)
                        } else {
                            UpdateControls(updates: updates, sessionActive: false)
                        }
                        Divider()
                    } else if let listening, let manageUpdates {
                        WorkerUpdates(model: listening, manage: manageUpdates)
                        Divider()
                    } else if let version = Self.version {
                        Text(version).font(.callout).foregroundStyle(.secondary)
                        Divider()
                    }
                    #else
                    if let version = Self.version {
                        Text(version).font(.callout).foregroundStyle(.secondary)
                        Divider()
                    }
                    #endif
                    HStack(alignment: .top, spacing: 12) {
                        Text("Export app and macOS versions, session status and audio settings. "
                             + "No device names, identifiers or audio.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("Export Diagnostics…") { preferences.exportDiagnostics() }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline)
            GroupBox {
                VStack(alignment: .leading, spacing: 6, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 4)
            }
        }
    }

    private static func preference(_ title: String, symbol: String, detail: String,
                                   showDetail: Bool = false, value: Binding<Bool>) -> some View {
        Toggle(isOn: value) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 16)).frame(width: 22).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium))
                    if showDetail {
                        Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
            }
        }
        .toggleStyle(.switch)
        .help(detail)
        .accessibilityHint(detail)
    }

    private func permission(_ title: String, symbol: String, action: String, open: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 16)).frame(width: 22).accessibilityHidden(true)
            Text(title)
            Spacer()
            Button("Open…", action: open).help(action).accessibilityLabel(action)
        }
    }

    private static var version: String? {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        if !version.isEmpty && !build.isEmpty { return "Track Two \(version) (\(build))" }
        if !version.isEmpty { return "Track Two \(version)" }
        if !build.isEmpty { return "Track Two (\(build))" }
        return nil
    }

    #if TRACK_TWO_UPDATES
    private struct SessionUpdateControls: View {
        @ObservedObject var updates: TrackTwoUpdates
        @ObservedObject var model: ListeningModel

        var body: some View {
            UpdateControls(updates: updates, sessionActive: model.phase != .ready || model.stopped)
        }
    }

    private struct UpdateControls: View {
        @ObservedObject var updates: TrackTwoUpdates
        let sessionActive: Bool

        var body: some View {
            TrackTwoSettingsView.preference(
                "Automatic updates", symbol: "arrow.triangle.2.circlepath",
                detail: "Check daily and download in the background. Install when you quit.",
                value: Binding(get: { updates.automatic }, set: updates.setAutomatic))
                .disabled(sessionActive || !updates.canManage)
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    if let version { Text(version) }
                    if sessionActive {
                        Text("Stop sharing to manage updates.").foregroundStyle(.secondary)
                    }
                    if !updates.status.isEmpty {
                        Text(updates.status).foregroundStyle(.secondary)
                    } else if let last = updates.lastCheck {
                        Text("Last checked \(last, style: .relative) ago").foregroundStyle(.secondary)
                    }
                }
                .font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(updates.actionTitle, action: updates.check).disabled(sessionActive || !updates.canCheck)
            }
        }
    }

    private struct WorkerUpdates: View {
        @ObservedObject var model: ListeningModel
        let manage: () -> Void

        var body: some View {
            HStack {
                if let version { Text(version).font(.callout) }
                Spacer()
                if model.phase == .ready && !model.stopped {
                    Button("Manage Updates…", action: manage)
                } else {
                    Text("Stop sharing to manage updates.").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }
    #endif

    private var loginDescription: String {
        switch preferences.loginStatus {
        case .enabled: return "Track Two opens at login. Sharing does not start automatically."
        case .disabled: return "Track Two is not set to open at login."
        case .approval: return "Allow Track Two in Login Items to finish enabling launch at login."
        case .unsupported: return "Launch at login is unavailable for this app."
        }
    }
}
