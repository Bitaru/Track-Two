import AppKit
import CoreAudio
import SwiftUI
import Testing

@testable import LabControl

func t61Devices(_ names: [String]) -> [Endpoint] {
    names.enumerated().flatMap { index, name in
        let address = String(format: "AA-BB-CC-00-00-%02X", index + 1)
        let base = UInt32(10 + index * 2)
        return [
            Endpoint(uid: address + ":input", deviceID: base, name: name,
                     transport: kAudioDeviceTransportTypeBluetooth, inputChannels: 1, outputChannels: 0),
            Endpoint(uid: address + ":output", deviceID: base + 1, name: name,
                     transport: kAudioDeviceTransportTypeBluetooth, inputChannels: 0, outputChannels: 2,
                     headsetFamily: .airPods)
        ]
    }
}

@MainActor func t61Setup(_ names: [String], selected: Int = 0) -> ListeningSetup {
    let devices = t61Devices(names)
    let setup = ListeningSetup(loadInventory: { devices })
    if selected > 0, let first = setup.headsets.first { setup.select(first, for: 1) }
    if selected > 1, setup.headsets.count > 1 { setup.select(setup.headsets[1], for: 2) }
    return setup
}

@MainActor func t61MissingSetup() -> ListeningSetup {
    let saved = t61Setup(["Alex", "Sam"], selected: 2).selection()
    let setup = t61Setup(["Alex"])
    setup.restore(saved)
    return setup
}

var t61SnapshotIcon: URL? {
    ProcessInfo.processInfo.environment["INTERCOM_UI_ICON_FILE"].map { URL(fileURLWithPath: $0) }
}

@Test @MainActor func t61HomePresentation() {
    let setup = t61Setup(["Alex", "Sam"], selected: 2)
    let home = TrackTwoHome(mode: .stopped, setup: setup, message: "", open: {}, settings: {}, dismiss: {}, quit: {})
    #expect(home.status == "Sharing stopped")
    #expect(!home.mode.needsAttention && setup.canContinue)
    #expect(TrackTwoHome(mode: .retry, setup: setup, message: "", open: {}, settings: {}, dismiss: {}, quit: {}).status
        == "Sharing didn’t start")
    #expect(TrackTwoHome(mode: .uncertain, setup: setup, message: "", open: {}, settings: {}, dismiss: {}, quit: {})
        .showsOutputWarning)
    let empty = TrackTwoHome(mode: .idle, setup: t61Setup([]), message: "",
                             open: {}, settings: {}, dismiss: {}, quit: {})
    let one = TrackTwoHome(mode: .idle, setup: t61Setup(["Alex"]), message: "",
                           open: {}, settings: {}, dismiss: {}, quit: {})
    let three = TrackTwoHome(mode: .idle, setup: t61Setup(["Alex", "Sam", "Taylor"]), message: "",
                             open: {}, settings: {}, dismiss: {}, quit: {})
    let missing = TrackTwoHome(mode: .idle, setup: t61MissingSetup(), message: "",
                               open: {}, settings: {}, dismiss: {}, quit: {})
    #expect(empty.status == "Connect your headphones")
    #expect(one.status == "Connect a second pair")
    #expect(three.status == "Choose headphones")
    #expect(missing.status == "Headphones unavailable")
    let ownership = ListeningSelection.Feedback.ownership
    let blocked = TrackTwoHome(mode: .blocked, setup: setup, message: ownership,
                               open: {}, settings: {}, dismiss: {}, quit: {})
    let disconnected = TrackTwoHome(mode: .blocked, setup: t61MissingSetup(), message: ownership,
                                    open: {}, settings: {}, dismiss: {}, quit: {})
    #expect(blocked.status == "Sharing couldn’t start")
    #expect(blocked.showsMessage && disconnected.showsMessage)
    #expect(ownership.contains("Control Center > Sound"))
}

