import Foundation
import Testing
@testable import LabControl

private let timelineFirst = " HFP txWin NACK 8 ACK 2 noPkt 0 noAudio 10 badAudio 0 goodAudio 0"
    + " txNoPkt 7 txGoodAudio 3 ePA 1 sched 10 granted 8 denied 2"
private let timelineRetry = " HFP reTxWin NACK 0 ACK 6 noPkt 1 noAudio 0 badAudio 2 goodAudio 3"
    + " txNoPkt 0 txGoodAudio 6 ePA 0 sched 6 granted 6 denied 0"

private func timelineNative(_ tick: Int, _ message: String, thread: Int = 54321, pid: Int = 23456) -> String {
    "{\"eventType\":\"logEvent\",\"messageType\":\"Debug\",\"processImagePath\":\"/usr/sbin/bluetoothd\","
        + "\"processID\":\(pid),\"threadID\":\(thread),\"machTimestamp\":\(900_000_000 + tick),"
        + "\"subsystem\":\"com.apple.bluetooth\",\"category\":\"Server.A2DP\","
        + "\"eventMessage\":\"\(message)\",\"extra\":\"aa:bb:cc:dd:ee:ff\"}\n"
}

private func timelineMarker(_ type: String, _ tick: Int, _ participant: String, _ fields: String = "") -> String {
    "{\"eventType\":\"\(type)\",\"machTimestamp\":\(900_000_000 + tick),\"participant\":\"\(participant)\"\(fields)}\n"
}

private func timelineLink(_ tick: Int, _ handle: Int, thread: Int) -> String {
    timelineNative(tick, " HFP handle 0x" + String(format: "%04x", handle), thread: thread)
}

private func timelineFooter(_ count: Int) -> String { "{\"finished\":1,\"count\":\(count)}\n" }

private func timelineFixture(first: String = "a", aHandle: Int = 7, bHandle: Int = 3) -> String {
    let second = first == "a" ? "b" : "a"
    let firstHandle = first == "a" ? aHandle : bHandle
    let secondHandle = first == "a" ? bHandle : aHandle
    return timelineMarker("workerStart", 0, first)
        + timelineMarker("workerStart", 1, second)
        + timelineMarker("linkOpen", 2, first, ",\"handle\":\(firstHandle)")
        + timelineMarker("linkOpen", 3, second, ",\"handle\":\(secondHandle)")
        + timelineLink(10, firstHandle, thread: 11)
        + timelineLink(11, secondHandle, thread: 22)
        + timelineNative(12, timelineFirst, thread: 11)
        + timelineMarker("workerSample", 13, first, ",\"frames\":0,\"nonzeroSamples\":0")
        + timelineNative(14, timelineFirst, thread: 22)
        + timelineNative(15, timelineRetry, thread: 22)
        + timelineNative(16, timelineRetry, thread: 11)
        + timelineLink(17, firstHandle, thread: 11)
        + timelineNative(18, timelineFirst, thread: 11)
        + timelineNative(19, timelineRetry, thread: 11)
        + timelineMarker("workerSample", 30, first, ",\"frames\":9,\"nonzeroSamples\":0")
        + timelineMarker("workerSample", 31, second, ",\"frames\":13,\"nonzeroSamples\":5")
        + timelineMarker("workerStop", 40, first)
        + timelineMarker("workerStop", 41, second)
        + timelineMarker("linkClose", 42, first, ",\"handle\":\(firstHandle)")
        + timelineMarker("linkClose", 43, second, ",\"handle\":\(secondHandle)")
        + timelineFooter(9)
}

private func timelineReport(_ input: String, scale: Double = 0.5) -> VoiceAlignment.Report {
    let bytes = Array(input.utf8)
    var offset = 0
    return VoiceCounters.readTimeline(usPerTick: scale) {
        guard offset < bytes.count else { return nil }
        let end = min(offset + 37, bytes.count)
        defer { offset = end }
        return Data(bytes[offset..<end])
    }
}

