import Foundation
import Testing
@testable import LabControl

private func little(_ value: Int) -> [UInt8] {
    [UInt8(truncatingIfNeeded: value), UInt8(value >> 8)]
}

private func big(_ value: Int) -> [UInt8] {
    [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
}

private let standard = 0x321
private let extended = 0x456

private struct PacketFixture {
    var data = Data()
    var time = 997_000 // Cross a second boundary during setup.

    mutating func record(_ kind: UInt8, _ body: [UInt8]) {
        data.append(contentsOf: big(body.count + 9))
        data.append(contentsOf: big(1_700_000_000 + time / 1_000_000))
        data.append(contentsOf: big(time % 1_000_000))
        data.append(kind)
        data.append(contentsOf: body)
        time += 1_000
    }

    mutating func open(_ handle: Int, peer: UInt8, result: UInt8 = 0, classic: Bool = false) {
        let address: [UInt8] = [peer, 0x62, 0x63, 0x64, 0x65, 0x66]
        let params = [result] + little(handle) + address
        if classic {
            record(1, [0x03, 11] + params + [0, 0])
        } else {
            record(1, [0x2c, 17] + params + [2, 12, 2, 60, 0, 60, 0, 3])
        }
    }

    mutating func close(_ handle: Int, result: UInt8 = 0) {
        record(1, [5, 4, result] + little(handle) + [0x13])
    }

    mutating func packet(_ handle: Int, incoming: Bool = true, status: Int = 0, bytes: Int? = nil) {
        let flags = little(handle | (status << 12))
        if handle == extended {
            record(incoming ? 0x19 : 0x18, flags + little(bytes ?? 360))
        } else {
            record(incoming ? 0x09 : 0x08, flags + [UInt8(bytes ?? 120)])
        }
    }

    mutating func exchange() {
        packet(standard, incoming: false, bytes: 60)
        packet(extended, incoming: false, bytes: 512)
        packet(standard)
        packet(extended)
        packet(standard)
        packet(extended)
    }

    func analyze() throws -> PacketEvidence.Report {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pklg")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try PacketEvidence.analyze(trace: url)
    }
}

@Test func packetEvidenceInterleavesBothOrdersAndSeparatesDirections() throws {
    for first in [standard, extended] {
        let second = first == standard ? extended : standard
        var fixture = PacketFixture()
        fixture.open(first, peer: 1, classic: first == standard)
        fixture.packet(first, bytes: 30)
        fixture.open(second, peer: 2, classic: second == standard)
        fixture.exchange()
        fixture.close(first)
        fixture.packet(second, bytes: 50)
        fixture.close(second)
        let report = try fixture.analyze()
        #expect(report.status == "OBSERVED")
        #expect(report.intervals.map(\.startUs) == [0, 2_000, 9_000])
        #expect(report.intervals.map(\.endUs) == [2_000, 9_000, 11_000])
        let overlap = try #require(report.intervals.first { $0.links.count == 2 })
        #expect(overlap.links.map(\.label) == ["link-1", "link-2"])
        let short = overlap.links[first == standard ? 0 : 1]
        let long = overlap.links[first == extended ? 0 : 1]
        #expect(short.incoming.goodBytes == 240 && short.outgoing.goodBytes == 60)
        #expect(long.incoming.goodBytes == 720 && long.outgoing.goodBytes == 512)
        #expect(short.incoming.firstGoodUs == 5_000 && short.incoming.lastGoodUs == 7_000)
        #expect(long.incoming.firstGoodUs == 6_000 && long.incoming.lastGoodUs == 8_000)
        #expect(report.intervals.last?.links.first?.label == "link-2")
        #expect(report.intervals.last?.links.first?.incoming.goodBytes == 50)
    }
}

@Test func packetEvidenceReuseDoesNotBorrowPreviousInput() throws {
    var fixture = PacketFixture()
    fixture.open(standard, peer: 1)
    fixture.open(extended, peer: 2)
    fixture.exchange()
    fixture.close(extended)
    fixture.open(extended, peer: 3)
    fixture.packet(extended, incoming: false)
    fixture.packet(standard, incoming: false)
    fixture.packet(standard)
    fixture.close(extended)
    fixture.close(standard)
    let report = try fixture.analyze()
    #expect(report.status == "INCONCLUSIVE" && report.reason == "missingDirection")
    let pairs = report.intervals.filter { $0.links.count == 2 }
    #expect(pairs.map { $0.links[1].label } == ["link-2", "link-3"])
    #expect(pairs.map { $0.links[1].incoming.goodBytes } == [720, 0])
}

@Test func packetEvidenceBadStatusAndEmptyPacketsCannotSupplyInput() throws {
    var fixture = PacketFixture()
    fixture.open(standard, peer: 1)
    fixture.open(extended, peer: 2)
    fixture.packet(standard, incoming: false)
    fixture.packet(extended, incoming: false)
    fixture.packet(standard)
    for status in 1...3 { fixture.packet(extended, status: status) }
    fixture.packet(extended, bytes: 0)
    fixture.packet(standard)
    fixture.close(standard)
    fixture.close(extended)
    let report = try fixture.analyze()
    #expect(report.status == "INCONCLUSIVE" && report.reason == "noGoodPackets")
    let pair = try #require(report.intervals.first { $0.links.count == 2 })
    let traffic = pair.links[1].incoming
    #expect(traffic.packets == 4 && traffic.goodPackets == 0)
    #expect(traffic.declaredBytes == 1_080 && traffic.goodBytes == 0)
    #expect(traffic.possiblyInvalid == 1 && traffic.noData == 1 && traffic.partiallyLost == 1 && traffic.empty == 1)
    #expect(traffic.firstGoodUs == nil && traffic.lastGoodUs == nil)
}

@Test func packetEvidenceRejectsSequentialBurstsAndMissingOutput() throws {
    var fixture = PacketFixture()
    fixture.open(standard, peer: 1)
    fixture.packet(standard, incoming: false) // Before the overlap, so it cannot supply the missing direction.
    fixture.open(extended, peer: 2)
    fixture.packet(extended, incoming: false)
    for handle in [standard, standard, extended, extended] { fixture.packet(handle) }
    var missing = fixture
    missing.close(extended)
    missing.close(standard)
    #expect(try missing.analyze().reason == "missingDirection")
    fixture.packet(standard, incoming: false)
    fixture.close(extended)
    fixture.close(standard)
    #expect(try fixture.analyze().reason == "noInputOverlap")
}

@Test func packetEvidenceRejectsAmbiguousAndUnattributedLifetimes() throws {
    var fixture = PacketFixture()
    fixture.open(standard, peer: 1)
    for (number, peer) in [(standard, 2), (extended, 1)] {
        var duplicate = fixture
        duplicate.open(number, peer: UInt8(peer))
        #expect(try duplicate.analyze().reason == "ambiguousLink")
    }
    var failed = fixture
    failed.open(extended, peer: 2, result: 1)
    failed.packet(extended)
    #expect(try failed.analyze().reason == "unmatchedPacket")
    fixture.open(extended, peer: 2)
    fixture.exchange()
    var third = fixture
    third.open(0x42, peer: 3)
    #expect(try third.analyze().reason == "ambiguousLink")
    fixture.close(extended, result: 1)
    fixture.close(standard)
    #expect(try fixture.analyze().reason == "unclosedLink")
    fixture.close(extended)
    fixture.packet(extended)
    #expect(try fixture.analyze().reason == "unmatchedPacket")
}

@Test func packetEvidenceDoesNotMergeDisjointConnectionsOrAssumeLiteCoverage() throws {
    var fixture = PacketFixture()
    #expect(try fixture.analyze().reason == "noVoiceLinks")
    fixture.record(1, [3, 11, 0, 9, 0, 1, 2, 3, 4, 5, 6, 1, 0]) // ACL
    fixture.close(9)
    #expect(try fixture.analyze().reason == "noVoiceLinks")
    for handle in [standard, extended] {
        fixture.open(handle, peer: 1)
        fixture.packet(handle)
        fixture.packet(handle, incoming: false)
        fixture.close(handle)
    }
    #expect(try fixture.analyze().reason == "noLinkOverlap")
    fixture.open(standard, peer: 1)
    fixture.open(extended, peer: 2)
    fixture.close(standard)
    fixture.close(extended)
    #expect(try fixture.analyze().reason == "missingDirection")
}

@Test func packetEvidenceFailsClosedOnTruncationOrInvalidTime() throws {
    var fixture = PacketFixture()
    fixture.open(standard, peer: 1)
    fixture.open(extended, peer: 2)
    fixture.exchange()
    fixture.close(extended)
    fixture.close(standard)
    for tail: [UInt8] in [[0, 0, 0], big(20) + big(1_700_000_001) + big(14_000) + [0xfc, 0]] {
        var partial = fixture
        partial.data.append(contentsOf: tail)
        let report = try partial.analyze()
        #expect(report.status == "INCONCLUSIVE" && report.reason == "truncatedRecord")
        #expect(report.intervals.contains { $0.links.count == 2 })
    }
    var backwards = fixture
    backwards.time = 1
    backwards.record(0xfc, [])
    #expect(try backwards.analyze().reason == "invalidTime")
    for (length, micros, reason) in [(8, 0, "invalidRecord"), (9, 1_000_000, "invalidTime")] {
        var bad = PacketFixture()
        bad.data = Data(big(length) + big(1) + big(micros) + [1])
        #expect(try bad.analyze().reason == reason)
    }
}

@Test func packetEvidenceBoundsInnerHeadersAndRecognizesLoss() throws {
    func reject(_ kind: UInt8, _ body: [UInt8], _ reason: String) throws {
        var fixture = PacketFixture()
        fixture.open(standard, peer: 1)
        fixture.record(kind, body)
        fixture.close(standard)
        #expect(try fixture.analyze().reason == reason)
    }
    try reject(0x19, [1, 0, 5], "truncatedRecord")
    try reject(0x08, [1, 0], "truncatedRecord")
    try reject(1, [0x2c, 2, 0, 1], "invalidRecord")
    try reject(1, [5, 4, 0], "invalidRecord")
    try reject(1, [0x10, 1, 3], "interruptedTrace")
    try reject(1, [0x0e, 4, 1, 3, 12, 0], "interruptedTrace")
    try reject(0xfa, [], "interruptedTrace")
}

@Test func packetEvidenceRejectsAudioAndOmitsIdentifiersAndUnrelatedData() throws {
    var fixture = PacketFixture()
    fixture.record(0xfc, Array("private-note".utf8))
    fixture.open(standard, peer: 0x61)
    fixture.open(extended, peer: 0xfe)
    fixture.exchange()
    fixture.close(extended)
    fixture.close(standard)
    let clean = try fixture.analyze()
    #expect(clean.status == "OBSERVED")
    fixture.record(0x09, little(standard) + [7] + Array("private".utf8))
    let rejected = try fixture.analyze()
    #expect(rejected.status == "INCONCLUSIVE" && rejected.reason == "unexpectedPayload")
    for report in [clean, rejected] {
        let encoded = try JSONEncoder().encode(report)
        let json = try #require(String(data: encoded, encoding: .utf8))
        for secret in ["private", "abcdef", "61:62:63", "peerToken", "handle", "1700000000", "0x321", ":801,"] {
            #expect(!json.contains(secret))
        }
    }
}
