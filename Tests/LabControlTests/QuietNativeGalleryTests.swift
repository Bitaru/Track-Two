import AppKit
import ConversationCore
import SwiftUI
import Testing
@testable import LabControl

@Test @MainActor func t62QuietNativePlaybackOnlyGallery() throws {
    guard let path = ProcessInfo.processInfo.environment["INTERCOM_UI_SNAPSHOT_DIR"], !path.isEmpty else { return }
    let output = URL(fileURLWithPath: path, isDirectory: true)
    var devices = t61Devices(["Alex’s AirPods Pro", "MOMENTUM 4"])
    devices[3].headsetFamily = .other
    let setup = ListeningSetup(loadInventory: { devices })
    let model = ListeningModel(nameA: try #require(setup.firstChoice?.name),
                               nameB: try #require(setup.secondChoice?.name), microphoneStatus: .denied,
                               supportsConversation: setup.supportsConversation)
    try quietNativeCapture(ListeningView(model: model, setup: setup), id: "mixed-ready",
                           appearance: .aqua, suffix: "light", output: output)
    model.start()
    model.phase = .listening
    try quietNativeCapture(ListeningView(model: model, setup: nil), id: "mixed-listening",
                           appearance: .darkAqua, suffix: "dark", output: output)
}

@Test @MainActor func t62QuietNativeGallery() throws {
    guard let path = ProcessInfo.processInfo.environment["INTERCOM_UI_SNAPSHOT_DIR"], !path.isEmpty else { return }
    let output = URL(fileURLWithPath: path, isDirectory: true)
    let names = ["Alex’s AirPods Pro", "Sam’s AirPods"]
    let setup = t61Setup(names)
    let long = "AirPods Pro used for watching movies in the living room"
    let duplicates = t61Setup([long, long])
    let unselected = t61Setup(names + ["Third pair"])
    let empty = t61Setup([])
    let one = t61Setup(Array(names.prefix(1)))
    let saved = try #require(setup.assignedSelection())
    let missing = t61Setup(Array(names.prefix(1)))
    missing.restore(saved)
    let absent = t61Setup([])
    absent.restore(saved)
    let unreadable = ListeningSetup { throw CocoaError(.fileReadUnknown) }
    let feedback = ListeningSelection.Feedback.self

    let scenes: [(String, TrackTwoHome.Mode, ListeningSetup, String)] = [
        ("home-empty", .idle, empty, ""), ("home-one", .idle, one, ""),
        ("home-three", .idle, unselected, ""), ("home-missing-saved", .idle, missing, ""),
        ("home-both-missing", .idle, absent, ""), ("home-inventory-error", .idle, unreadable, ""),
        ("home-resume", .resume, setup, "Start sharing when you’re ready."),
        ("home-bluetooth", .blocked, setup, feedback.bluetoothPermission),
        ("home-bluetooth-denied", .blocked, setup, feedback.bluetoothPermission),
        ("home-audio-access", .blocked, setup, feedback.audioPermission),
        ("home-microphone-access", .blocked, setup, feedback.microphonePermission),
        ("home-interrupted", .interrupted, missing, feedback.reconnect),
        ("home-recovered", .interrupted, setup, feedback.reconnect),
        ("home-route-interrupted", .interrupted, setup, feedback.routeUnavailable),
        ("home-ownership", .blocked, setup, feedback.ownership),
        ("home-busy", .blocked, setup, feedback.busy),
        ("home-retry", .retry, setup, "Bluetooth access is allowed. Sharing is still stopped."),
        ("home-uncertain", .uncertain, setup, Controller.listenReleaseFailure),
        ("home-release-failure", .uncertain, setup, feedback.releaseRecovery)
    ]
    let sessions: [(String, PermissionSnapshot.Status, Bool, ListeningModel.Phase)] = [
        ("app-ready", .authorized, false, .ready), ("app-consent", .authorized, true, .ready),
        ("app-permission-wait", .notDetermined, false, .ready),
        ("app-preparing-playback", .authorized, false, .preparing),
        ("app-preparing-conversation", .authorized, true, .preparing),
        ("app-cancelling", .authorized, true, .preparing),
        ("app-active-playback", .authorized, false, .listening),
        ("app-active-conversation", .authorized, true, .listening),
        ("app-custom-levels", .authorized, true, .listening),
        ("app-voices-muted", .authorized, true, .listening),
        ("app-hint-dismissed", .authorized, true, .listening),
        ("app-switching-on", .authorized, false, .listening),
        ("app-switching-off", .authorized, true, .listening),
        ("app-stopping", .authorized, true, .listening),
        ("home-stopped", .authorized, false, .ready),
        ("app-unsupported", .authorized, false, .ready),
        ("listening-permission-unrequested", .notDetermined, false, .ready),
        ("listening-permission-denied", .denied, false, .ready),
        ("listening-permission-restricted", .restricted, false, .ready),
        ("listening-permission-unknown", .unknown, false, .ready),
        ("home-duplicate", .authorized, false, .ready), ("home-long", .authorized, true, .ready),
        ("app-constrained-height", .authorized, true, .listening)
    ]
    for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        for (id, mode, pairs, message) in scenes {
            let home = TrackTwoHome(mode: mode, setup: pairs, message: message, open: {}, settings: {}, dismiss: {},
                                    quit: {}, bluetooth: id == "home-bluetooth" ? {} : nil,
                                    review: id == "home-microphone-access" ? {} : nil)
            try quietNativeCapture(home, id: id, appearance: appearance, suffix: suffix, output: output)
        }
        for (id, permission, voice, phase) in sessions {
            let pairs = id == "home-duplicate" || id == "home-long" ? duplicates : setup
            let first = try #require(pairs.firstChoice)
            let second = try #require(pairs.secondChoice)
            let model = ListeningModel(nameA: pairs.label(for: first), nameB: pairs.label(for: second),
                                       microphoneStatus: permission, macAudioAvailable: id != "app-unsupported",
                                       maximumDuration: .standalone)
            model.openSettings = {}
            model.changeConversation = { _ in }
            model.cancelMicrophoneRequest = {}
            model.conversation = voice
            model.setMovieA(0.35)
            model.setPartnerA(0.8)
            model.setMovieB(0.7)
            model.setPartnerB(0.5)
            if phase != .ready { model.start(); model.phase = phase }
            switch id {
            case "app-voices-muted": model.setMuted(true)
            case "app-stopping", "app-cancelling": model.stop()
            case "app-switching-on": model.changingConversation = true
            case "app-switching-off": model.changingConversation = false
            case "app-permission-wait": model.requestingMicrophone = true
            case "app-hint-dismissed", "app-custom-levels": model.dismissHint()
            default: break
            }
            let panel = ListeningView(model: model, setup: phase == .ready ? pairs : nil)
                .environment(\.trackTwoPanelHeight, id == "app-constrained-height" ? 330 : nil)
            try quietNativeCapture(panel, id: id, appearance: appearance, suffix: suffix, output: output)
        }
        try quietNativeSettings(appearance: appearance, suffix: suffix, output: output)
    }
}

