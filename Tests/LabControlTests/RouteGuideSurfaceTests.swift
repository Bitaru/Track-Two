import Testing

@testable import LabControl

@Test func t50RouteOneShotIgnoresInjectedSurface() throws {
    let selection = t50RouteSelection()
    let surface = T50RouteSurface()
    _ = try RoutePreparation.observe(
        selection: selection, guide: false, probe: t50RouteProbe(selection: selection),
        clock: .init(now: { 0 }, sleep: { _ in }), surface: surface, prompt: { _ in })
    #expect(surface.screens.isEmpty && !surface.closed)
}

@Test func t50RouteStopOnConnectADisplaySuppressesCue() throws {
    let selection = t50RouteSelection()
    let surface = T50RouteSurface()
    var time = 0.0
    var prompts: [RoutePreparation.Prompt] = []
    surface.respond = { screen, _ in screen == .connectA ? .cancelled : .started }
    let report = try RoutePreparation.observe(
        selection: selection, guide: true,
        probe: t50RouteProbe(selection: selection, includeA: { prompts.contains(.connectA) }),
        clock: .init(now: { time }, sleep: { _ in time += 0.125 }),
        surface: surface, prompt: { prompts.append($0) })
    #expect(report.reason == "cancelled" && !report.ready && report.cueSeconds == nil)
    #expect(prompts == [.connectB])
    #expect(surface.screens.contains { $0.0 == .connectA })
    #expect(surface.closed)
}

@Test func t50RouteConnectACountdownDecreasesWhileWaiting() throws {
    let selection = t50RouteSelection()
    let surface = T50RouteSurface()
    var time = 0.0
    var prompts: [RoutePreparation.Prompt] = []
    let report = try RoutePreparation.observe(
        selection: selection, guide: true,
        probe: t50RouteProbe(selection: selection, includeA: { prompts.contains(.connectA) && time >= 3 }),
        clock: .init(now: { time }, sleep: { _ in time += 0.125 }),
        surface: surface, prompt: { prompts.append($0) })
    let seconds = surface.screens.filter { $0.0 == .connectA }.map { $0.1 }
    #expect(report.ready)
    #expect((seconds.first ?? 0) - (seconds.last ?? 0) >= 2)
}

@Test func t50RouteCueTimeIncludesDisplayDelay() throws {
    let selection = t50RouteSelection()
    let surface = T50RouteSurface()
    var time = 0.0
    var shownAt: Double?
    var prompts: [RoutePreparation.Prompt] = []
    surface.respond = { screen, _ in
        if screen == .connectA && shownAt == nil {
            time += 0.3
            shownAt = time
        }
        return .started
    }
    let report = try RoutePreparation.observe(
        selection: selection, guide: true,
        probe: t50RouteProbe(selection: selection, includeA: { prompts.contains(.connectA) }),
        clock: .init(now: { time }, sleep: { _ in time += 0.125 }),
        surface: surface, prompt: { prompts.append($0) })
    #expect(report.ready)
    #expect(report.cueSeconds == shownAt)
}
