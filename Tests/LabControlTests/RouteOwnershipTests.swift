import Foundation
import Testing
@testable import LabControl

private let ownershipSelection = Selection(
    schemaVersion: 1,
    participantA: .init(inputUID: "AA-BB-CC-DD-EE-01:input", outputUID: "AA-BB-CC-DD-EE-01:output"),
    participantB: .init(inputUID: "aa:bb:cc:dd:ee:02:input", outputUID: "aa:bb:cc:dd:ee:02:output")
)

private func ownershipEvent(_ time: Int, _ message: String, path: String = "/usr/libexec/audioaccessoryd") -> String {
    let object: [String: Any] = ["processImagePath": path, "machTimestamp": time, "eventMessage": message]
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return (String(data: data, encoding: .utf8) ?? "") + "\n"
}

private func ownershipRead(_ text: String, selection: Selection = ownershipSelection) throws -> RouteOwnership.Report {
    var chunks = [Data(text.utf8)].makeIterator()
    return try RouteOwnership.read(selection: selection) { chunks.next() }
}

@Test func t40StartupOwnershipCoalescesAndRedacts() throws {
    let first = "OwnershipChanged: Received AACP message. Wx aa:bb:cc:dd:ee:01 isOwned yes"
    let duplicate = "Updating Wx ownership AA:BB:CC:DD:EE:01 no -> yes"
    let second = "Updating Wx ownership AA:BB:CC:DD:EE:02 yes -> no"
    let stream = ownershipEvent(10, first) + ownershipEvent(11, duplicate) + ownershipEvent(12, second)
        + "{\"finished\":1,\"count\":3}\n"
    let report = try ownershipRead(stream)
    #expect(report.status == "OBSERVED")
    #expect(report.participantA.state == "owned" && report.participantA.acquired == 1)
    #expect(report.participantB.state == "notOwned" && report.participantB.relinquished == 1)
    let json = String(data: try JSONEncoder().encode(report), encoding: .utf8)!
    for secret in ["AA", "audioaccessoryd", "OwnershipChanged", "10", "11", "12"] {
        #expect(!json.contains(secret))
    }
}

@Test func t40StartupOwnershipRejectsAmbiguousSignals() throws {
    let messages = [
        "Request OwnershipChanged: Received AACP message. Wx AA:BB:CC:DD:EE:01 isOwned yes",
        "OwnershipChanged: Received AACP message. Wx <private> isOwned yes",
        "OwnershipChanged: Received AACP message. Wx AA:BB:CC:DD:EE:03 isOwned yes",
        "OwnershipChanged: Received AACP message. Wx AA:BB-CC:DD:EE:01 isOwned yes",
        "OwnershipChanged: Received AACP message. Wx AA:BB:CC:DD:EE isOwned yes",
        "OwnershipChanged: Received AACP message. Wx prefixAA:BB:CC:DD:EE:01 isOwned yes",
        "OwnershipChanged: Received AACP message. Wx AA:BB:CC:DD:EE:01suffix isOwned yes",
        "Updating Wx ownership AA:BB:CC:DD:EE:01 yes -> yes",
        "Updating Wx ownership AA:BB:CC:DD:EE:01 no -> yes extra",
        "profile voice"
    ]
    let report = try ownershipRead(messages.enumerated().map { ownershipEvent($0.offset + 1, $0.element) }.joined())
    #expect(report.status == "NO_EVIDENCE")
    #expect(report.participantA.state == "unobserved" && report.participantB.state == "unobserved")
}