@MainActor private func quietNativeSettings(appearance: NSAppearance.Name, suffix: String, output: URL) throws {
    let suite = "quiet-native-settings-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let cases: [(String, TrackTwoPreferences.LoginStatus, String?, String, Bool)] = [
        ("settings-full", .disabled, nil, "", true), ("settings-login-enabled", .enabled, nil, "", true),
        ("settings-login-approval", .approval, nil, "", true), ("settings-login-unavailable", .unsupported, nil, "", true),
        ("settings-login-error", .disabled, "Could not change launch at login. Check Login Items in System Settings.", "", true),
        ("settings-notifications-denied", .disabled, nil, "Notifications are not allowed. Change this in System Settings.", true),
        ("settings-notifications-unavailable", .disabled, nil, "Notifications are unavailable. Check System Settings.", true),
        ("settings-ducking-off", .disabled, nil, "", false)
    ]
    for (id, login, error, notification, ducking) in cases {
        let preferences = TrackTwoPreferences(model: nil, defaults: defaults, inspectSystem: false)
        preferences.loginStatus = login
        preferences.loginError = error
        preferences.notifications = !notification.isEmpty
        preferences.notificationMessage = notification
        preferences.ducking = ducking
        let content = TrackTwoSettingsView(preferences: preferences, quit: {})
        try quietNativeCapture(content.frame(width: 540, height: content.preferredHeight),
                               id: id, appearance: appearance, suffix: suffix, output: output)
    }
    #if TRACK_TWO_UPDATES
    let preferences = TrackTwoPreferences(model: nil, defaults: defaults, inspectSystem: false)
    preferences.loginStatus = .disabled
    let updates = TrackTwoUpdates { .blocked }
    let unavailable = TrackTwoSettingsView(preferences: preferences, quit: {}, updates: updates)
    try quietNativeCapture(unavailable.frame(width: 540, height: unavailable.preferredHeight),
                           id: "settings-updates-unavailable", appearance: appearance, suffix: suffix, output: output)
    let model = ListeningModel(nameA: "First AirPods", nameB: "Second AirPods", microphoneStatus: .authorized)
    let ready = TrackTwoSettingsView(preferences: preferences, quit: {}, listening: model, manageUpdates: {})
    try quietNativeCapture(ready.frame(width: 540, height: ready.preferredHeight),
                           id: "settings-updates-ready", appearance: appearance, suffix: suffix, output: output)
    model.start()
    model.phase = .listening
    let active = TrackTwoSettingsView(preferences: preferences, quit: {}, updates: updates, listening: model)
    try quietNativeCapture(active.frame(width: 540, height: active.preferredHeight),
                           id: "settings-updates-active", appearance: appearance, suffix: suffix, output: output)
    #endif
}