@Test func voiceCountersTimelineInterleavingAndIdentity() throws {
    for first in ["a", "b"] {
        let report = timelineReport(timelineFixture(first: first))
        #expect(report.scope == "voiceRadioTimeline")
        #expect(report.synthetic)
        #expect(report.status == "OBSERVED")
        #expect(report.reason == "alignedWindows")
        let groups = report.groups
        #expect(groups.map(\.participant) == [first, first == "a" ? "b" : "a", first])
        #expect(groups.map(\.phase) == ["boundary", "duringSample", "duringSample"])
        #expect(groups[2].startUs == 8)
        #expect(groups[2].endUs == 9)
        #expect(groups[2].sampleIndex == 1)
        #expect(groups[2].txWin.noAudio == 10 && groups[2].reTxWin.goodAudio == 3)
        #expect(report.tracks.map(\.participant) == ["a", "b"])
        let firstTrack = try #require(report.tracks.first { $0.participant == first })
        let samples = firstTrack.samples
        #expect(samples.count == 2)
        #expect(samples[0].frames == 0 && samples[0].nonzeroSamples == 0)
        #expect(samples[1].frames == 9 && samples[1].nonzeroSamples == 0)
        let json = try #require(String(data: JSONEncoder().encode(report), encoding: .utf8))
        for secret in ["900000000", "23456", "54321", "aa:bb", "bluetoothd", "0x0007", "handle", "thread", "process"] {
            #expect(!json.contains(secret))
        }
    }
}

@Test func voiceCountersTimelineRequiresPairedScheduledCoverage() {
    let input = timelineFixture()
    let unscheduled = input.replacingOccurrences(of: "sched 10", with: "sched 0")
    let noSchedule = timelineReport(unscheduled)
    #expect(noSchedule.status == "INCONCLUSIVE")
    #expect(noSchedule.reason == "noSchedule")
    let removed = timelineLink(17, 7, thread: 11)
        + timelineNative(18, timelineFirst, thread: 11)
        + timelineNative(19, timelineRetry, thread: 11)
    let boundaryOnly = input.replacingOccurrences(of: removed, with: "")
        .replacingOccurrences(of: timelineFooter(9), with: timelineFooter(6))
    let noOverlap = timelineReport(boundaryOnly)
    #expect(noOverlap.status == "INCONCLUSIVE")
    #expect(noOverlap.reason == "noOverlap")
}

@Test func voiceCountersTimelineRejectsBadMarkersAndRoutes() {
    let valid = timelineFixture()
    let changes: [(String, String)] = [
        ("\"participant\":\"a\"", "\"participant\":\"c\""),
        ("\"handle\":7", "\"handle\":\"7\""),
        ("\"handle\":7", "\"handle\":3840"),
        ("\"frames\":9,\"nonzeroSamples\":0", "\"frames\":9,\"nonzeroSamples\":10"),
        ("\"frames\":9,\"nonzeroSamples\":0", "\"frames\":9"),
        ("\"frames\":9,\"nonzeroSamples\":0", "\"frames\":9,\"nonzeroSamples\":0,\"extra\":1"),
        ("\"eventType\":\"workerStart\"", "\"eventType\":\"unknownMarker\""),
        (timelineMarker("workerStart", 0, "a"),
         timelineMarker("workerStart", 0, "a") + timelineMarker("workerStart", 0, "a")),
        (timelineMarker("linkOpen", 2, "a", ",\"handle\":7"), ""),
        (timelineMarker("workerStop", 40, "a"), ""),
        (timelineMarker("workerStop", 40, "a"), timelineMarker("workerStop", 29, "a")),
        (timelineMarker("linkClose", 42, "a", ",\"handle\":7"), timelineMarker("linkClose", 18, "a", ",\"handle\":7")),
        (timelineMarker("linkOpen", 3, "b", ",\"handle\":3"), timelineMarker("linkOpen", 3, "b", ",\"handle\":7")),
        (timelineMarker("workerSample", 30, "a", ",\"frames\":9,\"nonzeroSamples\":0"),
         timelineMarker("workerSample", 30, "a", ",\"frames\":4294967296,\"nonzeroSamples\":0")),
        (timelineMarker("workerSample", 30, "a", ",\"frames\":9,\"nonzeroSamples\":0"),
         timelineMarker("workerSample", 13, "a", ",\"frames\":9,\"nonzeroSamples\":0")),
        (timelineMarker("linkClose", 42, "a", ",\"handle\":7"),
         timelineMarker("linkClose", 42, "a", ",\"handle\":7")
             + timelineMarker("linkOpen", 42, "a", ",\"handle\":7")),
        (timelineNative(16, timelineRetry, thread: 11), timelineNative(16, timelineRetry, thread: 22))
    ]
    for (old, new) in changes {
        let report = timelineReport(valid.replacingOccurrences(of: old, with: new))
        #expect(report.status == "INCONCLUSIVE")
    }
}

