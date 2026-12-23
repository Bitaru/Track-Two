import Testing

@testable import LabControl

@Test func t60NoticeDeduplicatesIncident() throws {
    var incident = TrackTwoNoticeIncident()
    let initial = incident.interrupt(id: "first", panelVisible: false)
    let generation = try #require(initial)
    let sent = incident.claim(generation, optedIn: true, allowed: true)
    let repeatEvent = incident.interrupt(id: "first", panelVisible: false)
    let repeatSend = incident.claim(generation, optedIn: true, allowed: true)
    #expect(sent && repeatEvent == nil && !repeatSend)
}

@Test func t60NoticeHonorsDenialAndPanelVisibility() throws {
    var incident = TrackTwoNoticeIncident()
    let initial = incident.interrupt(id: "first", panelVisible: false)
    let generation = try #require(initial)
    let denied = incident.claim(generation, optedIn: true, allowed: false)
    let optedOut = incident.claim(generation, optedIn: false, allowed: true)
    let visible = incident.interrupt(id: "first", panelVisible: true)
    let foreground = incident.claim(generation, optedIn: true, allowed: true)
    #expect(!denied && !optedOut && visible == nil && !foreground)
}

@Test func t60NoticeDropsStaleIncident() throws {
    var incident = TrackTwoNoticeIncident()
    let first = incident.interrupt(id: "first", panelVisible: false)
    let old = try #require(first)
    incident.clear()
    let second = incident.interrupt(id: "second", panelVisible: false)
    let current = try #require(second)
    let stale = incident.claim(old, optedIn: true, allowed: true)
    let fresh = incident.claim(current, optedIn: true, allowed: true)
    #expect(!stale && fresh)
}
