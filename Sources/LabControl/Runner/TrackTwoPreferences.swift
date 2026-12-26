import AppKit
import Combine
import ConversationCore
import Foundation
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications

@MainActor final class TrackTwoPreferences: ObservableObject {
    enum LoginStatus: Equatable {
        case enabled, disabled, approval, unsupported
    }

    static let notificationKey = "trackTwo.interruptionNotifications"
    @Published var loginStatus: LoginStatus = .unsupported
    @Published var loginError: String?
    @Published var notifications: Bool
    @Published var notificationMessage = ""
    @Published var ducking: Bool
    private let defaults: UserDefaults
    private weak var model: ListeningModel?

    init(model: ListeningModel?, defaults: UserDefaults = .standard, inspectSystem: Bool = true) {
        self.model = model
        self.defaults = defaults
        notifications = defaults.bool(forKey: Self.notificationKey)
        ducking = model?.mix.ducking ?? (defaults.object(forKey: "listening.ducking") == nil
            ? ListeningMix().ducking : defaults.bool(forKey: "listening.ducking"))
        if inspectSystem {
            refreshLogin()
            if notifications {
                Task { @MainActor [weak self] in
                    let settings = await UNUserNotificationCenter.current().notificationSettings()
                    guard let self, self.notifications else { return }
                    if settings.authorizationStatus == .denied {
                        self.notificationMessage = "Notifications are not allowed. Change this in System Settings."
                    }
                }
            }
        }
    }

    func setListeningModel(_ model: ListeningModel?) {
        self.model = model
        if let model { ducking = model.mix.ducking }
    }

    func refreshLogin() {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            loginStatus = .unsupported
            return
        }
        switch SMAppService.mainApp.status {
        case .enabled: loginStatus = .enabled
        case .notRegistered: loginStatus = .disabled
        case .requiresApproval: loginStatus = .approval
        case .notFound: loginStatus = .unsupported
        @unknown default: loginStatus = .unsupported
        }
    }

    func setLogin(_ enabled: Bool) {
        loginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginError = "Could not change launch at login. Check Login Items in System Settings."
        }
        refreshLogin()
    }

    func setDucking(_ enabled: Bool) {
        ducking = enabled
        if let model { model.setDucking(enabled) }
        defaults.set(enabled, forKey: "listening.ducking")
    }

    func setNotifications(_ enabled: Bool) {
        notifications = enabled
        defaults.set(enabled, forKey: Self.notificationKey)
        notificationMessage = ""
        guard enabled else { return }
        Task { @MainActor [weak self] in
            let center = UNUserNotificationCenter.current()
            do {
                let allowed = try await center.requestAuthorization(options: [.alert])
                guard let self, self.notifications else { return }
                if !allowed {
                    self.notificationMessage = "Notifications are not allowed. Change this in System Settings."
                }
            } catch {
                guard let self, self.notifications else { return }
                self.notificationMessage = "Notifications are unavailable. Check System Settings."
            }
        }
    }

    static func openMicrophoneSettings() {
        openSettings("com.apple.preference.security?Privacy_Microphone")
    }

    static func openSettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:\(pane)") else { return }
        NSWorkspace.shared.open(url)
    }

    func diagnosticText() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
        let state: String
        if let model {
            switch model.phase {
            case .ready: state = "Ready"
            case .preparing: state = "Preparing"
            case .listening: state = "Listening"
            case .finished: state = "Finished"
            }
        } else { state = "No session" }
        return "Track Two diagnostics\nApp version: \(version)\nBuild: \(build)\n"
            + "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)\nSession: \(state)\n"
            + "Lower media during speech: \(ducking ? "On" : "Off")\n"
    }

    func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Track Two Diagnostics.txt"
        panel.allowedContentTypes = [.plainText]
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url, let self else { return }
                do {
                    try self.diagnosticText().write(to: url, atomically: true, encoding: .utf8)
                } catch {
                    let alert = NSAlert(error: error)
                    alert.messageText = "Could not save diagnostics."
                    alert.runModal()
                }
            }
        }
    }
}