@Test func t40StartupOwnershipRejectsInvalidStreamsAndAliases() throws {
    let event = ownershipEvent(2, "Updating Wx ownership AA:BB:CC:DD:EE:01 no -> yes")
    let older = ownershipEvent(1, "Updating Wx ownership AA:BB:CC:DD:EE:01 yes -> no")
    let wrong = ownershipEvent(3, "ignored", path: "/tmp/audioaccessoryd")
    let simultaneous = ownershipEvent(2, "Updating Wx ownership AA:BB:CC:DD:EE:01 yes -> no")
    let zero = ownershipEvent(0, "ignored")
    let wrongSystem = ownershipEvent(3, "ignored", path: "/System/Library/CoreServices/audioaccessoryd.extra")
    for stream in [event + older, event + simultaneous, event + wrong, zero, wrongSystem, String(event.dropLast()),
                   event + "{\"finished\":1,\"count\":2}\n",
                   event + "{\"finished\":1,\"count\":1}\n" + event, String(repeating: "x", count: 16_385)] {
        #expect(throws: RouteOwnership.Problem.self) { try ownershipRead(stream) }
    }
    let alias = Selection(schemaVersion: 1, participantA: ownershipSelection.participantA,
                          participantB: .init(inputUID: "aa:bb:cc:dd:ee:01:input",
                                              outputUID: "aa:bb:cc:dd:ee:01:output"))
    #expect(throws: RouteOwnership.Problem.self) { try ownershipRead("", selection: alias) }
}

@Test func t40StartupOwnershipFormatsAndInterleavedTimestamps() throws {
    let stream = ownershipEvent(1, "OwnershipChanged: Received AACP message. Wx aabbccddee01 isOwned no",
                                path: "/System/Library/CoreServices/audioaccessoryd")
        + ownershipEvent(2, "OwnershipChanged: Received AACP message. Wx AA-BB-CC-DD-EE-02 isOwned no")
        + ownershipEvent(2, "Updating Wx ownership aa:bb:cc:dd:ee:01 no -> yes")
        + ownershipEvent(3, "Updating Wx ownership AABBCCDDEE02 no -> yes")
        + ownershipEvent(4, "Updating Wx ownership AA-BB-CC-DD-EE-02 yes -> no")
    let report = try ownershipRead(stream)
    #expect(report.participantA.state == "owned" && report.participantA.acquired == 1)
    #expect(report.participantB.state == "notOwned" && report.participantB.acquired == 1)
    #expect(report.participantB.relinquished == 1)
}

@Test func t40StartupOwnershipDuplicateConfirmationsAndTransitions() throws {
    let yes = "OwnershipChanged: Received AACP message. Wx AA:BB:CC:DD:EE:01 isOwned yes"
    let notOwned = "OwnershipChanged: Received AACP message. Wx AA:BB:CC:DD:EE:01 isOwned no"
    let acquire = "Updating Wx ownership AABBCCDDEE01 no -> yes"
    let relinquish = "Updating Wx ownership AA-BB-CC-DD-EE-01 yes -> no"
    let confirmations = try ownershipRead(ownershipEvent(1, yes) + ownershipEvent(2, yes))
    #expect(confirmations.participantA.acquired == 0 && confirmations.participantA.relinquished == 0)
    let stream = ownershipEvent(1, yes) + ownershipEvent(2, yes) + ownershipEvent(3, acquire)
        + ownershipEvent(4, acquire) + ownershipEvent(5, notOwned) + ownershipEvent(6, relinquish)
        + ownershipEvent(7, yes) + ownershipEvent(8, acquire)
    let report = try ownershipRead(stream)
    #expect(report.participantA.state == "owned")
    #expect(report.participantA.acquired == 2 && report.participantA.relinquished == 1)

    let reverse = try ownershipRead(ownershipEvent(1, notOwned) + ownershipEvent(2, relinquish))
    #expect(reverse.participantA.state == "notOwned" && reverse.participantA.relinquished == 1)
}

@Test func t40StartupOwnershipRejectsMalformedConfiguration() throws {
    let invalid = Selection(schemaVersion: 1,
                            participantA: .init(inputUID: "AA:BB-CC:DD:EE:01:input",
                                                outputUID: "AA:BB:CC:DD:EE:01:output"),
                            participantB: ownershipSelection.participantB)
    #expect(throws: RouteOwnership.Problem.self) { try ownershipRead("", selection: invalid) }
}
