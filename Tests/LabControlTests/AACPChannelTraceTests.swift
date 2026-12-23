import Foundation
import Testing
@testable import LabControl

@Test func aacpTraceMatchesAndPreservesComparisons() {
    let trace = AACPChannelTrace()
    var returned: NSObject? = NSObject()
    let other = NSObject()
    trace.record(.request, channel: nil, delegateMatches: nil)
    trace.record(.returned, channel: returned, delegateMatches: true)
    trace.record(.opened, channel: returned, delegateMatches: true)
    trace.record(.notification, channel: other, delegateMatches: false)
    returned = nil
    trace.record(.shutdown, channel: nil, delegateMatches: nil)
    let details = trace.details()
    #expect(details[1].contains("present=true matches_returned=true delegate_matches=true"))
    #expect(details[2].contains("present=true matches_returned=true delegate_matches=true"))
    #expect(details[3].contains("present=true matches_returned=false delegate_matches=false"))
    #expect(details[4].contains("present=false matches_returned=unknown delegate_matches=unknown"))
}

@Test func aacpTraceResolvesEarlyEventsWithoutRetainingObjects() {
    let trace = AACPChannelTrace()
    let returned = NSObject()
    let unrelated = NSObject()
    weak var lost: NSObject?
    do {
        let object = NSObject()
        lost = object
        trace.record(.opened, channel: object, delegateMatches: nil)
    }
    #expect(lost == nil)
    trace.record(.notification, channel: returned, delegateMatches: true, at: 1_000)
    trace.record(.closed, channel: unrelated, delegateMatches: false, at: 2_000)
    trace.record(.request, channel: nil, delegateMatches: nil, at: 3_000)
    withExtendedLifetime(unrelated) {
        trace.record(.returned, channel: returned, delegateMatches: nil, at: 4_000)
    }
    let details = trace.details()
    #expect(details[0].contains("present=true matches_returned=unknown"))
    #expect(details[1].contains("present=true matches_returned=true"))
    #expect(details[2].contains("present=true matches_returned=false"))
    #expect(details[1].contains("elapsed_us=-2 "))
    #expect(details[3].contains("elapsed_us=0 "))
}

@Test func aacpTraceDoesNotRetainReturnedChannel() {
    let trace = AACPChannelTrace()
    weak var observed: NSObject?
    do {
        let object = NSObject()
        observed = object
        trace.record(.returned, channel: object, delegateMatches: nil)
    }
    #expect(observed == nil)
    trace.record(.finished, channel: NSObject(), delegateMatches: nil)
    let details = trace.details()
    #expect(details[0].contains("matches_returned=true"))
    #expect(details[1].contains("present=true matches_returned=unknown"))
}

@Test func aacpDataBurstPreservesFirstIdentityAndCleanupEvidence() {
    let trace = AACPChannelTrace()
    let channel = NSObject()
    let other = NSObject()
    trace.record(.request, channel: nil, delegateMatches: nil, at: 0)
    trace.record(.firstData, channel: other, delegateMatches: nil, at: 1_000)
    withExtendedLifetime(other) {
        trace.record(.returned, channel: channel, delegateMatches: true, at: 2_000)
    }
    for _ in 0..<100 {
        trace.record(.firstData, channel: channel, delegateMatches: nil)
    }
    trace.record(.closed, channel: channel, delegateMatches: true)
    let details = trace.details()
    #expect(details.filter { $0.hasPrefix("kind=firstData ") } == [
        "kind=firstData elapsed_us=1 present=true matches_returned=false delegate_matches=unknown"
    ])
    #expect(details.last?.hasPrefix("kind=closed ") == true)
    #expect(details.last?.contains("matches_returned=true") == true)
}

@Test func aacpTraceBoundsEventsAndReportsOverflow() {
    let trace = AACPChannelTrace()
    for _ in 0..<200 {
        trace.record(.notification, channel: nil, delegateMatches: nil)
    }
    let details = trace.details()
    #expect(details.count < 200)
    #expect(details.first?.contains("kind=notification") == true)
    #expect(details.last == "overflow=true")
}
