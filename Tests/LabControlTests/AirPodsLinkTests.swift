import Foundation
import IOBluetooth
import Testing
@testable import LabControl

@Test func aacpDataDoesNotEstablishOwnershipOrModifyTheBuffer() throws {
    let link = AirPodsLink()
    let delegate: any IOBluetoothL2CAPChannelDelegate = link
    let receive = try #require(delegate.l2capChannelData)
    var byte: UInt8 = 0xA5
    receive(nil, &byte, 1)
    receive(nil, nil, 0)
    #expect(byte == 0xA5)
    #expect(link.state == .waiting)
    #expect(link.closeOwned())
}

@Test func aacpPendingRequestRetainsChannelUntilTrackerTeardown() {
    weak var weakChannel: NSObject?
    var ownership: AACPChannelOwnership? = AACPChannelOwnership()
    do {
        let channel = NSObject()
        weakChannel = channel
        ownership?.submitted(channel, status: 0)
    }

    #expect(weakChannel != nil)
    #expect(ownership?.state == .waiting)
    ownership = nil
    #expect(weakChannel == nil)
}

@Test func aacpCallbackFirstRetainsChannelThroughMatchingSubmission() throws {
    weak var weakChannel: NSObject?
    var ownership: AACPChannelOwnership? = AACPChannelOwnership()
    do {
        let channel = NSObject()
        weakChannel = channel
        ownership?.opened(channel, status: 0, matches: true)
    }

    #expect(weakChannel != nil)
    do {
        let channel = try #require(weakChannel)
        ownership?.submitted(channel, status: 0)
        #expect(ownership?.owned === channel)
        ownership?.beginShutdown()
        #expect(ownership?.needsLateClose == true)
        ownership?.markCloseIssued()
        ownership?.closed(channel)
        #expect(ownership?.cleanupConfirmed == true)
    }
    #expect(weakChannel != nil)
    ownership = nil
    #expect(weakChannel == nil)
}

@Test func aacpLateOpenRetainsChannelUntilMatchingCloseAndTeardown() throws {
    weak var weakChannel: NSObject?
    var ownership: AACPChannelOwnership? = AACPChannelOwnership()
    do {
        let channel = NSObject()
        weakChannel = channel
        ownership?.submitted(channel, status: 0)
    }

    ownership?.beginShutdown()
    #expect(ownership?.needsLateClose == false)
    #expect(ownership?.cleanupConfirmed == false)
    do {
        let channel = try #require(weakChannel)
        ownership?.opened(channel, status: 0, matches: true)
        #expect(ownership?.owned === channel)
        #expect(ownership?.needsLateClose == true)
        ownership?.markCloseIssued()
        #expect(ownership?.needsLateClose == false)
        #expect(ownership?.cleanupConfirmed == false)
        ownership?.closed(channel)
        #expect(ownership?.cleanupConfirmed == true)
        #expect(ownership?.needsLateClose == false)
    }
    #expect(weakChannel != nil)
    ownership = nil
    #expect(weakChannel == nil)
}

@Test func aacpUnrelatedCallbackCannotAuthorizeCloseOrEscapeTeardown() {
    weak var weakRequested: NSObject?
    weak var weakUnrelated: NSObject?
    var ownership: AACPChannelOwnership? = AACPChannelOwnership()
    do {
        let requested = NSObject()
        let unrelated = NSObject()
        weakRequested = requested
        weakUnrelated = unrelated
        ownership?.submitted(requested, status: 0)
        ownership?.beginShutdown()
        ownership?.opened(unrelated, status: 0, matches: true)
    }

    #expect(weakRequested != nil)
    #expect(weakUnrelated != nil)
    #expect(ownership?.owned == nil)
    #expect(ownership?.needsLateClose == false)
    #expect(ownership?.cleanupConfirmed == false)
    ownership = nil
    #expect(weakRequested == nil)
    #expect(weakUnrelated == nil)
}

