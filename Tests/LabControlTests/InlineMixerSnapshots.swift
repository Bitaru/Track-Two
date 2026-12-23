import AppKit
import ConversationCore
import Foundation
import SwiftUI
import Testing

@testable import LabControl

@Test @MainActor func t60ListeningSurface() throws {
    guard let directory = ProcessInfo.processInfo.environment["INTERCOM_UI_SNAPSHOT_DIR"], !directory.isEmpty else {
        return
    }
    let output = URL(fileURLWithPath: directory, isDirectory: true)
    for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        for scenario in [
            "ready", "active", "sample", "playback-only", "muted", "failure", "preparing",
            "global-default", "global-active", "long-ready", "long-active", "global-unsupported",
            "mac-conversation-ready-off", "mac-conversation-active-off", "mac-conversation-active-on",
            "mac-conversation-active-muted", "permission-unrequested", "permission-denied",
            "permission-restricted", "permission-unknown", "consent-ready", "actionable-failure", "success"
        ] {
            let suite = "t60-snapshot-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = t60ListeningScenario(scenario, defaults: defaults)
            let setup = !model.diagnostics && model.phase == .ready
                ? t61Setup([model.nameA, model.nameB], selected: 2) : nil
            let filename = "listening-\(scenario)-\(suffix).png"
            try t60SaveListeningSnapshot(model, setup: setup, appearance: appearance,
                                         url: output.appendingPathComponent(filename))
        }
        for (name, setup) in [
            ("standard", t61Setup(["Alex’s AirPods Pro", "Sam’s AirPods"], selected: 2)),
            ("mixed", t61Setup(["AirPods Max", "MOMENTUM 4"], selected: 2)),
            ("empty", t61Setup([])),
            ("one", t61Setup(["Alex"], selected: 1)),
            ("missing-saved", t61MissingSetup()),
            ("three", t61Setup(["Alex", "Sam", "Taylor"], selected: 2)),
            ("duplicate", t61Setup(["Alex", "Alex", "Sam"], selected: 2)),
            ("long", t61Setup(["Alex’s very long headphones for the living room", "Sam"], selected: 2))
        ] {
            let suite = "t61-snapshot-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = ListeningModel(nameA: setup.firstChoice?.name ?? "Alex",
                                       nameB: setup.secondChoice?.name ?? "Sam", microphoneStatus: .authorized,
                                       defaults: defaults, macAudioAvailable: true,
                                       maximumDuration: .standalone, diagnostics: false)
            model.openSettings = { Issue.record("Unexpected settings action while rendering") }
            try t60SaveListeningSnapshot(model, setup: setup, appearance: appearance,
                                         url: output.appendingPathComponent("listening-inline-\(name)-\(suffix).png"))
        }
    }
}

private func t60MicrophoneStatus(_ scenario: String) -> PermissionSnapshot.Status {
    switch scenario {
    case "permission-unrequested": return .notDetermined
    case "permission-denied", "playback-only": return .denied
    case "permission-restricted": return .restricted
    case "permission-unknown": return .unknown
    default: return .authorized
    }
}

@MainActor private func t60ListeningScenario(_ scenario: String, defaults: UserDefaults) -> ListeningModel {
    if scenario == "mac-conversation-ready-off" || scenario == "mac-conversation-active-off" {
        defaults.set(false, forKey: "listening.ducking")
    }
    let name = scenario.hasPrefix("long-")
        ? "Alex’s noise-cancelling headphones for the living room · 2C46" : "Alex’s AirPods Pro"
    let diagnostics = !scenario.hasPrefix("global-") && !scenario.hasPrefix("mac-conversation-")
        && !scenario.hasPrefix("permission-") && scenario != "consent-ready"
    let model = ListeningModel(nameA: name, nameB: "Sam’s AirPods",
                               microphoneStatus: t60MicrophoneStatus(scenario), defaults: defaults,
                               macAudioAvailable: scenario != "global-unsupported", diagnostics: diagnostics)
    model.openSettings = { Issue.record("Unexpected settings action while rendering") }
    model.changeConversation = { _ in Issue.record("Unexpected microphone action while rendering") }
    if scenario.hasPrefix("mac-conversation-") {
        model.conversation = true
        if !scenario.hasSuffix("-off") { model.setDucking(true) }
    } else if scenario.hasPrefix("long-") {
        model.duration = .thirtyMinutes
        model.conversation = true
    } else if scenario.hasPrefix("permission-") || scenario == "consent-ready" {
        model.conversation = scenario == "consent-ready"
    } else if scenario == "sample" {
        model.source = .sample
    } else if !scenario.hasPrefix("global-") {
        model.source = .file(URL(fileURLWithPath: "/Example.wav"))
        model.conversation = scenario != "playback-only"
    }
    t60ActivateListeningScenario(model, scenario: scenario)
    return model
}

@MainActor private func t60ActivateListeningScenario(_ model: ListeningModel, scenario: String) {
    guard ["active", "muted", "failure", "actionable-failure", "success", "preparing",
           "global-active", "long-active",
           "mac-conversation-active-off", "mac-conversation-active-on",
           "mac-conversation-active-muted"].contains(scenario) else { return }
    model.start()
    if scenario != "preparing" { model.phase = .listening }
    if scenario == "muted" || scenario == "mac-conversation-active-muted" { model.setMuted(true) }
    if scenario == "failure" || scenario == "actionable-failure" {
        model.message = ListeningSelection.Feedback.stalled
        model.failed = true
        model.phase = .finished
    } else if scenario == "success" {
        model.message = "Listening finished."
        model.phase = .finished
    }
}

@MainActor private func t60SaveListeningSnapshot(
    _ model: ListeningModel, setup: ListeningSetup? = nil, appearance: NSAppearance.Name, url: URL
) throws {
    let view = NSHostingView(rootView: ListeningView(model: model, setup: setup)
        .environment(\.trackTwoIconURL, t61SnapshotIcon)
        .environment(\.appearsActive, true)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.colorScheme, appearance == .aqua ? .light : .dark))
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: view.fittingSize),
        styleMask: [.borderless], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: appearance)
    window.contentView = view
    defer {
        window.contentView = nil
        window.close()
    }
    view.frame = NSRect(origin: .zero, size: view.fittingSize)
    window.setContentSize(view.frame.size)
    view.layoutSubtreeIfNeeded()
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let data = try #require(bitmap.representation(using: .png, properties: [:]))
    try data.write(to: url)
}
