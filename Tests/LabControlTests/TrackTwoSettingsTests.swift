import AppKit
import Foundation
import SwiftUI
import Testing

@testable import LabControl

@Test @MainActor func t60SettingsDuckingPersistsWithoutSession() throws {
    let suite = "t60-settings-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = TrackTwoPreferences(model: nil, defaults: defaults, inspectSystem: false)
    preferences.setDucking(false)
    #expect(!defaults.bool(forKey: "listening.ducking"))
    let model = ListeningModel(nameA: "A", nameB: "B", microphoneStatus: .authorized, defaults: defaults)
    #expect(!model.mix.ducking)
    let live = TrackTwoPreferences(model: model, defaults: defaults, inspectSystem: false)
    live.setDucking(true)
    #expect(model.mix.ducking && defaults.bool(forKey: "listening.ducking"))
    #expect(model.approved == nil && !model.conversation)
}

@Test @MainActor func t60SettingsDiagnosticsExcludeSessionDetails() throws {
    let suite = "t60-diagnostics-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = ListeningModel(nameA: "Secret Headset", nameB: "Other Headset", microphoneStatus: .authorized)
    let text = TrackTwoPreferences(model: model, defaults: defaults, inspectSystem: false).diagnosticText()
    #expect(text.contains("Session: Ready"))
    #expect(text.contains("macOS:"))
    #expect(!text.contains("Secret Headset") && !text.contains("Other Headset"))
}

@Test @MainActor func t60SettingsSnapshots() throws {
    guard let directory = ProcessInfo.processInfo.environment["INTERCOM_UI_SNAPSHOT_DIR"], !directory.isEmpty else {
        return
    }
    let suite = "t60-settings-snapshot-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = TrackTwoPreferences(model: nil, defaults: defaults, inspectSystem: false)
    preferences.loginStatus = .disabled
    for (appearance, scheme, name) in [(NSAppearance.Name.aqua, ColorScheme.light, "light"),
                                       (.darkAqua, .dark, "dark")] {
        let settings = TrackTwoSettingsView(preferences: preferences, quit: {})
        let frame = NSRect(x: 0, y: 0, width: 540, height: settings.preferredHeight)
        let view = NSHostingView(rootView: settings
            .environment(\.trackTwoIconURL, t61SnapshotIcon)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme))
        let window = NSWindow(contentRect: frame,
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = view
        view.frame = frame
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("settings-\(name).png"))
        window.contentView = nil
        window.close()
    }
}