@Test func aacpSynchronousCompletionRequiresReturnedIdentity() {
    let channel = NSObject()
    let ownership = AACPChannelOwnership()
    ownership.opened(channel, status: 0, matches: true)
    #expect(ownership.state == .waiting)
    ownership.submitted(channel, status: 0)
    #expect(ownership.state == .open)
    #expect(ownership.owned === channel)
}

@Test func aacpWrongAndDuplicateCompletionsAreAmbiguous() {
    let channel = NSObject()
    let other = NSObject()
    let wrong = AACPChannelOwnership()
    wrong.submitted(channel, status: 0)
    wrong.opened(other, status: 0, matches: true)
    #expect(wrong.state == .ambiguous)
    #expect(wrong.owned == nil)

    let metadata = AACPChannelOwnership()
    metadata.submitted(channel, status: 0)
    metadata.opened(channel, status: 0, matches: false)
    #expect(metadata.state == .ambiguous)
    #expect(metadata.owned == nil)

    let duplicate = AACPChannelOwnership()
    duplicate.submitted(channel, status: 0)
    duplicate.opened(channel, status: 0, matches: true)
    duplicate.opened(channel, status: 0, matches: true)
    #expect(duplicate.state == .ambiguous)
}

@Test func aacpCleanupRequiresObservedOwnedClose() {
    let channel = NSObject()
    let ownership = AACPChannelOwnership()
    ownership.submitted(channel, status: 0)
    ownership.beginShutdown()
    #expect(!ownership.cleanupConfirmed)
    ownership.opened(channel, status: 0, matches: true)
    #expect(ownership.needsLateClose)
    ownership.markCloseIssued()
    #expect(!ownership.needsLateClose)
    #expect(!ownership.cleanupConfirmed)
    ownership.closed(channel)
    #expect(ownership.cleanupConfirmed)
    #expect(ownership.state == .closed)
}

@Test func aacpRemoteCloseBeforeShutdownDoesNotConfirmCleanup() {
    let channel = NSObject()
    let ownership = AACPChannelOwnership()
    ownership.submitted(channel, status: 0)
    ownership.opened(channel, status: 0, matches: true)
    ownership.closed(channel)
    #expect(ownership.state == .closed)
    #expect(!ownership.cleanupConfirmed)

    ownership.beginShutdown()
    #expect(!ownership.needsLateClose)
    #expect(!ownership.closeIssued)
    #expect(!ownership.cleanupConfirmed)
}

@Test func aacpRemoteCloseDuringShutdownDoesNotConfirmCleanup() {
    let channel = NSObject()
    let ownership = AACPChannelOwnership()
    ownership.submitted(channel, status: 0)
    ownership.opened(channel, status: 0, matches: true)
    ownership.beginShutdown()
    #expect(ownership.needsLateClose)
    ownership.closed(channel)
    #expect(ownership.state == .closed)
    #expect(!ownership.needsLateClose)
    #expect(!ownership.cleanupConfirmed)
}

@Test func aacpAppIssuedCloseConfirmsCleanupOnlyAfterCallback() {
    let channel = NSObject()
    let ownership = AACPChannelOwnership()
    ownership.submitted(channel, status: 0)
    ownership.opened(channel, status: 0, matches: true)
    ownership.beginShutdown()
    ownership.markCloseIssued()
    #expect(!ownership.needsLateClose)
    #expect(!ownership.cleanupConfirmed)
    ownership.closed(channel)
    #expect(ownership.state == .closed)
    #expect(ownership.cleanupConfirmed)
    ownership.closed(channel)
    #expect(ownership.state == .ambiguous)
    #expect(!ownership.cleanupConfirmed)
}

@Test func aacpUnrelatedCloseDoesNotConfirmCleanup() {
    let channel = NSObject()
    let ownership = AACPChannelOwnership()
    ownership.submitted(channel, status: 0)
    ownership.opened(channel, status: 0, matches: true)
    ownership.beginShutdown()
    ownership.closed(NSObject())
    #expect(ownership.state == .ambiguous)
    #expect(!ownership.cleanupConfirmed)
}