@Test func voiceCountersTimelineClassifiesEmissionPhases() {
    func group(_ start: Int, _ handle: Int, _ thread: Int) -> String {
        timelineLink(start, handle, thread: thread)
            + timelineNative(start + 1, timelineFirst, thread: thread)
            + timelineNative(start + 2, timelineRetry, thread: thread)
    }
    let input = timelineMarker("linkOpen", 0, "a", ",\"handle\":7")
        + timelineMarker("linkOpen", 1, "b", ",\"handle\":3")
        + group(2, 7, 11)
        + timelineMarker("workerStart", 5, "a")
        + timelineMarker("workerStart", 6, "b")
        + group(10, 7, 11)
        + group(14, 3, 22)
        + group(18, 7, 11)
        + timelineMarker("workerSample", 20, "a", ",\"frames\":8,\"nonzeroSamples\":1")
        + timelineMarker("workerSample", 21, "b", ",\"frames\":8,\"nonzeroSamples\":1")
        + group(22, 7, 11)
        + timelineMarker("workerStop", 26, "a")
        + group(27, 7, 11)
        + timelineMarker("workerStop", 30, "b")
        + timelineMarker("linkClose", 31, "a", ",\"handle\":7")
        + timelineMarker("linkClose", 32, "b", ",\"handle\":3")
        + timelineFooter(18)
    let report = timelineReport(input)
    #expect(report.status == "OBSERVED")
    let groups = report.groups
    #expect(groups.map(\.phase) == [
        "beforeStart", "duringSample", "duringSample", "boundary", "unsampled", "afterStop"
    ])
    #expect(groups[0].sampleIndex == nil && groups[3].sampleIndex == nil)
}

@Test func voiceCountersTimelineRejectsGroupLimitAndHandleContention() {
    let prefix = timelineMarker("workerStart", 0, "a")
        + timelineMarker("workerStart", 1, "b")
        + timelineMarker("linkOpen", 2, "a", ",\"handle\":7")
        + timelineMarker("linkOpen", 3, "b", ",\"handle\":3")
    for count in [128, 129] {
        let groups = (0..<count).map { index in
            let tick = 4 + index * 3
            let handle = index == 1 ? 3 : 7
            let thread = index == 1 ? 22 : 11
            return timelineLink(tick, handle, thread: thread)
                + timelineNative(tick + 1, timelineFirst, thread: thread)
                + timelineNative(tick + 2, timelineRetry, thread: thread)
        }.joined()
        let end = 5 + count * 3
        let suffix = timelineMarker("workerSample", end, "a", ",\"frames\":1,\"nonzeroSamples\":1")
            + timelineMarker("workerSample", end, "b", ",\"frames\":1,\"nonzeroSamples\":1")
            + timelineMarker("workerStop", end + 1, "a")
            + timelineMarker("workerStop", end + 1, "b")
            + timelineMarker("linkClose", end + 2, "a", ",\"handle\":7")
            + timelineMarker("linkClose", end + 2, "b", ",\"handle\":3")
            + timelineFooter(count * 3)
        let report = timelineReport(prefix + groups + suffix)
        #expect(report.status == (count == 128 ? "OBSERVED" : "INCONCLUSIVE"))
        #expect(report.reason == (count == 128 ? "alignedWindows" : "inputLimit"))
    }
    let contention = timelineFixture().replacingOccurrences(
        of: timelineLink(11, 3, thread: 22),
        with: timelineLink(11, 7, thread: 22)
    )
    let ambiguous = timelineReport(contention)
    #expect(ambiguous.status == "INCONCLUSIVE")
    #expect(ambiguous.reason == "ambiguousLink")
}