@Test @MainActor func t62QuietNativePopoverResizesForVoiceRowsAndDismisses() throws {
    guard ProcessInfo.processInfo.environment["INTERCOM_UI_SNAPSHOT_DIR"] != nil else { return }
    let screen = try #require(NSScreen.main)
    let bounds = screen.visibleFrame
    let window = NSWindow(contentRect: NSRect(x: bounds.midX - 40, y: bounds.maxY - 100, width: 80, height: 32),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let anchor = NSButton(title: "Track Two", target: nil, action: nil)
    window.contentView = anchor
    window.orderFront(nil)
    let model = ListeningModel(nameA: "First AirPods", nameB: "Second AirPods", microphoneStatus: .authorized,
                               maximumDuration: .standalone)
    model.openSettings = {}
    let hosting = NSHostingController(rootView: ListeningView(model: model)
        .environment(\.trackTwoPanelHeight, bounds.height - 70))
    hosting.sizingOptions = [.preferredContentSize]
    let popover = NSPopover()
    popover.contentViewController = hosting
    popover.animates = false
    popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    defer { popover.close(); window.close() }

    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
    try #require(popover.isShown)
    let before = popover.contentSize

    model.conversation = true
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
    #expect(popover.contentSize.width == before.width && popover.contentSize.height > before.height)
    popover.close()
    #expect(!popover.isShown && model.phase == .ready && model.conversation)
}

@MainActor private func quietNativeCapture<Content: View>(
    _ content: Content, id: String, appearance: NSAppearance.Name, suffix: String, output: URL
) throws {
    let view = NSHostingView(rootView: content
        .environment(\.trackTwoIconURL, t61SnapshotIcon)
        .environment(\.appearsActive, true)
        .environment(\.colorScheme, appearance == .aqua ? .light : .dark)
        .background(Color(nsColor: .windowBackgroundColor)))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize), styleMask: [.borderless],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: appearance)
    window.contentView = view
    defer { window.contentView = nil; window.close() }
    let size = view.fittingSize
    #expect(size.width >= 390 && size.height > 100)
    if id == "app-constrained-height" { #expect(size.height <= 330) }
    view.frame = NSRect(origin: .zero, size: size)
    window.setContentSize(size)
    view.layoutSubtreeIfNeeded()
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    try png.write(to: output.appendingPathComponent("quiet-native-\(id)-\(suffix).png"))
}