@Test func aacpFailuresNeverEstablishOwnership() {
    let channel = NSObject()
    let immediate = AACPChannelOwnership()
    immediate.submitted(nil, status: -1)
    #expect(immediate.state == .failed(-1))
    #expect(immediate.cleanupConfirmed)
    immediate.opened(channel, status: 0, matches: true)
    #expect(immediate.state == .ambiguous)

    let callback = AACPChannelOwnership()
    callback.opened(channel, status: -2, matches: true)
    callback.submitted(channel, status: 0)
    #expect(callback.state == .failed(-2))
    #expect(callback.owned == nil)
    #expect(!callback.cleanupConfirmed)

    let inconsistent = AACPChannelOwnership()
    inconsistent.opened(channel, status: 0, matches: true)
    inconsistent.submitted(nil, status: -1)
    #expect(inconsistent.state == .ambiguous)
    #expect(inconsistent.owned == nil)
}

@Test func aacpFailedCompletionRequiresIdentityButNotLiveMetadata() {
    let channel = NSObject()
    let ownership = AACPChannelOwnership()
    ownership.submitted(channel, status: 0)
    ownership.opened(channel, status: -42, matches: false)
    #expect(ownership.state == .failed(-42))
    #expect(ownership.owned == nil)
    #expect(!ownership.cleanupConfirmed)

    let foreign = AACPChannelOwnership()
    foreign.submitted(channel, status: 0)
    foreign.opened(NSObject(), status: -42, matches: false)
    #expect(foreign.state == .ambiguous)
    #expect(foreign.owned == nil)
}

@Test func aacpAmbiguousCloseCannotBeRepairedByOwnedClose() {
    let channel = NSObject()
    let ownership = AACPChannelOwnership()
    ownership.submitted(channel, status: 0)
    ownership.opened(channel, status: 0, matches: true)
    ownership.beginShutdown()
    ownership.markCloseIssued()
    ownership.closed(NSObject())
    ownership.closed(channel)
    #expect(ownership.state == .ambiguous)
    #expect(!ownership.cleanupConfirmed)
}

@Test func aacpFailedCloseCannotConfirmCleanup() {
    let channel = NSObject()
    let ownership = AACPChannelOwnership()
    ownership.submitted(channel, status: 0)
    ownership.opened(channel, status: 0, matches: true)
    ownership.beginShutdown()
    ownership.markCloseIssued()
    ownership.closed(channel)
    ownership.invalidate()
    #expect(ownership.state == .ambiguous)
    #expect(!ownership.needsLateClose)
    #expect(!ownership.cleanupConfirmed)
    ownership.closed(channel)
    #expect(!ownership.cleanupConfirmed)
}

@Test func aacpStartRequiresExactPairedConnectionState() {
    #expect(AirPodsLink.permitsStart(.connected, paired: true, connected: true))
    #expect(!AirPodsLink.permitsStart(.connected, paired: true, connected: false))
    #expect(!AirPodsLink.permitsStart(.connected, paired: false, connected: true))
    #expect(AirPodsLink.permitsStart(.disconnected, paired: true, connected: false))
    #expect(!AirPodsLink.permitsStart(.disconnected, paired: true, connected: true))
    #expect(!AirPodsLink.permitsStart(.disconnected, paired: false, connected: false))
}

@Test func aacpAddressBindingUsesExactSixHexOctets() {
    #expect(AirPodsLink.normalize("aa:bb:00:11:22:ff") == "AA-BB-00-11-22-FF")
    #expect(AirPodsLink.normalize("AA-BB-00-11-22-FF") == "AA-BB-00-11-22-FF")
    #expect(AirPodsLink.normalize("AA-BB-00-11-22-FF:input") == nil)
    #expect(AirPodsLink.normalize("AA-BB-00-11-22-FG") == nil)
    #expect(!AirPodsLink.validAddress("aa-bb-00-11-22-ff"))
}