@Test func voiceCountersTimelineRequiresSharedRawTickInterval() throws {
    let secondFirst = timelineFirst.replacingOccurrences(of: "noAudio 10", with: "noAudio 4")
    let cases: [((Int, Int), String)] = [
        ((49_000, 51_000), "INCONCLUSIVE"),
        ((52_000, 51_000), "INCONCLUSIVE"),
        ((62_000, 40_000), "INCONCLUSIVE"),
        ((62_001, 40_000), "OBSERVED")
    ]
    for ((aClose, bOpen), status) in cases {
        let events: [(Int, String)] = [
            (0, timelineMarker("workerStart", 0, "b")),
            (100, timelineMarker("workerStart", 100, "a")),
            (200, timelineMarker("linkOpen", 200, "a", ",\"handle\":7")),
            (bOpen, timelineMarker("linkOpen", bOpen, "b", ",\"handle\":3")),
            (40_000, timelineLink(40_000, 7, thread: 11)),
            (41_000, timelineNative(41_000, timelineFirst, thread: 11)),
            (42_000, timelineNative(42_000, timelineRetry, thread: 11)),
            (60_000, timelineLink(60_000, 3, thread: 22)),
            (61_000, timelineNative(61_000, secondFirst, thread: 22)),
            (62_000, timelineNative(62_000, timelineRetry, thread: 22)),
            (aClose, timelineMarker("linkClose", aClose, "a", ",\"handle\":7")),
            (70_000, timelineMarker("workerSample", 70_000, "a", ",\"frames\":9,\"nonzeroSamples\":1")),
            (70_001, timelineMarker("workerSample", 70_001, "b", ",\"frames\":13,\"nonzeroSamples\":5")),
            (70_002, timelineMarker("workerStop", 70_002, "a")),
            (70_003, timelineMarker("workerStop", 70_003, "b")),
            (71_000, timelineMarker("linkClose", 71_000, "b", ",\"handle\":3"))
        ]
        let input = events.enumerated().sorted {
            $0.element.0 == $1.element.0 ? $0.offset < $1.offset : $0.element.0 < $1.element.0
        }.map { $0.element.1 }.joined() + timelineFooter(6)
        let report = timelineReport(input, scale: 0.0001)
        #expect(report.status == status)
        #expect(report.reason == (status == "OBSERVED" ? "alignedWindows" : "noOverlap"))
        #expect(report.groups.map(\.participant) == ["a", "b"])
        #expect(report.groups.map(\.phase) == ["duringSample", "duringSample"])
        #expect(report.groups.map(\.sampleIndex) == [0, 0])
        #expect(report.groups.map(\.txWin.noAudio) == [10, 4])
        #expect(report.groups.map(\.reTxWin.goodAudio) == [3, 3])
        let json = try #require(String(data: JSONEncoder().encode(report), encoding: .utf8))
        for secret in ["900000000", "23456", "aa:bb", "bluetoothd", "handle", "thread", "process"] {
            #expect(!json.contains(secret))
        }
    }
}

@Test func voiceCountersTimelineFailsClosedOnStreamDamageAndLimits() {
    let valid = timelineFixture()
    let cases = [
        valid.replacingOccurrences(of: timelineFooter(9), with: ""),
        valid.replacingOccurrences(of: timelineFooter(9), with: timelineFooter(10)),
        valid + timelineFooter(9),
        valid.replacingOccurrences(
            of: timelineNative(16, timelineRetry, thread: 11), with: "{\"eventType\":\"lossEvent\"}\n"
        ),
        valid.replacingOccurrences(
            of: timelineNative(16, timelineRetry, thread: 11),
            with: timelineNative(16, timelineRetry, thread: 11, pid: 73)
        ),
        valid.replacingOccurrences(of: timelineFooter(9), with: "{"),
        String(repeating: "x", count: 16_385) + "\n",
        valid.replacingOccurrences(
            of: timelineMarker("linkClose", 43, "b", ",\"handle\":3"),
            with: timelineMarker("linkClose", 60_000_001, "b", ",\"handle\":3")
        )
    ]
    for input in cases {
        let report = timelineReport(input)
        #expect(report.status == "INCONCLUSIVE")
    }
    for count in [128, 129] {
        // The fixture already includes A's first sample at tick 13.
        let samples = (0..<(count - 1)).map { index in
            timelineMarker("workerSample", 30 + index, "a", ",\"frames\":9,\"nonzeroSamples\":0")
        }.joined()
        let originalTail = timelineMarker("workerSample", 30, "a", ",\"frames\":9,\"nonzeroSamples\":0")
            + timelineMarker("workerSample", 31, "b", ",\"frames\":13,\"nonzeroSamples\":5")
            + timelineMarker("workerStop", 40, "a")
            + timelineMarker("workerStop", 41, "b")
            + timelineMarker("linkClose", 42, "a", ",\"handle\":7")
            + timelineMarker("linkClose", 43, "b", ",\"handle\":3")
        let replacementTail = samples
            + timelineMarker("workerSample", 200, "b", ",\"frames\":13,\"nonzeroSamples\":5")
            + timelineMarker("workerStop", 201, "a")
            + timelineMarker("workerStop", 202, "b")
            + timelineMarker("linkClose", 203, "a", ",\"handle\":7")
            + timelineMarker("linkClose", 204, "b", ",\"handle\":3")
        let input = valid.replacingOccurrences(of: originalTail, with: replacementTail)
        let report = timelineReport(input)
        #expect(report.status == (count == 128 ? "OBSERVED" : "INCONCLUSIVE"))
        #expect(report.reason == (count == 128 ? "alignedWindows" : "inputLimit"))
        if count == 128 {
            #expect(report.tracks.first { $0.participant == "a" }?.samples.count == 128)
            let bSamples = report.tracks.first { $0.participant == "b" }?.samples
            #expect(bSamples?.count == 1)
            #expect(bSamples?.first?.frames == 13 && bSamples?.first?.nonzeroSamples == 5)
        }
    }
}