@Test @MainActor func t61HomeSnapshots() throws {
    guard let directory = ProcessInfo.processInfo.environment["INTERCOM_UI_SNAPSHOT_DIR"], !directory.isEmpty else {
        return
    }
    let output = URL(fileURLWithPath: directory, isDirectory: true)
    let long = "Alex’s very long noise-cancelling headphones for the living room"
    struct Scenario {
        let name: String
        let mode: TrackTwoHome.Mode
        let setup: ListeningSetup
        let message: String
    }
    var connected = t61Devices(["Alex’s AirPods Pro", "Sam’s AirPods"])
    let interrupted = ListeningSetup(loadInventory: { connected })
    connected = t61Devices(["Alex’s AirPods Pro"])
    interrupted.refresh()
    let scenarios: [Scenario] = [
        Scenario(name: "empty", mode: .idle, setup: t61Setup([]), message: ""),
        Scenario(name: "one", mode: .idle, setup: t61Setup(["Alex"], selected: 1), message: ""),
        Scenario(name: "missing-saved", mode: .idle, setup: t61MissingSetup(), message: ""),
        Scenario(name: "three", mode: .idle, setup: t61Setup(["Alex", "Sam", "Taylor"], selected: 1), message: ""),
        Scenario(name: "duplicate", mode: .idle, setup: t61Setup(["Alex", "Alex", "Sam"], selected: 2), message: ""),
        Scenario(name: "long", mode: .idle, setup: t61Setup([long, "Sam"], selected: 2), message: ""),
        Scenario(name: "interrupted", mode: .interrupted, setup: interrupted,
                 message: ListeningSelection.Feedback.reconnect),
        Scenario(name: "recovered", mode: .interrupted, setup: t61Setup(["Alex’s AirPods Pro", "Sam’s AirPods"]),
                 message: ListeningSelection.Feedback.reconnect),
        Scenario(name: "route-interrupted", mode: .interrupted,
                 setup: t61Setup(["Alex’s AirPods Pro", "Sam’s AirPods"], selected: 2),
                 message: ListeningSelection.Feedback.routeUnavailable),
        Scenario(name: "audio-access", mode: .blocked, setup: t61Setup(["Alex’s AirPods Pro", "Sam’s AirPods"]),
                 message: ListeningSelection.Feedback.audioPermission),
        Scenario(name: "ownership", mode: .blocked,
                 setup: t61Setup(["Alex’s AirPods Pro", "Sam’s AirPods"], selected: 2),
                 message: ListeningSelection.Feedback.ownership),
        Scenario(name: "retry", mode: .retry, setup: t61Setup(["Alex", "Sam"], selected: 2),
                 message: "Sharing didn’t start."),
        Scenario(name: "uncertain", mode: .uncertain, setup: t61Setup(["Alex", "Sam"], selected: 2),
                 message: "Cleanup could not be confirmed."),
        Scenario(name: "bluetooth", mode: .blocked, setup: t61Setup([]),
                 message: ListeningSelection.Feedback.bluetoothPermission)
    ]
    for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        for scenario in scenarios {
            let home = TrackTwoHome(mode: scenario.mode, setup: scenario.setup, message: scenario.message,
                                    open: {}, settings: {}, dismiss: {}, quit: {},
                                    bluetooth: scenario.name == "bluetooth" ? {} : nil)
            try t61SaveHomeSnapshot(home, appearance: appearance,
                                    url: output.appendingPathComponent("home-\(scenario.name)-\(suffix).png"))
        }
    }
}

@MainActor private func t61SaveHomeSnapshot(_ home: TrackTwoHome, appearance: NSAppearance.Name, url: URL) throws {
    let view = NSHostingView(rootView: home
        .environment(\.trackTwoIconURL, t61SnapshotIcon)
        .environment(\.appearsActive, true)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.colorScheme, appearance == .aqua ? .light : .dark))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: appearance)
    window.contentView = view
    defer { window.contentView = nil; window.close() }
    view.frame = NSRect(origin: .zero, size: view.fittingSize)
    window.setContentSize(view.frame.size)
    view.layoutSubtreeIfNeeded()
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let data = try #require(bitmap.representation(using: .png, properties: [:]))
    try data.write(to: url)
}
