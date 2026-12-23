import AppKit
import Foundation
import Testing

@testable import LabControl

@Test @MainActor func t50RoutePanelPreviewAndControls() throws {
    guard let directory = ProcessInfo.processInfo.environment["INTERCOM_ROUTE_PANEL_OUTPUT"],
        directory.hasPrefix("/")
    else { return }
    let output = URL(fileURLWithPath: directory, isDirectory: true)
    let guide = try RouteGuidePanel()
    defer { guide.close() }
    guide.state.panel.title = "Route check — UI preview"
    #expect(guide.state.start.acceptsFirstMouse(for: nil))
    #expect(guide.state.stop.acceptsFirstMouse(for: nil))

    func capture(_ name: String) throws {
        let content = try #require(guide.state.panel.contentView)
        content.layoutSubtreeIfNeeded()
        let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: output.appendingPathComponent("route-guide-\(name).png"))
    }

    #expect(guide.update(.setup, secondsLeft: 120) == .waiting)
    #expect(guide.state.countdown.stringValue.contains("120"))
    try capture("setup")
    #expect(guide.update(.setup, secondsLeft: 119) == .waiting)
    #expect(guide.state.countdown.stringValue == "Time remaining: 119 seconds")
    #expect(guide.update(.setup, secondsLeft: 1) == .waiting)
    #expect(guide.state.countdown.stringValue == "Time remaining: 1 second")
    #expect(guide.update(.setup, secondsLeft: 0) == .waiting)
    #expect(guide.state.countdown.stringValue == "Time remaining: 0 seconds")
    guide.state.start.performClick(nil)
    #expect(guide.update(.waitingForB, secondsLeft: 45) == .started)
    try capture("waiting")
    #expect(guide.update(.connectA, secondsLeft: 32) == .started)
    #expect(guide.state.visible)
    #expect(guide.state.heading.stringValue == "Connect A now")
    #expect(guide.state.instruction.stringValue.contains("Mac Bluetooth menu"))
    #expect(guide.state.countdown.stringValue.contains("32"))
    try capture("cue")
    #expect(guide.update(.finished("ready"), secondsLeft: 0) == .started)
    #expect(guide.state.visible)
    #expect(guide.state.countdown.isHidden && guide.state.start.isHidden)
    #expect(guide.state.stop.title == "Dismiss")
    try capture("success")
    #expect(guide.update(.finished("timeout"), secondsLeft: 0) == .started)
    try capture("timeout")
    t50RoutePanelOutcomes(guide)
    guide.state.stop.performClick(nil)
    #expect(guide.update(.finished("timeout"), secondsLeft: 0) == .cancelled)
    guide.close()
    try t50RoutePanelCancellationAndVisibility()
}

@MainActor private func t50RoutePanelOutcomes(_ guide: RouteGuidePanel) {
    #expect(guide.update(.finished("lostB"), secondsLeft: 0) == .started)
    #expect(guide.state.heading.stringValue == "B is no longer available")
    #expect(
        guide.state.instruction.stringValue == "B changed, is busy, or cannot be used. "
            + "The route check could not finish.")
    #expect(guide.update(.finished("hiddenA"), secondsLeft: 0) == .started)
    #expect(guide.state.heading.stringValue == "A is hidden")
    #expect(
        guide.state.instruction.stringValue
            == "A is known, but it is hidden and cannot be used for this check.")
}

@MainActor private func t50RoutePanelCancellationAndVisibility() throws {
    let stopped = try RouteGuidePanel()
    defer { stopped.close() }
    stopped.state.panel.title = "Route check — UI preview"
    stopped.state.stop.performClick(nil)
    stopped.state.start.performClick(nil)
    #expect(stopped.update(.setup, secondsLeft: 120) == .cancelled)
    stopped.close()

    let active = try RouteGuidePanel()
    defer { active.close() }
    active.state.panel.title = "Route check — UI preview"
    active.state.start.performClick(nil)
    #expect(active.update(.waitingForB, secondsLeft: 45) == .started)
    active.state.stop.performClick(nil)
    #expect(active.update(.connectA, secondsLeft: 44) == .cancelled)
    active.close()

    let hidden = try RouteGuidePanel()
    defer { hidden.close() }
    hidden.state.panel.title = "Route check — UI preview"
    hidden.state.panel.orderOut(nil)
    #expect(hidden.update(.setup, secondsLeft: 120) == .unavailable)
    hidden.state.panel.orderFrontRegardless()
    #expect(hidden.update(.setup, secondsLeft: 119) == .unavailable)
    hidden.close()

    let closed = try RouteGuidePanel()
    defer { closed.close() }
    closed.state.panel.title = "Route check — UI preview"
    closed.state.panel.performClose(nil)
    #expect(closed.update(.setup, secondsLeft: 120) == .cancelled)
}
